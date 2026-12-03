import AppKit
import CoreGraphics
import Foundation
import Metal
import QuartzCore
import simd

/// The live 3D view: draws on demand into a CAMetalLayer (bgra8Unorm_srgb), up to 3 frames in flight. Each frame is
/// the HDR scene pass (4× MSAA rgba16Float, depth32Float, resolved) and the tone-map pass into the drawable. Draws
/// only when something changed: a display link runs while the camera animates or a gesture is under way, then stops.
public final class Render3DView: NSView {
    // MARK: Public state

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

    public var settings = RenderSettings() { didSet { setNeedsRender() } }

    /// Lights the model instead of the bundled environment named by `settings.environment` (tests, custom maps).
    public var environmentOverride: EnvironmentMap? { didSet { setNeedsRender() } }

    public var camera: OrbitCamera {
        didSet {
            lastCameraChange = clock()
            invalidate(keepDenoiserHistory: true)
        }
    }

    /// Called after a gesture or animation changes the camera (so a document can remember it).
    public var onCameraChange: ((OrbitCamera) -> Void)?
    /// Ray-traced accumulation progress: samples done so far and the target (`settings.rayTracing.samples`); called
    /// on the main thread after each accumulated frame and with (0, target) when accumulation restarts.
    public var onAccumulation: ((_ done: Int, _ target: Int) -> Void)?

    // MARK: Frame loop state

    /// What a tick of the frame loop draws: nothing, a raster frame, a denoised ray-traced frame (one sample at the
    /// reduced size, MetalFX-denoised and upscaled: while moving with `rayTracing.whileMoving`), the same plus the
    /// MetalFX in-between frame shown a refresh before it (`rayTracing.frameInterpolation`), or one more accumulated
    /// full-size sample (while still).
    enum FramePlan { case none, raster, denoised, interpolated, sample }
    /// Ray-traced samples accumulated for the current image (reset to 0 by anything that changes it).
    private(set) var accumulatedSamples = 0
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
    /// Whether the last frame drawn came with an in-between frame (tests).
    private(set) var lastFrameInterpolated = false
    /// The display's refresh interval, from the display link (tests set it).
    var displayInterval: CFTimeInterval = 1.0 / 60
    /// The tick after an interpolated frame draws nothing: its traced frame is presented then.
    private var holdTick = false
    /// GPU start and end timestamps per frame slot, and whether a slot's frame is one auto mode measures.
    private let timestamps: (any MTL4CounterHeap)?
    private let timestampFrequency: Double
    private var measuredSlot = [Bool](repeating: false, count: 3)
    /// Whether a slot's frame was a moving (denoised) one, the frames auto mode decides from.
    private var movingSlot = [Bool](repeating: false, count: 3)
    /// The GPU time of the last finished frame, milliseconds (tests and timing).
    private(set) var lastFrameMilliseconds: Double?

    private let device: RenderDevice
    /// The layer's drawables' residency set, added to the device's queue while the view lives.
    nonisolated(unsafe) private var layerResidency: (any MTLResidencySet)!
    private let scene: SceneEncoder
    private var displayLink: CADisplayLink?
    private var needsFrame = true
    private var gestureActive = false
    /// Where the current press began (view coordinates), to tell a click from a drag.
    private var pressPoint: CGPoint?
    private static let clickSlop: CGFloat = 4
    private struct Animation { var from: OrbitCamera, to: OrbitCamera, start: CFTimeInterval }
    private var animation: Animation?
    private static let animationDuration: CFTimeInterval = 0.25

    // MARK: GPU state

    private static let framesInFlight = 3
    private static let colorFormat = MTLPixelFormat.bgra8Unorm_srgb
    /// One slot of FrameUniforms, 256-byte aligned; one slot per frame in flight, in one buffer made once.
    private static let uniformSlot = SceneEncoder.uniformSlot

    private let allocators: [any MTL4CommandAllocator]
    private let commandBuffers: [any MTL4CommandBuffer]
    private let event: any MTLSharedEvent
    /// Frames submitted so far; frame N signals `event` with N when done.
    private var frameCount: UInt64 = 0
    private let uniforms: any MTLBuffer
    private let sampleCount: Int
    private let markerInstances: MarkerInstances
    private var markersDirty = false
    private let lineInstances: LineInstances
    private var linesDirty = false
    /// An edit gesture is under way (`onEditPress` took the press): drags go to `onEditDrag`, not the camera.
    private var editing = false

    /// The HDR targets for one size, the final pass over the drawable (its texture is set per frame), the residency
    /// set that holds them and the uniforms. `readback` is only made for `renderForTesting`.
    private struct Targets {
        var width: Int, height: Int
        var hdr: HDRTargets
        var finalPass: MTL4RenderPassDescriptor
        var readback: (any MTLTexture)?
        var residency: any MTLResidencySet
        /// Made the first time the view traces rays at this size.
        var accumulation: AccumulationTargets?
        /// Made the first time the view draws a denoised frame at this size (and remade when `movingScale` changes).
        var denoise: DenoiseTargets?
        /// The in-between frame's test texture (made with `readback`).
        var interpolatedReadback: (any MTLTexture)?
        /// Depth of field, bloom and vignette at this size, made the first time a frame uses one.
        var post: PostProcessor?
    }
    /// The reduced-size G-buffer of denoised frames, the MetalFX stage that upscales it to the view's size, and the
    /// frame interpolator (made the first time a frame is interpolated, remade when the background's transparency
    /// changes).
    private struct DenoiseTargets {
        var gbuffer: GBufferTargets
        var upscaler: DenoisedUpscaler
        var interpolator: FrameInterpolator?
    }
    private var targets: Targets?
    private var testTargets: Targets?

    // MARK: Environment state

    /// The environment drawn with: the last baked one, or a flat grey until the first is ready.
    private var environment: EnvironmentMap
    /// Which bundled environment `environment` is (nil while it is the placeholder).
    private var loadedEnvironment: BundledEnvironment?
    /// The bundled environment being baked off the main thread, if any.
    private var bakingEnvironment: BundledEnvironment?

    private var metalLayer: CAMetalLayer { layer as! CAMetalLayer }

    // MARK: Init

    public init(device: RenderDevice) {
        self.device = device
        // The same failures OffscreenRenderer reports, but a view cannot throw from a convenience init: a view that
        // cannot draw is a programmer error on a Metal 4 device, so fail loudly.
        do {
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
        } catch {
            fatalError("Render3DView could not set up its GPU resources: \(error.localizedDescription)")
        }
        sampleCount = device.device.supportsTextureSampleCount(4) ? 4 : 1
        do {
            environment = try EnvironmentMap.uniform(SIMD3(0.5, 0.5, 0.5), device: device)
        } catch {
            fatalError("Render3DView could not make its placeholder environment: \(error.localizedDescription)")
        }
        camera = .framing(Bounds3D(min: SIMD3(repeating: -1), max: SIMD3(repeating: 1)))
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        let layer = metalLayer
        layer.device = device.device
        layer.pixelFormat = Self.colorFormat
        layer.framebufferOnly = true
        layer.isOpaque = false
        layer.maximumDrawableCount = Self.framesInFlight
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
        invalidate(keepDenoiserHistory: false)
    }

    /// The image changed: restart accumulation and draw again. Only a camera move keeps the denoiser's history (its
    /// motion vectors account for it); anything else would smear the old image into the new one.
    private func invalidate(keepDenoiserHistory: Bool) {
        if !keepDenoiserHistory { denoiseHistoryValid = false }
        rasterFrameCurrent = false
        if accumulatedSamples != 0 {
            accumulatedSamples = 0
            onAccumulation?(0, max(settings.rayTracing.samples, 1))
        }
        wake()
    }

    /// Runs the display link without changing the image.
    private func wake() {
        needsFrame = true
        displayLink?.isPaused = false
    }

    /// F: animates (0.25 s, ease-out) to `camera.framed(model.bounds)`.
    public func frameModel(animated: Bool = true) {
        guard let model else { return }
        move(to: camera.framed(model.bounds), animated: animated)
    }

    /// Where the camera is heading: the end of a running animation, else the camera itself (an agent's still taken
    /// right after it moved the camera uses this).
    public var cameraGoal: OrbitCamera { animation?.to ?? camera }

    /// Moves the camera to `goal`: animated (0.25 s, ease-out) when the view is on screen, else at once.
    public func move(to goal: OrbitCamera, animated: Bool = true) {
        if animated, window != nil {
            animation = Animation(from: camera, to: goal, start: CACurrentMediaTime())
            setNeedsRender()
        } else {
            animation = nil
            camera = goal
            onCameraChange?(camera)
        }
    }

    @objc private func tick(_ link: CADisplayLink) {
        let interval = link.targetTimestamp - link.timestamp
        if interval > 0 { displayInterval = interval }
        if holdTick {
            // The traced frame of the last interpolated tick is presented on this refresh.
            holdTick = false
            return
        }
        if let a = animation {
            let t = Float(min((CACurrentMediaTime() - a.start) / Self.animationDuration, 1))
            let eased = 1 - (1 - t) * (1 - t) * (1 - t)
            camera = a.from.interpolated(to: a.to, eased)   // didSet marks a frame
            onCameraChange?(camera)
            if t >= 1 { animation = nil }
        }
        let plan = framePlan(now: clock())
        needsFrame = false
        if plan != .none {
            do { try drawFrame(plan) } catch { NSLog("Render3DView: \(error.localizedDescription)") }
        }
        // The link keeps running while ray-traced samples are still to come (it also times the 150 ms stillness).
        if !needsFrame && animation == nil && !gestureActive && !(tracing && accumulationPending) {
            link.isPaused = true
        }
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

    /// What the next tick draws. Without ray tracing: a frame when one was asked for. With it: a frame of the changed
    /// image first (denoised ray tracing when `whileMoving` and MetalFX allow, else raster); then, once the camera has
    /// been still for `stillDelay`, one ray-traced sample per tick until `rayTracing.samples` are in; then nothing.
    func framePlan(now: CFTimeInterval) -> FramePlan {
        guard tracing else { return needsFrame ? .raster : .none }
        if !rasterFrameCurrent { return denoising ? (interpolating ? .interpolated : .denoised) : .raster }
        if now - lastCameraChange < Self.stillDelay { return .none }
        return accumulatedSamples < accumulationTarget ? .sample : .none
    }

    // MARK: Input

    public override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        pressPoint = convert(event.locationInWindow, from: nil)
        gestureActive = true
        animation = nil
        editing = onEditPress?(pressPoint!, event.modifierFlags) ?? false
        wake()
    }

    public override func mouseDragged(with event: NSEvent) {
        if editing {
            onEditDrag?(convert(event.locationInWindow, from: nil))
            return
        }
        changeCamera(camera.orbited(by: SIMD2(Float(event.deltaX), Float(event.deltaY))))
    }

    public override func mouseUp(with event: NSEvent) {
        gestureActive = false
        wake()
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
        let aspect = max(viewSize.x, 1) / max(viewSize.y, 1)
        return camera.projectionMatrix(aspect: aspect) * camera.viewMatrix
    }

    /// The world-space ray through `point` (the view's own coordinates, AppKit y up) for the current camera and the
    /// view's aspect ratio: the field of view spans the narrower side, as in `Camera3D.projectionMatrix`.
    public func ray(through point: CGPoint) -> (origin: SIMD3<Float>, direction: SIMD3<Float>) {
        let cam = camera.camera
        let w = max(Float(bounds.width), 1), h = max(Float(bounds.height), 1)
        let ndc = SIMD2(Float(point.x) / w * 2 - 1, Float(point.y) / h * 2 - 1)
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

    public override func scrollWheel(with event: NSEvent) {
        animation = nil
        let precise = event.hasPreciseScrollingDeltas
        if precise && !event.modifierFlags.contains(.command) {
            let size = SIMD2(Float(bounds.width), Float(bounds.height))
            changeCamera(camera.panned(by: SIMD2(Float(event.scrollingDeltaX), Float(event.scrollingDeltaY)),
                                       viewSize: size))
        } else {
            changeCamera(camera.zoomed(by: exp(Float(event.scrollingDeltaY) * (precise ? 0.01 : 0.1))))
        }
    }

    public override func magnify(with event: NSEvent) {
        animation = nil
        changeCamera(camera.zoomed(by: 1 + Float(event.magnification)))
    }

    private func changeCamera(_ new: OrbitCamera) {
        guard new != camera else { return }
        camera = new
        onCameraChange?(new)
    }

    // MARK: Drawing

    private func drawFrame(_ plan: FramePlan) throws {
        let size = metalLayer.drawableSize
        let w = Int(size.width), h = Int(size.height)
        guard w > 0, h > 0 else { return }
        let t = try targets(width: w, height: h, readback: false)
        guard let drawable = metalLayer.nextDrawable() else { return }
        // An interpolated frame needs a second drawable for the in-between frame; without one it is a denoised frame.
        let between = plan == .interpolated ? metalLayer.nextDrawable() : nil
        try encodeFrame(plan == .interpolated && between == nil ? .denoised : plan, targets: t,
                        finalTexture: drawable.texture, drawable: drawable, between: between, readback: false)
    }

    /// Encodes the frame `plan` says and does the ray-tracing bookkeeping after it was submitted.
    private func encodeFrame(_ plan: FramePlan, targets t: Targets, finalTexture: any MTLTexture,
                             drawable: (any CAMetalDrawable)?, between: (any CAMetalDrawable)? = nil,
                             readback: Bool) throws {
        lastFrameInterpolated = false
        switch plan {
        case .sample:
            let n = accumulatedSamples
            try encodeFrame(targets: t, finalTexture: finalTexture, drawable: drawable, sample: n, denoised: false,
                            readback: readback)
            accumulatedSamples = n + 1
            onAccumulation?(accumulatedSamples, accumulationTarget)
        case .denoised, .interpolated:
            let target = plan == .interpolated ? (between?.texture ?? t.interpolatedReadback) : nil
            try encodeFrame(targets: t, finalTexture: finalTexture, drawable: drawable, sample: nil, denoised: true,
                            interpolatedTexture: target, between: between, readback: readback)
            rasterFrameCurrent = true
            showingDenoised = true
        case .raster, .none:
            try encodeFrame(targets: t, finalTexture: finalTexture, drawable: drawable, sample: nil, denoised: false,
                            readback: readback)
            if tracing { rasterFrameCurrent = true }
            showingDenoised = false
        }
        if plan != .interpolated { interpolationHistoryValid = false }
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
    private func collectFrameTime(slot: Int) {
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

    /// The environment to light with. A bundled one that is not ready yet bakes off the main thread: the previous
    /// environment (or the grey placeholder) keeps drawing, and a frame is requested when the new one arrives.
    private func currentEnvironment() -> EnvironmentMap {
        if let environmentOverride { return environmentOverride }
        let wanted = settings.environment
        if loadedEnvironment != wanted && bakingEnvironment != wanted {
            bakingEnvironment = wanted
            let device = device
            Task.detached(priority: .userInitiated) { [weak self] in
                let map = try? EnvironmentMap.bundled(wanted, device: device)
                await self?.finishBaking(wanted, map)
            }
        }
        return environment
    }

    /// Back on the main thread: the bake of `wanted` finished (`map` is nil when it failed).
    private func finishBaking(_ wanted: BundledEnvironment, _ map: EnvironmentMap?) {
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

    private func waitIdle() throws {
        guard frameCount > 0 else { return }
        guard event.wait(untilSignaledValue: frameCount, timeoutMS: 10_000) else { throw Render3DError.timeout }
    }

    /// Encodes and submits one frame into `finalTexture` (a drawable's texture, or the test texture): the scene pass
    /// (a raster frame, an accumulated sample, or with `denoised` the reduced G-buffer plus MetalFX and the alpha
    /// composite), then the tone-map pass. With `interpolatedTexture` (a denoised frame only) MetalFX also makes the
    /// frame halfway from the previous denoised one, tone-mapped into that texture; with `between` (its drawable) it
    /// is presented at once and the traced frame a display refresh later.
    private func encodeFrame(targets t: Targets, finalTexture: any MTLTexture,
                             drawable: (any CAMetalDrawable)?, sample: Int?, denoised: Bool,
                             interpolatedTexture: (any MTLTexture)? = nil, between: (any CAMetalDrawable)? = nil,
                             readback: Bool) throws {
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
                                  lineViewHeight: Float(max(bounds.height, 1)), frame: address,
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
        if let shownBetween, let drawable {
            shownBetween.present()
            drawable.present(afterMinimumDuration: displayInterval)
            holdTick = true
        } else {
            drawable?.present()
        }
        if denoise != nil { denoiseHistoryValid = true }
        if interpolator != nil { interpolationHistoryValid = true }
        lastFrameInterpolated = betweenShown != nil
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
        let w = Int(size.width), h = Int(size.height)
        guard w > 0, h > 0 else { throw Render3DError.resource("image size \(w)x\(h)") }
        let t = try targets(width: w, height: h, readback: true)
        let texture = t.readback!
        try encodeFrame(targets: t, finalTexture: texture, drawable: nil, sample: nil, denoised: false, readback: true)
        try waitIdle()
        return try image(of: texture, width: w, height: h)
    }

    /// One tick of the frame loop into the test texture instead of a drawable (waits, and returns what was drawn):
    /// the same plan, accumulation counting and callbacks as the display link's tick.
    @discardableResult
    func stepForTesting(size: CGSize) throws -> FramePlan {
        let w = Int(size.width), h = Int(size.height)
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
    func testInterpolatedImage(size: CGSize) throws -> CGImage {
        let w = Int(size.width), h = Int(size.height)
        let t = try targets(width: w, height: h, readback: true)
        return try image(of: t.interpolatedReadback!, width: w, height: h)
    }

    /// The last frame of the test texture as an image (premultiplied, sRGB-encoded).
    func testImage(size: CGSize) throws -> CGImage {
        let w = Int(size.width), h = Int(size.height)
        let t = try targets(width: w, height: h, readback: true)
        return try image(of: t.readback!, width: w, height: h)
    }

    private func image(of texture: any MTLTexture, width w: Int, height h: Int) throws -> CGImage {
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
