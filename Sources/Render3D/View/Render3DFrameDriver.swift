import CoreGraphics
import Foundation
import Metal
import QuartzCore
import simd

/// One frame the driver rendered into a texture of its own (`Render3DFrameDriver.renderFrame`): sRGB-encoded,
/// premultiplied BGRA, top-left pixel at (0, 0), on the driver's device. The GPU may still be drawing it: it is done
/// once `readyEvent` reaches `readyValue`, which a compositor waits for on its queue, never on the CPU.
public struct Render3DFrame {
    /// A `bgra8Unorm` view of the frame (the bytes as the tone-map pass wrote them, read without sRGB decoding).
    public let texture: any MTLTexture
    public let readyEvent: any MTLSharedEvent
    public let readyValue: UInt64
}

/// The 3D viewer's frame loop without a host: the scene, the camera and its animation, the settings, the targets, and
/// the ray-traced accumulation, denoiser and frame interpolation state. It decides what each frame draws
/// (`framePlan`) and encodes it into a drawable (`Render3DView`) or into textures of its own (`renderFrame`, for a
/// compositor such as MetalGraphics' `RenderViewport`).
///
/// Not thread-safe: one thread owns it (the main thread for `Render3DView`, a window's UI render thread for the
/// viewport host). Only environment bakes run elsewhere, off any thread, and come back through a lock
/// (`applyFinishedBake`), announced by `onBackgroundWork`.
///
/// GPU: up to 3 frames in flight; frame N waits for frame N−3 (its allocator, command buffer and uniform slot) and
/// signals `event` with N. `renderFrame` never waits for a frame: it returns nil while frame N−3 still runs.
public final class Render3DFrameDriver {
    // MARK: Scene

    public var model: GPUModel? {
        didSet {
            guard model !== oldValue else { return }
            if let model, model.bounds != oldValue?.bounds {
                animation = nil
                camera = .framing(model.bounds)
                onCameraChange?(camera)
            }
            markersDirty = true
            setNeedsRender()
        }
    }

    /// Pins drawn over the model (unlit spheres, one instanced draw). Uploaded before the next frame.
    public var markers: [Marker3D] = [] {
        didSet {
            guard markers != oldValue else { return }
            markersDirty = true
            setNeedsRender()
        }
    }

    /// Line segments drawn over the model (unlit, depth-tested with a small bias, optionally x-ray: see `Lines3D`),
    /// one instanced draw. Uploaded before the next frame, and only when they change.
    public var lines = Lines3D() {
        didSet {
            guard lines != oldValue else { return }
            linesDirty = true
            setNeedsRender()
        }
    }

    /// Replaces the markers' default radius (the model's bounds radius × 0.018).
    public var markerRadius: Float? {
        didSet {
            guard markerRadius != oldValue else { return }
            markersDirty = true
            setNeedsRender()
        }
    }

    public var settings = RenderSettings() { didSet { setNeedsRender() } }

    /// Lights the model instead of the bundled environment named by `settings.environment` (tests, custom maps).
    public var environmentOverride: EnvironmentMap? { didSet { setNeedsRender() } }

    public var camera: OrbitCamera {
        didSet {
            lastCameraChange = clock()
            invalidate(keepDenoiserHistory: true)
        }
    }

    /// The host's size in points: the lines' width is in points, and picking rays and pans use it.
    public var viewSize = SIMD2<Float>(1, 1)

    /// Called after a gesture or animation changes the camera (so a document can remember it), on the owning thread.
    public var onCameraChange: ((OrbitCamera) -> Void)?
    /// Ray-traced accumulation progress: samples done so far and the target (`settings.rayTracing.samples`); called
    /// on the owning thread after each accumulated frame and with (0, target) when accumulation restarts.
    public var onAccumulation: ((_ done: Int, _ target: Int) -> Void)?
    /// Called on the owning thread whenever the driver wants a frame it did not have to before (an invalidation, a
    /// wake): the host starts its frame loop (`wantsFrame` says when to stop it).
    public var onNeedsFrame: (() -> Void)?
    /// Called on any thread when work off the owning thread finished (an environment bake): the host, on its own
    /// thread, calls `applyFinishedBake()`, which asks for a frame when the image changed.
    public var onBackgroundWork: (@Sendable () -> Void)?

    // MARK: Frame loop state

    /// What a frame draws: nothing, a raster frame, a denoised ray-traced frame (one sample at the reduced size,
    /// MetalFX-denoised and upscaled: while moving with `rayTracing.whileMoving`), the same plus the MetalFX
    /// in-between frame shown a refresh before it (`rayTracing.frameInterpolation`), or one more accumulated
    /// full-size sample (while still).
    public enum FramePlan: Sendable { case none, raster, denoised, interpolated, sample }
    /// Ray-traced samples accumulated for the current image (reset to 0 by anything that changes it).
    public private(set) var accumulatedSamples = 0
    /// Whether the raster frame of the current image has been drawn (ray tracing starts from it: while n < 4 it is
    /// what the screen shows).
    private var rasterFrameCurrent = false
    private var lastCameraChange: CFTimeInterval = -.infinity
    /// The camera counts as moving for this long after its last change.
    static let stillDelay: CFTimeInterval = 0.15
    /// Seconds clock (tests replace it to control "moving" and "still").
    var clock: () -> CFTimeInterval = CACurrentMediaTime
    /// Samples shown raster-only before the accumulation takes over the screen.
    private static let rasterSamples = 4
    /// The same after a denoised frame, which looks better than a few accumulated samples.
    static let denoisedHoldSamples = 16
    /// Multiplies the frame's pixel jitter before it goes to MetalFX (its sign convention, calibrated by a test).
    nonisolated(unsafe) static var denoiseJitterSign: Float = 1
    /// A frame was asked for (an invalidation or a wake) and not drawn yet.
    private var needsFrame = true
    /// A gesture is under way: the host keeps its frame loop running (it also times the 150 ms stillness).
    public var interacting = false
    private struct Animation { var from: OrbitCamera, to: OrbitCamera, start: CFTimeInterval }
    private var animation: Animation?
    private static let animationDuration: CFTimeInterval = 0.25

    // MARK: Denoiser state

    /// Whether the screen shows a denoised frame (so the accumulation takes over after `denoisedHoldSamples`).
    private var showingDenoised = false
    /// The denoiser's temporal history matches the current image except for the camera (anything else resets it).
    private var denoiseHistoryValid = false
    /// The last denoised frame's unjittered view-projection (the motion vectors point back to it).
    private var lastDenoisedViewProjection = matrix_identity_float4x4
    /// Counts denoised frames (1...1024): seeds their random sequences and picks their jitter.
    private var denoiseFrame = 0
    private lazy var denoiserSupported = DenoisedUpscaler.isSupported(device)
    /// Ordering between the G-buffer pass, MetalFX, the composite and the tone-map pass of a denoised frame.
    private let denoiseFence: any MTLFence

    // MARK: Frame interpolation state

    private lazy var interpolatorSupported = FrameInterpolator.isSupported(device)
    /// Auto mode's on/off decision from the GPU times of moving frames.
    private(set) var interpolationPolicy = FrameInterpolationPolicy()
    /// The interpolator's history holds the previous denoised frame (it was encoded for it).
    private var interpolationHistoryValid = false
    /// Whether the last frame drawn came with an in-between frame.
    public private(set) var lastFrameInterpolated = false
    /// The display's refresh interval (the view's display link sets it; `renderFrame` measures it).
    public var displayInterval: CFTimeInterval = 1.0 / 60
    /// GPU start and end timestamps per frame slot, and whether a slot's frame is one auto mode measures.
    private let timestamps: (any MTL4CounterHeap)?
    private let timestampFrequency: Double
    private var measuredSlot = [Bool](repeating: false, count: 3)
    /// Whether a slot's frame was a moving (denoised) one, the frames auto mode decides from.
    private var movingSlot = [Bool](repeating: false, count: 3)
    /// The GPU time of the last finished frame, milliseconds (tests and timing).
    public private(set) var lastFrameMilliseconds: Double?

    let device: RenderDevice
    private let scene: SceneEncoder

    // MARK: GPU state

    static let framesInFlight = 3
    static let colorFormat = MTLPixelFormat.bgra8Unorm_srgb
    /// One slot of FrameUniforms, 256-byte aligned; one slot per frame in flight, in one buffer made once.
    private static let uniformSlot = SceneEncoder.uniformSlot

    private let allocators: [any MTL4CommandAllocator]
    private let commandBuffers: [any MTL4CommandBuffer]
    /// Frame N signals it with N when done: the readiness event of `renderFrame`'s frames.
    let event: any MTLSharedEvent
    /// Frames submitted so far.
    private(set) var frameCount: UInt64 = 0
    private let uniforms: any MTLBuffer
    private let sampleCount: Int
    private let markerInstances: MarkerInstances
    private var markersDirty = false
    private let lineInstances: LineInstances
    private var linesDirty = false

    /// The HDR targets for one size, the final pass (its texture is set per frame), the residency set that holds
    /// them and the uniforms. `readback` is only made for the test path; `outputs` only for `renderFrame`.
    private struct Targets {
        var width: Int, height: Int
        var hdr: HDRTargets
        var finalPass: MTL4RenderPassDescriptor
        var readback: (any MTLTexture)?
        var residency: any MTLResidencySet
        /// Made the first time the driver traces rays at this size.
        var accumulation: AccumulationTargets?
        /// Made the first time the driver draws a denoised frame at this size (and remade when `movingScale` changes).
        var denoise: DenoiseTargets?
        /// The in-between frame's test texture (made with `readback`).
        var interpolatedReadback: (any MTLTexture)?
        /// Depth of field, bloom and vignette at this size, made the first time a frame uses one.
        var post: PostProcessor?
        /// `renderFrame`'s own textures, one per frame slot, made the first time it renders at this size.
        var outputs: [Output?] = Array(repeating: nil, count: Render3DFrameDriver.framesInFlight)
    }
    /// The reduced-size G-buffer of denoised frames, the MetalFX stage that upscales it to the view's size, and the
    /// frame interpolator (made the first time a frame is interpolated, remade when the background's transparency
    /// changes).
    private struct DenoiseTargets {
        var gbuffer: GBufferTargets
        var upscaler: DenoisedUpscaler
        var interpolator: FrameInterpolator?
    }
    /// One slot's output of `renderFrame`: the frame, and the in-between frame of an interpolated one (made on the
    /// first interpolated frame). Each is rendered as `bgra8Unorm_srgb` and handed over as a `bgra8Unorm` view.
    private struct Output {
        var frame: any MTLTexture, frameView: any MTLTexture
        var between: (any MTLTexture)?, betweenView: (any MTLTexture)?
    }
    private var targets: Targets?
    private var testTargets: Targets?
    /// The traced frame of an interpolated pair, shown by the `renderFrame` after the one that showed its in-between.
    private var heldFrame: Render3DFrame?
    /// When `renderFrame` last ran: consecutive calls measure the display's refresh.
    private var lastRenderFrameTime: CFTimeInterval?
    /// `renderFrame`'s textures' storage (tests read them back with `.shared`).
    var outputStorage: MTLStorageMode = .private

    // MARK: Environment state

    /// The environment drawn with: the last baked one, or a flat grey until the first is ready.
    private var environment: EnvironmentMap
    /// Which bundled environment `environment` is (nil while it is the placeholder).
    private var loadedEnvironment: BundledEnvironment?
    /// The bundled environment being baked off the owning thread, if any.
    private var bakingEnvironment: BundledEnvironment?
    /// Where a bake leaves its result for the owning thread.
    private let bakes = BakeMailbox()

    // MARK: Init

    public init(device: RenderDevice) throws {
        self.device = device
        scene = try SceneEncoder(device: device)
        markerInstances = MarkerInstances(device: device)
        lineInstances = LineInstances(device: device)
        var a = [any MTL4CommandAllocator](), c = [any MTL4CommandBuffer]()
        for _ in 0..<Self.framesInFlight {
            guard let alloc = device.device.makeCommandAllocator(), let cb = device.device.makeCommandBuffer() else {
                throw Render3DError.resource("command allocator or buffer")
            }
            a.append(alloc)
            c.append(cb)
        }
        allocators = a
        commandBuffers = c
        guard let event = device.device.makeSharedEvent(),
              let u = device.device.makeBuffer(length: Self.uniformSlot * Self.framesInFlight,
                                               options: .storageModeShared),
              let fence = device.device.makeFence() else {
            throw Render3DError.resource("event, fence or frame buffer")
        }
        self.event = event
        uniforms = u
        denoiseFence = fence
        let hd = MTL4CounterHeapDescriptor()
        hd.type = .timestamp
        hd.count = 2 * Self.framesInFlight
        timestamps = try? device.device.makeCounterHeap(descriptor: hd)
        timestampFrequency = Double(device.device.queryTimestampFrequency())
        sampleCount = device.device.supportsTextureSampleCount(4) ? 4 : 1
        environment = try EnvironmentMap.uniform(SIMD3(0.5, 0.5, 0.5), device: device)
        camera = .framing(Bounds3D(min: SIMD3(repeating: -1), max: SIMD3(repeating: 1)))
    }

    // MARK: Frame requests

    /// Asks for a frame. Anything that changes the image comes through here: it restarts ray-traced accumulation
    /// (the driver then draws a raster frame, and ray-traced samples once the camera has been still for 150 ms).
    public func setNeedsRender() {
        invalidate(keepDenoiserHistory: false)
    }

    /// The image changed: restart accumulation and draw again. Only a camera move keeps the denoiser's history (its
    /// motion vectors account for it); anything else would smear the old image into the new one.
    private func invalidate(keepDenoiserHistory: Bool) {
        if !keepDenoiserHistory { denoiseHistoryValid = false }
        rasterFrameCurrent = false
        if accumulatedSamples != 0 {
            accumulatedSamples = 0
            onAccumulation?(0, accumulationTarget)
        }
        wake()
    }

    /// Asks for a frame without changing the image (the frame loop runs: a gesture began or ended).
    public func wake() {
        needsFrame = true
        onNeedsFrame?()
    }

    /// Whether the host should keep running its frame loop: a frame was asked for, the camera animates, a gesture is
    /// under way, or ray-traced samples are still to come (the loop also times the 150 ms stillness).
    public var wantsFrame: Bool {
        needsFrame || animation != nil || interacting || (tracing && accumulationPending) || heldFrame != nil
    }

    /// When a host without a display link draws next.
    public enum NextFrame: Equatable, Sendable {
        /// Not until something changes (every change calls `onNeedsFrame`).
        case none
        /// On the next refresh.
        case nextRefresh
        /// After this many seconds: the camera must be still for `stillDelay` before samples accumulate.
        case after(CFTimeInterval)
    }

    /// When the next frame is due, for a host that asks for frames one at a time (`renderFrame`): unlike the view's
    /// display link, it waits out the camera's stillness with one timer instead of a refresh per frame, and a gesture
    /// that doesn't move the camera draws nothing.
    public var nextFrame: NextFrame {
        if needsFrame || animation != nil || heldFrame != nil { return .nextRefresh }
        guard tracing && accumulationPending else { return .none }
        let left = Self.stillDelay - (clock() - lastCameraChange)
        return left > 0 ? .after(left) : .nextRefresh
    }

    /// F: animates (0.25 s, ease-out) to `camera.framed(model.bounds)`.
    public func frameModel(animated: Bool = true) {
        guard let model else { return }
        move(to: camera.framed(model.bounds), animated: animated)
    }

    /// Where the camera is heading: the end of a running animation, else the camera itself.
    public var cameraGoal: OrbitCamera { animation?.to ?? camera }

    /// Moves the camera to `goal`, animated (0.25 s, ease-out) or at once.
    public func move(to goal: OrbitCamera, animated: Bool = true) {
        if animated {
            animation = Animation(from: camera, to: goal, start: CACurrentMediaTime())
            setNeedsRender()
        } else {
            animation = nil
            camera = goal
            onCameraChange?(camera)
        }
    }

    /// Stops a running camera animation where it is (a gesture took over).
    public func cancelAnimation() { animation = nil }

    /// A gesture's camera: stops a running animation, and reports a change.
    public func changeCamera(_ new: OrbitCamera) {
        animation = nil
        guard new != camera else { return }
        camera = new
        onCameraChange?(new)
    }

    /// Orbits by a drag of `delta` points (y down), as a mouse drag on `Render3DView` does.
    public func orbit(by delta: SIMD2<Float>) { changeCamera(camera.orbited(by: delta)) }

    /// Pans by `delta` points (y down, as two-finger scrolling) in a view of `viewSize`.
    public func pan(by delta: SIMD2<Float>) { changeCamera(camera.panned(by: delta, viewSize: viewSize)) }

    /// Zooms by `factor` (above 1 moves closer).
    public func zoom(by factor: Float) { changeCamera(camera.zoomed(by: factor)) }

    /// Starts a frame: steps the camera animation, then says what the frame draws and clears the request.
    func beginFrame() -> FramePlan {
        if let a = animation {
            let t = Float(min((CACurrentMediaTime() - a.start) / Self.animationDuration, 1))
            let eased = 1 - (1 - t) * (1 - t) * (1 - t)
            camera = a.from.interpolated(to: a.to, eased)   // didSet marks a frame
            onCameraChange?(camera)
            if t >= 1 { animation = nil }
        }
        let plan = framePlan(now: clock())
        needsFrame = false
        return plan
    }

    /// Whether the current image is drawn with ray tracing available: enabled, supported, a lit view mode, a model.
    private var tracing: Bool {
        guard let model, model.drawList.count > 0 else { return false }
        return SceneEncoder.usesRayTracing(settings, device: device)
    }

    /// Whether changed images are drawn as denoised ray-traced frames (instead of raster ones). Not in wireframe:
    /// the denoised frame is traced at reduced size and blended over time, which thins one-pixel edge lines and makes
    /// them trail the model while it turns; raster frames draw them sharp every frame (the still image is traced).
    private var denoising: Bool {
        tracing && settings.rayTracing.whileMoving && denoiserSupported && settings.viewMode != .wireframe
    }

    /// Whether denoised frames come with an in-between frame: always, or in auto mode once they stop fitting in a
    /// display refresh.
    private var interpolating: Bool {
        guard denoising, interpolatorSupported else { return false }
        switch settings.rayTracing.frameInterpolation {
        case .off: return false
        case .auto: return interpolationPolicy.active
        case .always: return true
        }
    }

    private var accumulationTarget: Int { max(settings.rayTracing.samples, 1) }
    private var accumulationPending: Bool { !rasterFrameCurrent || accumulatedSamples < accumulationTarget }

    /// What the next frame draws. Without ray tracing: a frame when one was asked for. With it: a frame of the changed
    /// image first (denoised ray tracing when `whileMoving` and MetalFX allow, else raster); then, once the camera has
    /// been still for `stillDelay`, one ray-traced sample per frame until `rayTracing.samples` are in; then nothing.
    func framePlan(now: CFTimeInterval) -> FramePlan {
        guard tracing else { return needsFrame ? .raster : .none }
        if !rasterFrameCurrent { return denoising ? (interpolating ? .interpolated : .denoised) : .raster }
        if now - lastCameraChange < Self.stillDelay { return .none }
        return accumulatedSamples < accumulationTarget ? .sample : .none
    }

    // MARK: Camera geometry

    /// World → clip for the current camera at `viewSize`'s aspect, consistent with `ray(through:)`.
    public var viewProjection: simd_float4x4 {
        Self.viewProjection(camera: camera.camera, viewSize: viewSize)
    }

    /// World → clip for `camera` in a view of `viewSize` points (a side under one point counts as one).
    public static func viewProjection(camera: Camera3D, viewSize: SIMD2<Float>) -> simd_float4x4 {
        let aspect = max(viewSize.x, 1) / max(viewSize.y, 1)
        return camera.projectionMatrix(aspect: aspect) * camera.viewMatrix
    }

    /// The world-space ray through `point` (points in a view of `viewSize`, y up) for the current camera.
    public func ray(through point: SIMD2<Float>) -> (origin: SIMD3<Float>, direction: SIMD3<Float>) {
        Self.ray(through: point, camera: camera.camera, viewSize: viewSize)
    }

    /// The world-space ray through `point` (y up) in a view of `viewSize` points: the field of view spans the
    /// narrower side, as in `Camera3D.projectionMatrix`.
    public static func ray(through point: SIMD2<Float>, camera cam: Camera3D, viewSize: SIMD2<Float>)
        -> (origin: SIMD3<Float>, direction: SIMD3<Float>) {
        let w = max(viewSize.x, 1), h = max(viewSize.y, 1)
        let ndc = SIMD2(point.x / w * 2 - 1, point.y / h * 2 - 1)
        let aspect = w / h
        let tanHalf = tan(cam.fieldOfView * .pi / 360)
        let halfWidth = aspect >= 1 ? tanHalf * aspect : tanHalf
        let halfHeight = aspect >= 1 ? tanHalf : tanHalf / aspect
        // The camera's right, up and back axes are the rows of the view matrix.
        let m = cam.viewMatrix
        let right = SIMD3(m.columns.0.x, m.columns.1.x, m.columns.2.x)
        let up = SIMD3(m.columns.0.y, m.columns.1.y, m.columns.2.y)
        let back = SIMD3(m.columns.0.z, m.columns.1.z, m.columns.2.z)
        let direction = simd_normalize(right * (ndc.x * halfWidth) + up * (ndc.y * halfHeight) - back)
        return (cam.position, direction)
    }

    // MARK: Rendering into textures of its own

    /// The next frame at `width`×`height` pixels into a texture of the driver's own (one per frame slot, so a
    /// compositor reads one while the next renders), or nil when there is nothing new to show: nothing changed, or
    /// frame N−3 is still on the GPU (it never waits for one; ask again on the next refresh while `wantsFrame`).
    /// After an interpolated frame it returns the in-between frame, and the traced frame on the next call.
    /// A new size restarts accumulation, as a resized view does. Waits for the GPU only when targets are made or
    /// remade (a new size, the first ray-traced, denoised or post-processed frame) and when the markers or lines
    /// change.
    public func renderFrame(width: Int, height: Int) throws -> Render3DFrame? {
        guard width > 0, height > 0 else { throw Render3DError.resource("image size \(width)x\(height)") }
        let now = CACurrentMediaTime()
        if let last = lastRenderFrameTime, now - last > 1.0 / 250, now - last < 1.0 / 25 {
            // Consecutive frames: follow the display's refresh (interpolated frames' time step, auto mode).
            displayInterval += (now - last - displayInterval) * 0.2
        }
        lastRenderFrameTime = now
        applyFinishedBake()
        if let held = heldFrame {
            heldFrame = nil
            return held
        }
        if targets.map({ $0.width != width || $0.height != height }) ?? false { setNeedsRender() }
        // Frame N reuses frame N−3's slot: skip this refresh rather than wait for it.
        let n = frameCount + 1
        if n > UInt64(Self.framesInFlight), event.signaledValue < n - UInt64(Self.framesInFlight) { return nil }
        let plan = beginFrame()
        guard plan != .none else { return nil }
        var t = try self.targets(width: width, height: height, readback: false)
        let slot = Int(n % UInt64(Self.framesInFlight))
        let output = try self.output(&t, slot: slot, between: plan == .interpolated)
        targets = t
        try encodeFrame(plan, targets: t, finalTexture: output.frame, drawable: nil,
                        betweenTexture: plan == .interpolated ? output.between : nil, readback: false)
        let frame = Render3DFrame(texture: output.frameView, readyEvent: event, readyValue: frameCount)
        if lastFrameInterpolated, let between = output.betweenView {
            heldFrame = frame
            return Render3DFrame(texture: between, readyEvent: event, readyValue: frameCount)
        }
        return frame
    }

    /// Slot `slot`'s output textures at `t`'s size. Every slot's are made together on first use (and the in-between
    /// frames' on the first interpolated frame), after waiting for the GPU, since the residency set changes.
    private func output(_ t: inout Targets, slot: Int, between: Bool) throws -> Output {
        if let o = t.outputs[slot], !between || o.between != nil { return o }
        try waitIdle()
        for s in 0..<Self.framesInFlight { t.outputs[s] = try makeOutput(&t, slot: s, between: between) }
        t.residency.commit()
        return t.outputs[slot]!
    }

    private func makeOutput(_ t: inout Targets, slot: Int, between: Bool) throws -> Output {
        func make() throws -> (any MTLTexture, any MTLTexture) {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: Self.colorFormat, width: t.width,
                                                             height: t.height, mipmapped: false)
            d.usage = [.renderTarget, .shaderRead, .pixelFormatView]
            d.storageMode = outputStorage
            guard let texture = device.device.makeTexture(descriptor: d),
                  let view = texture.makeTextureView(pixelFormat: .bgra8Unorm) else {
                throw Render3DError.resource("frame texture")
            }
            texture.label = "Render3D frame"
            return (texture, view)
        }
        var o: Output
        if let existing = t.outputs[slot] {
            o = existing
        } else {
            let (frame, view) = try make()
            o = Output(frame: frame, frameView: view)
            t.residency.addAllocations([frame])
        }
        if between && o.between == nil {
            let (texture, view) = try make()
            o.between = texture
            o.betweenView = view
            t.residency.addAllocations([texture])
        }
        return o
    }

    // MARK: Drawing

    /// Encodes the frame `plan` says and does the ray-tracing bookkeeping after it was submitted. With `drawable`
    /// (and `between`, a second drawable for an interpolated frame) it presents them; returns whether the traced
    /// frame was presented a refresh after an in-between one.
    @discardableResult
    private func encodeFrame(_ plan: FramePlan, targets t: Targets, finalTexture: any MTLTexture,
                             drawable: (any CAMetalDrawable)?, between: (any CAMetalDrawable)? = nil,
                             betweenTexture: (any MTLTexture)? = nil, readback: Bool) throws -> Bool {
        lastFrameInterpolated = false
        var presentedLater = false
        switch plan {
        case .sample:
            let n = accumulatedSamples
            presentedLater = try encodeFrame(targets: t, finalTexture: finalTexture, drawable: drawable, sample: n,
                                             denoised: false, readback: readback)
            accumulatedSamples = n + 1
            onAccumulation?(accumulatedSamples, accumulationTarget)
        case .denoised, .interpolated:
            let target = plan == .interpolated
                ? (between?.texture ?? betweenTexture ?? (readback ? t.interpolatedReadback : nil)) : nil
            presentedLater = try encodeFrame(targets: t, finalTexture: finalTexture, drawable: drawable, sample: nil,
                                             denoised: true, interpolatedTexture: target, between: between,
                                             readback: readback)
            rasterFrameCurrent = true
            showingDenoised = true
        case .raster, .none:
            presentedLater = try encodeFrame(targets: t, finalTexture: finalTexture, drawable: drawable, sample: nil,
                                             denoised: false, readback: readback)
            if tracing { rasterFrameCurrent = true }
            showingDenoised = false
        }
        if plan != .interpolated { interpolationHistoryValid = false }
        return presentedLater
    }

    /// The denoiser's targets for the current size and `movingScale`, made on first use (waits for the GPU: the
    /// residency set changes). A new one starts without history.
    private func denoiseTargets(readback: Bool) throws -> DenoiseTargets {
        guard var t = readback ? testTargets : targets else { throw Render3DError.resource("render targets") }
        let input = DenoisedUpscaler.inputSize(outputWidth: t.width, outputHeight: t.height,
                                               scale: settings.rayTracing.movingScale, device: device)
        if let d = t.denoise, d.gbuffer.width == input.width, d.gbuffer.height == input.height { return d }
        try waitIdle()
        if let old = t.denoise { t.residency.removeAllocations(old.gbuffer.allocations + old.upscaler.allocations) }
        let gbuffer = try SceneEncoder.makeGBufferTargets(device: device, width: input.width, height: input.height,
                                                          usage: DenoisedUpscaler.inputUsage)
        let upscaler = try DenoisedUpscaler(device: device, inputWidth: input.width, inputHeight: input.height,
                                            outputWidth: t.width, outputHeight: t.height)
        t.residency.addAllocations(gbuffer.allocations + upscaler.allocations)
        t.residency.commit()
        let d = DenoiseTargets(gbuffer: gbuffer, upscaler: upscaler)
        t.denoise = d
        if readback { testTargets = t } else { targets = t }
        denoiseHistoryValid = false
        interpolationHistoryValid = false
        showingDenoised = false
        interpolationPolicy.reset()
        return d
    }

    /// The frame interpolator for the current denoise targets and background, made on first use (waits for the GPU:
    /// the residency set changes). A new one starts without history.
    private func interpolator(readback: Bool) throws -> FrameInterpolator {
        guard var t = readback ? testTargets : targets, var d = t.denoise else {
            throw Render3DError.resource("denoise targets")
        }
        let withAlpha = if case .transparent = settings.background { true } else { false }
        if let i = d.interpolator, i.withAlpha == withAlpha { return i }
        try waitIdle()
        if let old = d.interpolator { t.residency.removeAllocations(old.allocations) }
        let i = try FrameInterpolator(device: device, inputWidth: d.gbuffer.width, inputHeight: d.gbuffer.height,
                                      outputWidth: t.width, outputHeight: t.height, withAlpha: withAlpha)
        t.residency.addAllocations(i.allocations)
        t.residency.commit()
        d.interpolator = i
        t.denoise = d
        if readback { testTargets = t } else { targets = t }
        interpolationHistoryValid = false
        return i
    }

    /// The post-effects stage for the current size, made on first use (waits for the GPU: the residency set grows).
    private func postProcessor(readback: Bool) throws -> PostProcessor {
        guard var t = readback ? testTargets : targets else { throw Render3DError.resource("render targets") }
        if let p = t.post { return p }
        try waitIdle()
        let p = try PostProcessor(device: device, width: t.width, height: t.height)
        t.residency.addAllocations(p.allocations)
        t.residency.commit()
        t.post = p
        if readback { testTargets = t } else { targets = t }
        return p
    }

    /// Reads the GPU time of the frame that last used `slot` into `lastFrameMilliseconds`, and feeds auto mode with
    /// it when it was a moving (denoised) frame. Call once that frame is done.
    func collectFrameTime(slot: Int) {
        guard measuredSlot[slot], let timestamps, timestampFrequency > 0 else { return }
        measuredSlot[slot] = false
        guard let data = try? timestamps.resolveCounterRange(slot * 2..<(slot * 2 + 2)), data.count >= 16 else { return }
        let (start, end) = data.withUnsafeBytes { ($0.load(fromByteOffset: 0, as: UInt64.self),
                                                   $0.load(fromByteOffset: 8, as: UInt64.self)) }
        guard end > start else { return }
        let ms = Double(end - start) / timestampFrequency * 1000
        lastFrameMilliseconds = ms
        if movingSlot[slot] { interpolationPolicy.record(frameMilliseconds: ms, displayInterval: displayInterval) }
    }

    /// The accumulation targets of the current size, made on first use (waits for the GPU: the residency set grows).
    private func accumulationTargets(readback: Bool) throws -> AccumulationTargets {
        guard var t = readback ? testTargets : targets else { throw Render3DError.resource("render targets") }
        if let a = t.accumulation { return a }
        try waitIdle()
        let a = try SceneEncoder.makeAccumulationTargets(device: device, hdr: t.hdr, separateSample: true)
        t.residency.addAllocations(a.allocations)
        t.residency.commit()
        t.accumulation = a
        if readback { testTargets = t } else { targets = t }
        return a
    }

    /// The environment to light with. A bundled one that is not ready yet bakes off the owning thread: the previous
    /// environment (or the grey placeholder) keeps drawing, and `onBackgroundWork` says when the new one arrived.
    private func currentEnvironment() -> EnvironmentMap {
        if let environmentOverride { return environmentOverride }
        let wanted = settings.environment
        if loadedEnvironment != wanted && bakingEnvironment != wanted {
            bakingEnvironment = wanted
            let device = device, bakes = bakes, done = onBackgroundWork
            Task.detached(priority: .userInitiated) {
                let map = try? EnvironmentMap.bundled(wanted, device: device)
                bakes.put(wanted, map)
                done?()
            }
        }
        return environment
    }

    /// Takes the result of a finished environment bake, if any, on the owning thread: lights with it and asks for a
    /// frame when it is the environment wanted. Cheap when there is none (`renderFrame` calls it every frame).
    public func applyFinishedBake() {
        guard bakingEnvironment != nil, let (wanted, map) = bakes.take() else { return }
        if bakingEnvironment == wanted { bakingEnvironment = nil }
        guard let map, settings.environment == wanted else { return }
        environment = map
        loadedEnvironment = wanted
        setNeedsRender()
    }

    /// The HDR and final targets for `width`×`height`. A size change waits for the GPU to go idle first, since an
    /// in-flight frame may still hold the old textures.
    private func targets(width: Int, height: Int, readback: Bool) throws -> Targets {
        if let t = readback ? testTargets : targets, t.width == width, t.height == height { return t }
        try waitIdle()
        let t = try makeTargets(width: width, height: height, readback: readback)
        if readback { testTargets = t } else { targets = t }
        return t
    }

    private func makeTargets(width: Int, height: Int, readback: Bool) throws -> Targets {
        let hdr = try SceneEncoder.makeHDRTargets(device: device, width: width, height: height, samples: sampleCount)
        var allocations: [any MTLAllocation] = [uniforms] + hdr.allocations
        var read: (any MTLTexture)?, between: (any MTLTexture)?
        if readback {
            let rd = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: Self.colorFormat, width: width,
                                                              height: height, mipmapped: false)
            rd.usage = .renderTarget
            rd.storageMode = .shared
            guard let r = device.device.makeTexture(descriptor: rd),
                  let r2 = device.device.makeTexture(descriptor: rd) else { throw Render3DError.resource("readback") }
            read = r
            between = r2
            allocations += [r, r2]
        }
        let residency = try device.device.makeResidencySet(descriptor: MTLResidencySetDescriptor())
        residency.addAllocations(allocations)
        residency.commit()
        return Targets(width: width, height: height, hdr: hdr, finalPass: SceneEncoder.makeFinalPass(texture: read),
                       readback: read, residency: residency, interpolatedReadback: between)
    }

    /// Blocks until every submitted frame is done.
    func waitIdle() throws {
        guard frameCount > 0 else { return }
        guard event.wait(untilSignaledValue: frameCount, timeoutMS: 10_000) else { throw Render3DError.timeout }
    }

    /// Encodes and submits one frame into `finalTexture` (a drawable's texture, a texture of the driver's own, or the
    /// test texture): the scene pass (a raster frame, an accumulated sample, or with `denoised` the reduced G-buffer
    /// plus MetalFX and the alpha composite), then the tone-map pass. With `interpolatedTexture` (a denoised frame
    /// only) MetalFX also makes the frame halfway from the previous denoised one, tone-mapped into that texture; with
    /// `between` (its drawable) it is presented at once and the traced frame a display refresh later (returns true).
    private func encodeFrame(targets t: Targets, finalTexture: any MTLTexture,
                             drawable: (any CAMetalDrawable)?, sample: Int?, denoised: Bool,
                             interpolatedTexture: (any MTLTexture)? = nil, between: (any CAMetalDrawable)? = nil,
                             readback: Bool) throws -> Bool {
        let env = currentEnvironment()
        let accumulation = try sample == nil ? nil : accumulationTargets(readback: readback)
        let denoise = try denoised ? denoiseTargets(readback: readback) : nil
        let interpolator = try denoise != nil && interpolatedTexture != nil ? interpolator(readback: readback) : nil
        let post = try PostProcessor.applies(settings) ? postProcessor(readback: readback) : nil
        // While samples accumulate, the screen keeps the last denoised frame (when that is what it showed).
        let held = sample != nil && showingDenoised
            ? (readback ? testTargets : targets)?.denoise?.upscaler.output : nil
        if linesDirty {
            // Same for the line table.
            try waitIdle()
            try lineInstances.update(lines)
            linesDirty = false
        }
        if markersDirty {
            // The table is rewritten in place, so no frame may still be reading it.
            try waitIdle()
            let radius = markerRadius ?? Marker3D.defaultRadius(boundsRadius: model?.bounds.radius ?? 0)
            try markerInstances.update(markers, radius: radius)
            markersDirty = false
        }
        // Frame N waits for frame N−3, so its allocator, command buffer and uniform slot are free.
        frameCount += 1
        let n = frameCount
        if n > UInt64(Self.framesInFlight) {
            guard event.wait(untilSignaledValue: n - UInt64(Self.framesInFlight), timeoutMS: 10_000) else {
                frameCount -= 1
                throw Render3DError.timeout
            }
        }
        let slot = Int(n % UInt64(Self.framesInFlight))
        collectFrameTime(slot: slot)
        let aspect = Float(t.width) / Float(t.height)
        let address = uniforms.gpuAddress + UInt64(slot * Self.uniformSlot)
        let frameData: FrameUniforms
        if let denoise {
            denoiseFrame = denoiseFrame % 1024 + 1
            frameData = scene.frameUniforms(camera: camera.camera, aspect: aspect, settings: settings,
                                            environment: env, sample: denoiseFrame,
                                            size: (denoise.gbuffer.width, denoise.gbuffer.height),
                                            previousViewProjection: denoiseHistoryValid
                                                ? lastDenoisedViewProjection : nil)
            lastDenoisedViewProjection = frameData.unjitteredViewProjection
        } else {
            frameData = scene.frameUniforms(camera: camera.camera, aspect: aspect, settings: settings,
                                            environment: env, sample: sample ?? 0, size: (t.width, t.height))
        }
        uniforms.contents().advanced(by: slot * Self.uniformSlot).storeBytes(of: frameData, as: FrameUniforms.self)

        let allocator = allocators[slot], commandBuffer = commandBuffers[slot]
        allocator.reset()
        commandBuffer.beginCommandBuffer(allocator: allocator)
        commandBuffer.useResidencySet(t.residency)
        if let timestamps { commandBuffer.writeTimestamp(counterHeap: timestamps, index: slot * 2) }
        do {
            try scene.prepareLighting(model, settings: settings, rayTracing: sample != nil || denoised,
                                      into: commandBuffer)
        } catch {
            commandBuffer.endCommandBuffer()
            frameCount -= 1
            throw error
        }
        guard let sceneEncoder = commandBuffer.makeRenderCommandEncoder(
            descriptor: denoise?.gbuffer.pass ?? accumulation?.scenePass ?? t.hdr.pass) else {
            commandBuffer.endCommandBuffer()
            frameCount -= 1
            throw Render3DError.resource("render encoder")
        }
        var failure: Error?
        do {
            try scene.encodeScene(model, markers: markerInstances, lines: lineInstances,
                                  lineViewHeight: max(viewSize.y, 1), frame: address,
                                  drawBackground: SceneEncoder.drawsBackground(settings),
                                  sampleCount: denoise == nil ? sampleCount : 1,
                                  width: denoise?.gbuffer.width ?? t.width, height: denoise?.gbuffer.height ?? t.height,
                                  into: sceneEncoder, gbuffer: denoise != nil, meshlets: settings.meshletCulling)
        } catch { failure = error }
        if denoise != nil { sceneEncoder.updateFence(denoiseFence, afterEncoderStages: .fragment) }
        sceneEncoder.endEncoding()
        // A ray-traced sample is averaged into the accumulation; the screen keeps what it showed (the raster frame
        // still in `t.hdr.resolve`, or the last denoised frame) until a few samples are in, so the noisy first ones
        // never show.
        var shown = held ?? t.hdr.resolve
        if failure == nil, let denoise {
            let g = denoise.gbuffer
            let inputs = DenoiserInputs(color: g.color, depth: g.depth, diffuseAlbedo: g.diffuseAlbedo,
                                        specularAlbedo: g.specularAlbedo, normal: g.normal, roughness: g.roughness,
                                        motion: g.motion, specularHitDistance: g.specularHitDistance)
            let cam = camera.camera
            let frame = DenoiserFrame(jitter: SIMD2(frameData.jitterAndSize.x, frameData.jitterAndSize.y),
                                      jitterSign: Self.denoiseJitterSign, worldToView: cam.viewMatrix,
                                      viewToClip: cam.projectionMatrix(aspect: aspect),
                                      resetHistory: !denoiseHistoryValid)
            do {
                try denoise.upscaler.encode(inputs, frame: frame, slot: slot, fence: denoiseFence,
                                            into: commandBuffer)
            } catch { failure = error }
            shown = denoise.upscaler.output
        }
        // The in-between frame: from the previous denoised frame (the other half of the upscaler's ping-pong) to this
        // one, with this frame's depth and motion (they point back to the previous denoised frame).
        var betweenShown: (any MTLTexture)?
        if failure == nil, let denoise, let interpolator {
            let u = denoise.upscaler, g = denoise.gbuffer, cam = camera.camera
            let reset = !denoiseHistoryValid || !interpolationHistoryValid
            let inputs = InterpolationInputs(color: u.output, previousColor: reset ? u.output : u.previousOutput,
                                             alpha: interpolator.withAlpha ? u.alpha : nil,
                                             previousAlpha: interpolator.withAlpha
                                                 ? (reset ? u.alpha : u.previousAlpha) : nil,
                                             depth: g.depth, motion: g.motion)
            let frame = InterpolationFrame(jitter: SIMD2(frameData.jitterAndSize.x, frameData.jitterAndSize.y),
                                           jitterSign: Self.denoiseJitterSign, worldToView: cam.viewMatrix,
                                           viewToClip: cam.projectionMatrix(aspect: aspect), near: cam.near,
                                           far: cam.far, fieldOfView: cam.fieldOfView, aspect: aspect,
                                           deltaTime: Float(displayInterval * 2), resetHistory: reset)
            do {
                if try interpolator.encode(inputs, frame: frame, fence: denoiseFence, into: commandBuffer) {
                    betweenShown = interpolator.output
                }
            } catch { failure = error }
        }
        if failure == nil, let sample, let accumulation {
            if let accumulateEncoder = commandBuffer.makeRenderCommandEncoder(descriptor: accumulation.passes[sample & 1]) {
                do {
                    try scene.encodeAccumulate(sample: accumulation.sampleImage,
                                               previous: accumulation.previous(before: sample), frame: address,
                                               width: t.width, height: t.height, into: accumulateEncoder)
                } catch { failure = error }
                accumulateEncoder.endEncoding()
            } else {
                failure = Render3DError.resource("render encoder")
            }
            let hold = min(held == nil ? Self.rasterSamples : Self.denoisedHoldSamples, accumulationTarget)
            if sample + 1 >= hold { shown = accumulation.latest(after: sample) }
        }
        // Post effects on what the tone-map passes read: the frame (its depth: the G-buffer's, or the last scene
        // pass's) and the in-between frame (the newer frame's depth).
        if failure == nil, let post {
            let depth = denoise?.gbuffer.depth ?? t.hdr.depthResolve
            let pf = PostFrame.make(camera: camera.camera, aspect: aspect, settings: settings.post)
            let fence = denoise != nil ? denoiseFence : nil
            do {
                if let b = betweenShown {
                    betweenShown = try post.encode(hdr: b, depth: depth, settings: settings.post, frame: pf, output: 1,
                                                   slot: slot, fence: fence, into: commandBuffer)
                }
                shown = try post.encode(hdr: shown, depth: depth, settings: settings.post, frame: pf, output: 0,
                                        slot: slot, fence: fence, into: commandBuffer)
            } catch { failure = error }
        }
        // Tone-map passes: the in-between frame (when there is one) and the frame itself.
        func tonemap(_ hdr: any MTLTexture, into target: any MTLTexture) {
            guard failure == nil else { return }
            t.finalPass.colorAttachments[0]!.texture = target
            guard let toneEncoder = commandBuffer.makeRenderCommandEncoder(descriptor: t.finalPass) else {
                failure = Render3DError.resource("render encoder")
                return
            }
            if denoise != nil { toneEncoder.waitForFence(denoiseFence, beforeEncoderStages: .fragment) }
            do {
                try scene.encodeTonemap(hdr: hdr, frame: address, finalFormat: Self.colorFormat,
                                        width: t.width, height: t.height, into: toneEncoder)
            } catch { failure = error }
            toneEncoder.endEncoding()
        }
        if let betweenShown, let interpolatedTexture { tonemap(betweenShown, into: interpolatedTexture) }
        tonemap(shown, into: finalTexture)
        if let timestamps { commandBuffer.writeTimestamp(counterHeap: timestamps, index: slot * 2 + 1) }
        commandBuffer.endCommandBuffer()
        if let failure {
            // Nothing was committed, so give the frame number back and keep the event sequence unbroken.
            frameCount -= 1
            throw failure
        }

        // Metal 4 presentation: the queue waits for the drawables before the work, the work is committed, the queue
        // signals the drawables, then they are presented: the in-between frame now, the traced one a refresh later
        // (the next tick draws nothing). An unused `between` drawable goes back to the layer unpresented.
        let shownBetween = betweenShown != nil ? between : nil
        if let shownBetween { device.queue.waitForDrawable(shownBetween) }
        if let drawable { device.queue.waitForDrawable(drawable) }
        device.queue.commit([commandBuffer])
        if let shownBetween { device.queue.signalDrawable(shownBetween) }
        if let drawable { device.queue.signalDrawable(drawable) }
        device.queue.signalEvent(event, value: n)
        measuredSlot[slot] = true
        movingSlot[slot] = denoise != nil
        var presentedLater = false
        if let shownBetween, let drawable {
            shownBetween.present()
            drawable.present(afterMinimumDuration: displayInterval)
            presentedLater = true
        } else {
            drawable?.present()
        }
        if denoise != nil { denoiseHistoryValid = true }
        if interpolator != nil { interpolationHistoryValid = true }
        lastFrameInterpolated = betweenShown != nil
        return presentedLater
    }

    // MARK: Drawable and test paths (Render3DView)

    /// Encodes `plan` into `drawable` at its size (with `between`, a second drawable for an interpolated frame);
    /// returns whether the traced frame was presented a refresh later.
    func draw(_ plan: FramePlan, into drawable: any CAMetalDrawable, between: (any CAMetalDrawable)?) throws -> Bool {
        let texture = drawable.texture
        let t = try targets(width: texture.width, height: texture.height, readback: false)
        return try encodeFrame(plan == .interpolated && between == nil ? .denoised : plan, targets: t,
                               finalTexture: texture, drawable: drawable, between: between, readback: false)
    }

    /// The drawable's size is known before a drawable is taken: makes the targets first, as the view always did.
    func prepareTargets(width: Int, height: Int) throws {
        _ = try targets(width: width, height: height, readback: false)
    }

    /// Runs the same encode path into an offscreen bgra8Unorm_srgb texture of `width`×`height`, waits, and reads it
    /// back (premultiplied, sRGB-encoded): a raster frame of the current image, outside the frame loop.
    func renderForTesting(width w: Int, height h: Int) throws -> CGImage {
        guard w > 0, h > 0 else { throw Render3DError.resource("image size \(w)x\(h)") }
        let t = try targets(width: w, height: h, readback: true)
        let texture = t.readback!
        _ = try encodeFrame(targets: t, finalTexture: texture, drawable: nil, sample: nil, denoised: false,
                            readback: true)
        try waitIdle()
        return try Self.image(of: texture, width: w, height: h)
    }

    /// Encodes and submits a raster frame into the test texture without waiting: what `Render3DView` does into a
    /// drawable (timing tests compare it with `renderFrame`).
    func encodeForTesting(width w: Int, height h: Int) throws {
        let t = try targets(width: w, height: h, readback: true)
        _ = try encodeFrame(targets: t, finalTexture: t.readback!, drawable: nil, sample: nil, denoised: false,
                            readback: true)
    }

    /// One frame of the frame loop into the test texture (waits, and returns what was drawn): the same plan,
    /// accumulation counting and callbacks as a host's frame.
    func stepForTesting(width w: Int, height h: Int) throws -> FramePlan {
        guard w > 0, h > 0 else { throw Render3DError.resource("image size \(w)x\(h)") }
        let plan = framePlan(now: clock())
        needsFrame = false
        guard plan != .none else { return .none }
        let t = try targets(width: w, height: h, readback: true)
        try encodeFrame(plan, targets: t, finalTexture: t.readback!, drawable: nil, readback: true)
        try waitIdle()
        collectFrameTime(slot: Int(frameCount % UInt64(Self.framesInFlight)))
        return plan
    }

    /// The last in-between frame of the test texture as an image (premultiplied, sRGB-encoded).
    func testInterpolatedImage(width w: Int, height h: Int) throws -> CGImage {
        let t = try targets(width: w, height: h, readback: true)
        return try Self.image(of: t.interpolatedReadback!, width: w, height: h)
    }

    /// The last frame of the test texture as an image (premultiplied, sRGB-encoded).
    func testImage(width w: Int, height h: Int) throws -> CGImage {
        let t = try targets(width: w, height: h, readback: true)
        return try Self.image(of: t.readback!, width: w, height: h)
    }

    /// A shared BGRA texture (or a view of one) as an image (premultiplied, sRGB-encoded).
    static func image(of texture: any MTLTexture, width w: Int, height h: Int) throws -> CGImage {
        let bytesPerRow = w * 4
        var pixels = [UInt8](repeating: 0, count: bytesPerRow * h)
        texture.getBytes(&pixels, bytesPerRow: bytesPerRow, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        // The texture is BGRA; CGImage wants this byte order via the bitmap info.
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue
                                | CGBitmapInfo.byteOrder32Little.rawValue)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let provider = CGDataProvider(data: Data(pixels) as CFData),
              let image = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: bytesPerRow, space: space, bitmapInfo: info, provider: provider,
                                  decode: nil, shouldInterpolate: false, intent: .defaultIntent) else {
            throw Render3DError.resource("output image")
        }
        return image
    }
}

/// An environment bake's result, left by the bake's thread for the driver's.
private final class BakeMailbox: @unchecked Sendable {
    private let lock = NSLock()
    private var result: (BundledEnvironment, EnvironmentMap?)?

    func put(_ environment: BundledEnvironment, _ map: EnvironmentMap?) {
        lock.lock()
        result = (environment, map)
        lock.unlock()
    }

    func take() -> (BundledEnvironment, EnvironmentMap?)? {
        lock.lock()
        defer { lock.unlock() }
        let r = result
        result = nil
        return r
    }
}
