import AppKit
import Foundation
import Metal
import MetalGraphicsLib
import MetalGraphicsRendering
import Render3D
import simd

/// Render3D's viewer in a MetalGraphics `RenderViewport`: the second host of `Render3DFrameDriver`, beside
/// `Render3DView`. The viewport's draw closure runs the driver at the viewport's pixel size and hands its texture to
/// the compositor; its orbit, pan, zoom, pick and F callbacks drive the driver's camera as `Render3DView`'s mouse,
/// scroll and pinch do; and it asks for the next frame (`requestRedraw()`) only while the driver wants one (a change,
/// an animation, accumulation not done, the traced half of an interpolated pair), so the window goes idle. The 150 ms
/// of stillness before samples accumulate is one timer, not a refresh per frame (`Render3DFrameDriver.nextFrame`).
///
/// Threads: the driver belongs to the viewport's window thread (the UI render thread): the draw closure and the
/// viewport's callbacks run there, and nothing else touches it. The app sets the scene, the settings and the camera
/// from main (or any thread): those writes go into a small locked mailbox, taken by the next draw, and wake the window
/// with a post to its executor. What the window thread learns (the camera, accumulation, picks) is published under
/// the same lock and reported to main through the `on…` callbacks (which may be set at any time). The lock is never
/// held across GPU work, and the window thread never waits for the GPU except when targets are remade (a new size,
/// the first traced or denoised frame) or the markers or lines change, as the view does.
public final class Render3DViewportHost: @unchecked Sendable {
    /// The scene and settings the app hands the viewer.
    public struct Scene: Sendable {
        public var model: GPUModel?
        public var markers: [Marker3D] = []
        public var lines = Lines3D()
        public var markerRadius: Float?
        public var settings = RenderSettings()
        public var environmentOverride: EnvironmentMap?
        /// The model's triangles for click picking (`Click.hit`).
        public var picking: PickingMesh?
        public init() {}
    }

    /// An edit gesture on the viewport while `editing` is on (the retopology's tools), in the viewport's points, y up,
    /// as `Render3DView`'s `onEditPress`/`onEditDrag`/`onEditRelease`/`onClick`. Every press goes to main as `.press`;
    /// main decides there whether it is an edit (the drags go to the edit) or not (`orbit(by:)` turns them into a
    /// camera move, and a release that never dragged is a click). A press with Shift, Option or Command is not an edit:
    /// it reports a click (`.click`) when it doesn't move; Option-drag orbits.
    public enum EditEvent: Sendable, Equatable {
        case press(SIMD2<Float>, modifiers: UInt)
        case drag(SIMD2<Float>)
        /// `dragged`: the pointer moved past the click slop (3 points) since the press.
        case release(SIMD2<Float>, dragged: Bool)
        case click(SIMD2<Float>, modifiers: UInt)
    }

    /// What a click on the viewport reports: the point in the viewport (points, y up, as `Render3DView`'s), whether
    /// Command was held, and the model surface under it (when `Scene.picking` is set and the ray hits it).
    public struct Click: Sendable {
        public var point: SIMD2<Float>
        public var command: Bool
        public var hit: PickHit?
    }

    public let device: RenderDevice
    /// Window thread only.
    private let driver: Render3DFrameDriver
    /// The window thread's copy of the picking mesh.
    private var picking: PickingMesh?
    private var inDraw = false
    /// The frame last handed to the viewport.
    private var lastFrame: ViewportFrame?
    private let box = ViewportBox()
    /// An edit gesture is under way (window thread): its last point (y up) and whether it dragged.
    private var editPoint: SIMD2<Float>?
    private var editDragged = false

    // MARK: Shared state (under `lock`)

    private let lock = NSLock()
    /// The scene as the app last set it.
    private var scene = Scene()
    /// What changed since the last draw took it.
    private var pending = Pending()
    private var published: Published
    /// The viewport's window thread, once `makeViewport` ran there.
    private var executor: ThreadExecutor?

    private struct Pending {
        var model: GPUModel??
        var markers: [Marker3D]?
        var lines: Lines3D?
        var markerRadius: Float??
        var settings: RenderSettings?
        var environmentOverride: EnvironmentMap??
        var picking: PickingMesh??
        var camera: [CameraCommand] = []
        var needsRender = false
        var isEmpty: Bool {
            model == nil && markers == nil && lines == nil && markerRadius == nil && settings == nil
                && environmentOverride == nil && picking == nil && camera.isEmpty && !needsRender
        }
    }

    private enum CameraCommand {
        case move(Render3D.OrbitCamera, animated: Bool)
        case frameModel(animated: Bool)
        case orbit(SIMD2<Float>)
    }

    private struct Published {
        var camera: Render3D.OrbitCamera
        var cameraGoal: Render3D.OrbitCamera
        var accumulation = (done: 0, target: 1)
        var viewSize = SIMD2<Float>(1, 1)
        var frames = 0
    }

    // MARK: Main-thread callbacks (set from any thread; kept under `lock`, read by the window thread)

    private var callbacks = Callbacks()
    private struct Callbacks {
        var cameraChange: (@MainActor (Render3D.OrbitCamera) -> Void)?
        var accumulation: (@MainActor (_ done: Int, _ target: Int) -> Void)?
        var click: (@MainActor (Click) -> Void)?
        var edit: (@MainActor (EditEvent) -> Void)?
        var error: (@MainActor (Error) -> Void)?
    }
    /// Presses go to `onEdit` (under `lock`).
    private var editingOn = false

    /// Presses are edits' first (the retopology tools): see `EditEvent`. Set from any thread.
    public var editing: Bool {
        get { lock.withLock { editingOn } }
        set { lock.withLock { editingOn = newValue } }
    }
    /// The edit gestures (main thread), while `editing` is on.
    public var onEdit: (@MainActor (EditEvent) -> Void)? {
        get { lock.withLock { callbacks.edit } }
        set { lock.withLock { callbacks.edit = newValue } }
    }

    /// After a gesture or animation moved the camera (main thread).
    public var onCameraChange: (@MainActor (Render3D.OrbitCamera) -> Void)? {
        get { lock.withLock { callbacks.cameraChange } }
        set { lock.withLock { callbacks.cameraChange = newValue } }
    }
    /// Ray-traced accumulation progress (main thread): samples done and the target.
    public var onAccumulation: (@MainActor (_ done: Int, _ target: Int) -> Void)? {
        get { lock.withLock { callbacks.accumulation } }
        set { lock.withLock { callbacks.accumulation = newValue } }
    }
    /// A click on the viewport that was not a drag (main thread).
    public var onClick: (@MainActor (Click) -> Void)? {
        get { lock.withLock { callbacks.click } }
        set { lock.withLock { callbacks.click = newValue } }
    }
    /// A frame failed to draw (main thread); the last good frame stays.
    public var onError: (@MainActor (Error) -> Void)? {
        get { lock.withLock { callbacks.error } }
        set { lock.withLock { callbacks.error = newValue } }
    }

    /// Where the callbacks run: the main thread's executor (the main queue in the app, the test's in a HeadlessApp).
    private let mainExecutor: ThreadExecutor

    // MARK: Init

    /// Make it on the main thread. Fails without a Metal 4 GPU, or when the driver's GPU resources can't be made.
    @MainActor
    public init(device: RenderDevice? = RenderDevice.shared) throws {
        guard let device else { throw Render3DError.noMetal4Device }
        self.device = device
        mainExecutor = ThreadState.current.executor
        driver = try Render3DFrameDriver(device: device)
        published = Published(camera: driver.camera, cameraGoal: driver.cameraGoal)
        driver.onCameraChange = { [unowned self] camera in
            publish()
            guard let onCameraChange else { return }
            toMain { onCameraChange(camera) }
        }
        driver.onAccumulation = { [unowned self] done, target in
            lock.lock()
            published.accumulation = (done, target)
            let onAccumulation = callbacks.accumulation
            lock.unlock()
            guard let onAccumulation else { return }
            toMain { onAccumulation(done, target) }
        }
        driver.onNeedsFrame = { [unowned self] in
            // Inside a draw, the draw itself asks for the next one.
            if !inDraw { box.viewport?.requestRedraw() }
        }
        driver.onBackgroundWork = { [weak self] in self?.wakeWindow() }
    }

    /// Whether Render3D's device is the one MetalGraphics composites with: it must be, or the viewport can't sample
    /// the driver's textures. Both ask Metal for the system default device, so they are the same one.
    public static func sharesCompositorDevice(_ device: RenderDevice?) -> Bool {
        guard let device else { return false }
        return device.device.registryID == GPUDevice.main.registryID
    }

    // MARK: The viewport (window thread)

    /// The viewport showing this host's frames. Call it on the window's thread while building its tree, once.
    public func makeViewport() -> RenderViewport {
        let viewport = RenderViewport { [weak self] size in try self?.draw(size) }
        box.viewport = viewport
        lock.lock()
        executor = ThreadState.current.executor
        lock.unlock()
        viewport.onOrbit = { [weak self] delta in self?.driver.orbit(by: delta) }
        viewport.onPan = { [weak self] delta in
            guard let self else { return }
            driver.viewSize = viewport.hitSize
            driver.pan(by: delta)
        }
        // Wheel and pinch: 28 per unit of magnification, so exp(0.035 × amount) ≈ the view's 1 + magnification.
        viewport.onZoom = { [weak self] amount in self?.driver.zoom(by: exp(amount * 0.035)) }
        viewport.onFrameSelection = { [weak self] in self?.driver.frameModel(animated: true) }
        viewport.onNavigatingChanged = { [weak self] active in
            guard let self else { return }
            driver.interacting = active
            if active { driver.cancelAnimation() }
            driver.wake()
        }
        viewport.onPickModified = { [weak self] local, size, command in self?.click(local, size: size, command: command) }
        // Edits: a press is captured while `editing` is on (main decides what it is); a click with a modifier, which
        // the viewport doesn't capture, comes through its selection callback (box selection is on while editing).
        viewport.allowsBoxSelection = { [weak self] in self?.editing ?? false }
        viewport.onBeginManipulation = { [weak self] local, size in
            guard let self, self.editing else { return false }
            driver.viewSize = simd_max(size, SIMD2(repeating: 1))
            driver.interacting = true
            driver.cancelAnimation()
            driver.wake()
            let point = SIMD2(local.x, size.y - local.y)
            editPoint = point
            editDragged = false
            edit(.press(point, modifiers: NSEvent.modifierFlags.intersection(.deviceIndependentFlagsMask).rawValue))
            return true
        }
        viewport.onManipulate = { [weak self] local in
            guard let self, editPoint != nil else { return }
            let point = SIMD2(local.x, viewport.hitSize.y - local.y)
            editPoint = point
            editDragged = true
            edit(.drag(point))
        }
        viewport.onEndManipulation = { [weak self] in
            guard let self, let point = editPoint else { return }
            editPoint = nil
            driver.interacting = false
            driver.wake()
            edit(.release(point, dragged: editDragged))
        }
        viewport.onSelection = { [weak self] start, end, modifiers in
            // A captured press reports its own release; a marquee (Shift- or Command-drag) selects nothing here.
            guard let self, end == nil, editPoint == nil else { return }
            let size = viewport.hitSize
            edit(.click(SIMD2(start.x, size.y - start.y), modifiers: modifiers.intersection(.deviceIndependentFlagsMask).rawValue))
        }
        viewport.onError = { [weak self] error in
            guard let self, let onError else { return }
            toMain { onError(error) }
        }
        return viewport
    }

    /// The viewport's draw: takes the app's changes, renders the next frame at `size` pixels (nil keeps the last),
    /// and asks for another while the driver wants one.
    private func draw(_ size: SIMD2<Int>) throws -> ViewportFrame? {
        inDraw = true
        defer { inDraw = false }
        applyPending()
        if let viewport = box.viewport { driver.viewSize = simd_max(viewport.hitSize, SIMD2(repeating: 1)) }
        let frame: Render3DFrame?
        do {
            frame = try driver.renderFrame(width: size.x, height: size.y)
        } catch {
            publish()
            throw error
        }
        publish(frameDrawn: frame != nil)
        switch driver.nextFrame {
        case .none: break
        case .nextRefresh: requestNextFrame()
        case .after(let seconds): requestFrame(after: seconds)
        }
        // Nothing new: the last frame again (a viewport mounted anew has dropped it; its texture is not rewritten
        // until two newer frames were handed over).
        guard let frame else { return lastFrame }
        let next = ViewportFrame(texture: frame.texture, readyEvent: frame.readyEvent, readyValue: frame.readyValue)
        lastFrame = next
        return next
    }

    /// After the frame under way: the next refresh draws again.
    private func requestNextFrame() {
        lock.lock()
        let executor = executor
        lock.unlock()
        executor?.post(box.redraw)
    }

    /// The camera must be still a little longer before samples accumulate: one timer, and the window idles meanwhile.
    private func requestFrame(after seconds: CFTimeInterval) {
        guard !box.timerPending else { return }
        lock.lock()
        let executor = executor
        lock.unlock()
        guard let executor else { return }
        box.timerPending = true
        let box = box
        DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + seconds) {
            executor.post(box.timerFired)
        }
    }

    private func click(_ local: SIMD2<Float>, size: SIMD2<Float>, command: Bool) {
        driver.viewSize = simd_max(size, SIMD2(repeating: 1))
        let point = SIMD2(local.x, size.y - local.y)
        var hit: PickHit?
        if let picking {
            // The ray goes against the mesh only: a marker under the click doesn't block it.
            let r = driver.ray(through: point)
            hit = picking.intersect(origin: r.origin, direction: r.direction)
        }
        guard let onClick else { return }
        let click = Click(point: point, command: command, hit: hit)
        toMain { onClick(click) }
    }

    private func edit(_ event: EditEvent) {
        guard let onEdit else { return }
        toMain { onEdit(event) }
    }

    /// Runs a callback on the main thread, through the executor the host was made with.
    private func toMain(_ work: @escaping @MainActor () -> Void) {
        mainExecutor.post { MainActor.assumeIsolated { work() } }
    }

    /// Applies what the app changed since the last draw (window thread).
    private func applyPending() {
        lock.lock()
        guard !pending.isEmpty else {
            lock.unlock()
            return
        }
        let p = pending
        pending = Pending()
        lock.unlock()
        if let picking = p.picking { self.picking = picking }
        if let model = p.model { driver.model = model }
        if let markers = p.markers { driver.markers = markers }
        if let lines = p.lines { driver.lines = lines }
        if let radius = p.markerRadius { driver.markerRadius = radius }
        if let settings = p.settings, settings != driver.settings { driver.settings = settings }
        if let environment = p.environmentOverride { driver.environmentOverride = environment }
        for command in p.camera {
            switch command {
            case .move(let goal, let animated): driver.move(to: goal, animated: animated)
            case .frameModel(let animated): driver.frameModel(animated: animated)
            case .orbit(let delta):
                driver.cancelAnimation()
                driver.orbit(by: delta)
            }
        }
        if p.needsRender { driver.setNeedsRender() }
    }

    private func publish(frameDrawn: Bool = false) {
        lock.lock()
        published.camera = driver.camera
        published.cameraGoal = driver.cameraGoal
        published.viewSize = driver.viewSize
        if frameDrawn { published.frames += 1 }
        lock.unlock()
    }

    // MARK: The app's side (any thread)

    /// The scene and settings as last set.
    public var current: Scene {
        lock.lock()
        defer { lock.unlock() }
        return scene
    }

    /// Changes the scene or the settings; the viewer draws them on its next frame.
    public func update(_ change: (inout Scene) -> Void) {
        lock.lock()
        var next = scene
        change(&next)
        if next.model !== scene.model { pending.model = .some(next.model) }
        if next.markers != scene.markers { pending.markers = next.markers }
        if next.lines != scene.lines { pending.lines = next.lines }
        if next.markerRadius != scene.markerRadius { pending.markerRadius = .some(next.markerRadius) }
        if next.settings != scene.settings { pending.settings = next.settings }
        if next.environmentOverride !== scene.environmentOverride {
            pending.environmentOverride = .some(next.environmentOverride)
        }
        pending.picking = .some(next.picking)
        scene = next
        lock.unlock()
        wakeWindow()
    }

    public var model: GPUModel? {
        get { current.model }
        set { update { $0.model = newValue } }
    }

    public var settings: RenderSettings {
        get { current.settings }
        set { update { $0.settings = newValue } }
    }

    /// Moves the camera to `goal`, animated (0.25 s, ease-out) or at once.
    public func move(to goal: Render3D.OrbitCamera, animated: Bool = true) {
        command(.move(goal, animated: animated))
    }

    /// Orbits by a drag of `delta` points (y down), as a drag on the viewport does: a press an edit refused.
    public func orbit(by delta: SIMD2<Float>) { command(.orbit(delta)) }

    /// F: frames the model, as the viewport's F key does.
    public func frameModel(animated: Bool = true) { command(.frameModel(animated: animated)) }

    /// Draws again from scratch (restarts accumulation).
    public func setNeedsRender() {
        lock.lock()
        pending.needsRender = true
        lock.unlock()
        wakeWindow()
    }

    private func command(_ command: CameraCommand) {
        lock.lock()
        pending.camera.append(command)
        lock.unlock()
        wakeWindow()
    }

    /// The camera as of the last frame or gesture.
    public var camera: Render3D.OrbitCamera { lock.withLock { published.camera } }
    /// Where the camera is heading (the end of a running animation), as of the last frame.
    public var cameraGoal: Render3D.OrbitCamera { lock.withLock { published.cameraGoal } }
    /// Samples accumulated and the target, as of the last frame.
    public var accumulation: (done: Int, target: Int) { lock.withLock { published.accumulation } }
    /// The viewport's size in points, as of the last frame.
    public var viewSize: SIMD2<Float> { lock.withLock { published.viewSize } }
    /// Frames the viewport has been handed (tests and measurements).
    public var framesDrawn: Int { lock.withLock { published.frames } }

    /// Asks the window thread for a frame (a post: the next draw takes the changes).
    private func wakeWindow() {
        lock.lock()
        let executor = executor
        lock.unlock()
        executor?.post(box.redraw)
    }
}

/// The viewport, reached from posted work on its window thread only.
private final class ViewportBox: @unchecked Sendable {
    weak var viewport: RenderViewport?
    /// A stillness timer is running (`requestFrame(after:)`).
    var timerPending = false
    /// Made once (in `init`, so any thread may read them), so asking for a frame allocates no closure.
    private(set) var redraw: @Sendable () -> Void = {}
    private(set) var timerFired: @Sendable () -> Void = {}

    init() {
        redraw = { [weak self] in self?.viewport?.requestRedraw() }
        timerFired = { [weak self] in
            self?.timerPending = false
            self?.viewport?.requestRedraw()
        }
    }
}
