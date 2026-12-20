import AppKit
import CoreGraphics
import Foundation
import Metal
import QuartzCore
import simd

/// The live 3D view: draws on demand into a CAMetalLayer (bgra8Unorm_srgb), up to 3 frames in flight. Each frame is
/// the HDR scene pass (4× MSAA rgba16Float, depth32Float, resolved) and the tone-map pass into the drawable. Draws
/// only when something changed: a display link runs while the camera animates or a gesture is under way, then stops.
///
/// A host of `Render3DFrameDriver`, which owns the scene, the camera and every frame's state, on the main thread: the
/// view adds the layer, the display link's pacing and the mouse, scroll and pinch input.
public final class Render3DView: NSView {
    /// The frame loop the view hosts (main thread).
    public let driver: Render3DFrameDriver

    // MARK: Public state

    public var model: GPUModel? {
        get { driver.model }
        set { driver.model = newValue }
    }

    /// Pins drawn over the model (unlit spheres, one instanced draw). Uploaded before the next frame.
    public var markers: [Marker3D] {
        get { driver.markers }
        set { driver.markers = newValue }
    }

    /// Line segments drawn over the model (unlit, depth-tested with a small bias, optionally x-ray: see `Lines3D`),
    /// one instanced draw. Uploaded before the next frame, and only when they change.
    public var lines: Lines3D {
        get { driver.lines }
        set { driver.lines = newValue }
    }

    /// Replaces the markers' default radius (the model's bounds radius × 0.018).
    public var markerRadius: Float? {
        get { driver.markerRadius }
        set { driver.markerRadius = newValue }
    }

    /// The model's triangles for click picking; set it together with `onPick`.
    public var picking: PickingMesh?

    /// Called with the surface hit when the user clicks the model (a press and release within 4 points).
    public var onPick: ((PickHit) -> Void)?

    /// Edit hooks. On a press, `onEditPress(point, modifiers)` decides whether the gesture is an edit: true sends the
    /// drags to `onEditDrag(point)` (no orbit) and the release to `onEditRelease(point)`; false (or no hook) keeps
    /// the normal camera orbit. A press and release within the click slop that was not taken as an edit calls
    /// `onClick(point, modifiers)` (as well as `onPick`). Points are in the view's coordinates, y up, like
    /// `ray(through:)`.
    public var onEditPress: ((CGPoint, NSEvent.ModifierFlags) -> Bool)?
    public var onEditDrag: ((CGPoint) -> Void)?
    public var onEditRelease: ((CGPoint) -> Void)?
    public var onClick: ((CGPoint, NSEvent.ModifierFlags) -> Void)?

    public var settings: RenderSettings {
        get { driver.settings }
        set { driver.settings = newValue }
    }

    /// Lights the model instead of the bundled environment named by `settings.environment` (tests, custom maps).
    public var environmentOverride: EnvironmentMap? {
        get { driver.environmentOverride }
        set { driver.environmentOverride = newValue }
    }

    public var camera: OrbitCamera {
        get { driver.camera }
        set { driver.camera = newValue }
    }

    /// Called after a gesture or animation changes the camera (so a document can remember it).
    public var onCameraChange: ((OrbitCamera) -> Void)? {
        get { driver.onCameraChange }
        set { driver.onCameraChange = newValue }
    }
    /// Ray-traced accumulation progress: samples done so far and the target (`settings.rayTracing.samples`); called
    /// on the main thread after each accumulated frame and with (0, target) when accumulation restarts.
    public var onAccumulation: ((_ done: Int, _ target: Int) -> Void)? {
        get { driver.onAccumulation }
        set { driver.onAccumulation = newValue }
    }

    // MARK: Frame loop state

    typealias FramePlan = Render3DFrameDriver.FramePlan
    /// Ray-traced samples accumulated for the current image (reset to 0 by anything that changes it).
    var accumulatedSamples: Int { driver.accumulatedSamples }
    /// Seconds clock (tests replace it to control "moving" and "still").
    var clock: () -> CFTimeInterval {
        get { driver.clock }
        set { driver.clock = newValue }
    }
    /// Multiplies the frame's pixel jitter before it goes to MetalFX (its sign convention, calibrated by a test).
    static var denoiseJitterSign: Float {
        get { Render3DFrameDriver.denoiseJitterSign }
        set { Render3DFrameDriver.denoiseJitterSign = newValue }
    }
    /// Auto mode's on/off decision from the GPU times of moving frames.
    var interpolationPolicy: FrameInterpolationPolicy { driver.interpolationPolicy }
    /// Whether the last frame drawn came with an in-between frame (tests).
    var lastFrameInterpolated: Bool { driver.lastFrameInterpolated }
    /// The display's refresh interval, from the display link (tests set it).
    var displayInterval: CFTimeInterval {
        get { driver.displayInterval }
        set { driver.displayInterval = newValue }
    }
    /// The GPU time of the last finished frame, milliseconds (tests and timing).
    var lastFrameMilliseconds: Double? { driver.lastFrameMilliseconds }
    /// The tick after an interpolated frame draws nothing: its traced frame is presented then.
    private var holdTick = false

    private let device: RenderDevice
    /// The layer's drawables' residency set, added to the device's queue while the view lives.
    nonisolated(unsafe) private var layerResidency: (any MTLResidencySet)!
    private var displayLink: CADisplayLink?
    /// Where the current press began (view coordinates), to tell a click from a drag.
    private var pressPoint: CGPoint?
    private static let clickSlop: CGFloat = 4
    /// An edit gesture is under way (`onEditPress` took the press): drags go to `onEditDrag`, not the camera.
    private var editing = false

    private var metalLayer: CAMetalLayer { layer as! CAMetalLayer }

    // MARK: Init

    public init(device: RenderDevice) {
        self.device = device
        // The same failures OffscreenRenderer reports, but a view cannot throw from a convenience init: a view that
        // cannot draw is a programmer error on a Metal 4 device, so fail loudly.
        do {
            driver = try Render3DFrameDriver(device: device)
        } catch {
            fatalError("Render3DView could not set up its GPU resources: \(error.localizedDescription)")
        }
        super.init(frame: .zero)
        driver.onNeedsFrame = { [unowned self] in displayLink?.isPaused = false }
        driver.onBackgroundWork = { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.driver.applyFinishedBake() } }
        }
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        let layer = metalLayer
        layer.device = device.device
        layer.pixelFormat = Render3DFrameDriver.colorFormat
        layer.framebufferOnly = true
        layer.isOpaque = false
        layer.maximumDrawableCount = Render3DFrameDriver.framesInFlight
        layerResidency = layer.residencySet
        device.queue.addResidencySet(layer.residencySet)
    }

    /// The queue holds at most 32 residency sets: give the layer's back when the view goes.
    deinit {
        device.queue.removeResidencySet(layerResidency)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Render3DView is created in code") }

    public override func makeBackingLayer() -> CALayer { CAMetalLayer() }
    public override var wantsUpdateLayer: Bool { true }
    public override func updateLayer() {}
    public override var acceptsFirstResponder: Bool { true }

    // MARK: Size and window

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        displayLink?.invalidate()
        displayLink = nil
        if window != nil {
            let link = displayLink(target: self, selector: #selector(tick(_:)))
            link.isPaused = true
            link.add(to: .main, forMode: .common)
            displayLink = link
            updateDrawableSize()
            setNeedsRender()
        }
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawableSize()
        setNeedsRender()
    }

    public override func layout() {
        super.layout()
        updateDrawableSize()
        setNeedsRender()
    }

    /// drawableSize = bounds × backing scale.
    private func updateDrawableSize() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        metalLayer.contentsScale = scale
        let size = CGSize(width: (bounds.width * scale).rounded(), height: (bounds.height * scale).rounded())
        if metalLayer.drawableSize != size { metalLayer.drawableSize = size }
    }

    // MARK: Frame requests

    /// Asks for one frame on the next display refresh.
    ///
    /// Anything that changes the image comes through here: it restarts ray-traced accumulation (the view then draws a
    /// raster frame, and ray-traced samples once the camera has been still for 150 ms).
    public func setNeedsRender() {
        driver.setNeedsRender()
    }

    /// F: animates (0.25 s, ease-out) to `camera.framed(model.bounds)`.
    public func frameModel(animated: Bool = true) {
        guard let model else { return }
        move(to: camera.framed(model.bounds), animated: animated)
    }

    /// Where the camera is heading: the end of a running animation, else the camera itself (an agent's still taken
    /// right after it moved the camera uses this).
    public var cameraGoal: OrbitCamera { driver.cameraGoal }

    /// Moves the camera to `goal`: animated (0.25 s, ease-out) when the view is on screen, else at once.
    public func move(to goal: OrbitCamera, animated: Bool = true) {
        driver.move(to: goal, animated: animated && window != nil)
    }

    @objc private func tick(_ link: CADisplayLink) {
        let interval = link.targetTimestamp - link.timestamp
        if interval > 0 { driver.displayInterval = interval }
        if holdTick {
            // The traced frame of the last interpolated tick is presented on this refresh.
            holdTick = false
            return
        }
        let plan = driver.beginFrame()
        if plan != .none {
            do { try drawFrame(plan) } catch { NSLog("Render3DView: \(error.localizedDescription)") }
        }
        // The link keeps running while ray-traced samples are still to come (it also times the 150 ms stillness).
        if !driver.wantsFrame { link.isPaused = true }
    }

    func framePlan(now: CFTimeInterval) -> FramePlan { driver.framePlan(now: now) }

    // MARK: Input

    public override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        pressPoint = convert(event.locationInWindow, from: nil)
        driver.interacting = true
        driver.cancelAnimation()
        editing = onEditPress?(pressPoint!, event.modifierFlags) ?? false
        driver.wake()
    }

    public override func mouseDragged(with event: NSEvent) {
        if editing {
            onEditDrag?(convert(event.locationInWindow, from: nil))
            return
        }
        driver.changeCamera(camera.orbited(by: SIMD2(Float(event.deltaX), Float(event.deltaY))))
    }

    public override func mouseUp(with event: NSEvent) {
        driver.interacting = false
        driver.wake()
        let point = convert(event.locationInWindow, from: nil)
        if editing {
            // A click inside an edit gesture is the edit's: no onClick, no pick.
            editing = false
            pressPoint = nil
            onEditRelease?(point)
            return
        }
        guard let start = pressPoint else { return }
        pressPoint = nil
        guard hypot(point.x - start.x, point.y - start.y) <= Self.clickSlop else { return }
        onClick?(point, event.modifierFlags)
        guard let picking, let onPick else { return }
        // The ray goes against the mesh only: a marker under the click doesn't block it.
        let r = ray(through: point)
        if let hit = picking.intersect(origin: r.origin, direction: r.direction) { onPick(hit) }
    }

    /// World → clip for the current camera and the view's aspect, consistent with `ray(through:)` (Metal clip, z
    /// 0...1, reversed: near is 1).
    public var viewProjection: simd_float4x4 {
        Self.viewProjection(camera: camera.camera, viewSize: viewportSize)
    }

    /// The view's size in points.
    public var viewportSize: SIMD2<Float> { SIMD2(Float(bounds.width), Float(bounds.height)) }

    /// World → clip for `camera` in a view of `viewSize` points (a side under one point counts as one).
    public static func viewProjection(camera: Camera3D, viewSize: SIMD2<Float>) -> simd_float4x4 {
        Render3DFrameDriver.viewProjection(camera: camera, viewSize: viewSize)
    }

    /// The world-space ray through `point` (the view's own coordinates, AppKit y up) for the current camera and the
    /// view's aspect ratio: the field of view spans the narrower side, as in `Camera3D.projectionMatrix`.
    public func ray(through point: CGPoint) -> (origin: SIMD3<Float>, direction: SIMD3<Float>) {
        Render3DFrameDriver.ray(through: SIMD2(Float(point.x), Float(point.y)), camera: camera.camera,
                                viewSize: viewportSize)
    }

    public override func scrollWheel(with event: NSEvent) {
        let precise = event.hasPreciseScrollingDeltas
        if precise && !event.modifierFlags.contains(.command) {
            driver.changeCamera(camera.panned(by: SIMD2(Float(event.scrollingDeltaX), Float(event.scrollingDeltaY)),
                                              viewSize: viewportSize))
        } else {
            driver.changeCamera(camera.zoomed(by: exp(Float(event.scrollingDeltaY) * (precise ? 0.01 : 0.1))))
        }
    }

    public override func magnify(with event: NSEvent) {
        driver.changeCamera(camera.zoomed(by: 1 + Float(event.magnification)))
    }

    // MARK: Drawing

    private func drawFrame(_ plan: FramePlan) throws {
        let size = metalLayer.drawableSize
        let w = Int(size.width), h = Int(size.height)
        guard w > 0, h > 0 else { return }
        driver.viewSize = viewportSize
        try driver.prepareTargets(width: w, height: h)
        guard let drawable = metalLayer.nextDrawable() else { return }
        // An interpolated frame needs a second drawable for the in-between frame; without one it is a denoised frame.
        let between = plan == .interpolated ? metalLayer.nextDrawable() : nil
        holdTick = try driver.draw(plan, into: drawable, between: between)
    }

    // MARK: Snapshot and testing

    /// The current frame as an image, at bounds × backing scale (at least 1×1), through the same path as
    /// `renderForTesting` (a CAMetalLayer doesn't show up in `cacheDisplay`). Blocks until the GPU is done.
    public func snapshot() throws -> CGImage {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let size = CGSize(width: max((bounds.width * scale).rounded(), 1),
                          height: max((bounds.height * scale).rounded(), 1))
        return try renderForTesting(size: size)
    }

    /// Runs the same encode path into an offscreen bgra8Unorm_srgb texture of `size` instead of a drawable, waits,
    /// and reads it back (premultiplied, sRGB-encoded).
    func renderForTesting(size: CGSize) throws -> CGImage {
        driver.viewSize = viewportSize
        return try driver.renderForTesting(width: Int(size.width), height: Int(size.height))
    }

    /// One tick of the frame loop into the test texture instead of a drawable (waits, and returns what was drawn):
    /// the same plan, accumulation counting and callbacks as the display link's tick.
    @discardableResult
    func stepForTesting(size: CGSize) throws -> FramePlan {
        driver.viewSize = viewportSize
        return try driver.stepForTesting(width: Int(size.width), height: Int(size.height))
    }

    /// The last in-between frame of the test texture as an image (premultiplied, sRGB-encoded).
    func testInterpolatedImage(size: CGSize) throws -> CGImage {
        try driver.testInterpolatedImage(width: Int(size.width), height: Int(size.height))
    }

    /// The last frame of the test texture as an image (premultiplied, sRGB-encoded).
    func testImage(size: CGSize) throws -> CGImage {
        try driver.testImage(width: Int(size.width), height: Int(size.height))
    }
}
