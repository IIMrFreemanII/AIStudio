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

    public var settings = RenderSettings() { didSet { setNeedsRender() } }

    /// Lights the model instead of the bundled environment named by `settings.environment` (tests, custom maps).
    public var environmentOverride: EnvironmentMap? { didSet { setNeedsRender() } }

    public var camera: OrbitCamera {
        didSet {
            lastCameraChange = clock()
            setNeedsRender()
        }
    }

    /// Called after a gesture or animation changes the camera (so a document can remember it).
    public var onCameraChange: ((OrbitCamera) -> Void)?
    /// Ray-traced accumulation progress: samples done so far and the target (`settings.rayTracing.samples`); called
    /// on the main thread after each accumulated frame and with (0, target) when accumulation restarts.
    public var onAccumulation: ((_ done: Int, _ target: Int) -> Void)?

    // MARK: Frame loop state

    /// What a tick of the frame loop draws.
    enum FramePlan { case none, raster, sample }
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

    private let device: RenderDevice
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
                                                   options: .storageModeShared) else {
                throw Render3DError.resource("event or frame buffer")
            }
            self.event = event
            uniforms = u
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
        device.queue.addResidencySet(layer.residencySet)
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
        let goal = camera.framed(model.bounds)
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

    private var accumulationTarget: Int { max(settings.rayTracing.samples, 1) }
    private var accumulationPending: Bool { !rasterFrameCurrent || accumulatedSamples < accumulationTarget }

    /// What the next tick draws. Without ray tracing: a frame when one was asked for. With it: the raster frame of a
    /// changed image first; then, once the camera has been still for `stillDelay`, one ray-traced sample per tick
    /// until `rayTracing.samples` are in; then nothing (idle).
    func framePlan(now: CFTimeInterval) -> FramePlan {
        guard tracing else { return needsFrame ? .raster : .none }
        if !rasterFrameCurrent { return .raster }
        if now - lastCameraChange < Self.stillDelay { return .none }
        return accumulatedSamples < accumulationTarget ? .sample : .none
    }

    // MARK: Input

    public override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        pressPoint = convert(event.locationInWindow, from: nil)
        gestureActive = true
        animation = nil
        wake()
    }

    public override func mouseDragged(with event: NSEvent) {
        changeCamera(camera.orbited(by: SIMD2(Float(event.deltaX), Float(event.deltaY))))
    }

    public override func mouseUp(with event: NSEvent) {
        gestureActive = false
        wake()
        let point = convert(event.locationInWindow, from: nil)
        guard let start = pressPoint else { return }
        pressPoint = nil
        guard hypot(point.x - start.x, point.y - start.y) <= Self.clickSlop,
              let picking, let onPick else { return }
        // The ray goes against the mesh only: a marker under the click doesn't block it.
        let r = ray(through: point)
        if let hit = picking.intersect(origin: r.origin, direction: r.direction) { onPick(hit) }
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
        try encodeFrame(plan, targets: t, finalTexture: drawable.texture, drawable: drawable, readback: false)
    }

    /// Encodes the frame `plan` says and does the ray-tracing bookkeeping after it was submitted.
    private func encodeFrame(_ plan: FramePlan, targets t: Targets, finalTexture: any MTLTexture,
                             drawable: (any CAMetalDrawable)?, readback: Bool) throws {
        if plan == .sample {
            let n = accumulatedSamples
            try encodeFrame(targets: t, finalTexture: finalTexture, drawable: drawable, sample: n, readback: readback)
            accumulatedSamples = n + 1
            onAccumulation?(accumulatedSamples, accumulationTarget)
        } else {
            try encodeFrame(targets: t, finalTexture: finalTexture, drawable: drawable, sample: nil, readback: readback)
            if tracing { rasterFrameCurrent = true }
        }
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
        var read: (any MTLTexture)?
        if readback {
            let rd = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: Self.colorFormat, width: width,
                                                              height: height, mipmapped: false)
            rd.usage = .renderTarget
            rd.storageMode = .shared
            guard let r = device.device.makeTexture(descriptor: rd) else { throw Render3DError.resource("readback") }
            read = r
            allocations.append(r)
        }
        let residency = try device.device.makeResidencySet(descriptor: MTLResidencySetDescriptor())
        residency.addAllocations(allocations)
        residency.commit()
        return Targets(width: width, height: height, hdr: hdr, finalPass: SceneEncoder.makeFinalPass(texture: read),
                       readback: read, residency: residency)
    }

    private func waitIdle() throws {
        guard frameCount > 0 else { return }
        guard event.wait(untilSignaledValue: frameCount, timeoutMS: 10_000) else { throw Render3DError.timeout }
    }

    /// Encodes and submits one frame (scene pass, then tone-map pass) into `finalTexture` (a drawable's texture, or
    /// the test texture).
    private func encodeFrame(targets t: Targets, finalTexture: any MTLTexture,
                             drawable: (any CAMetalDrawable)?, sample: Int?, readback: Bool) throws {
        let env = currentEnvironment()
        let accumulation = try sample == nil ? nil : accumulationTargets(readback: readback)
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
        let aspect = Float(t.width) / Float(t.height)
        let address = uniforms.gpuAddress + UInt64(slot * Self.uniformSlot)
        uniforms.contents().advanced(by: slot * Self.uniformSlot).storeBytes(
            of: scene.frameUniforms(camera: camera.camera, aspect: aspect, settings: settings, environment: env,
                                    sample: sample ?? 0, size: (t.width, t.height)),
            as: FrameUniforms.self)
        t.finalPass.colorAttachments[0]!.texture = finalTexture

        let allocator = allocators[slot], commandBuffer = commandBuffers[slot]
        allocator.reset()
        commandBuffer.beginCommandBuffer(allocator: allocator)
        commandBuffer.useResidencySet(t.residency)
        do {
            try scene.prepareLighting(model, settings: settings, rayTracing: sample != nil, into: commandBuffer)
        } catch {
            commandBuffer.endCommandBuffer()
            frameCount -= 1
            throw error
        }
        guard let sceneEncoder = commandBuffer.makeRenderCommandEncoder(
            descriptor: accumulation?.scenePass ?? t.hdr.pass) else {
            commandBuffer.endCommandBuffer()
            throw Render3DError.resource("render encoder")
        }
        var failure: Error?
        do {
            try scene.encodeScene(model, markers: markerInstances, frame: address, drawBackground: SceneEncoder.drawsBackground(settings),
                                  sampleCount: sampleCount, width: t.width, height: t.height, into: sceneEncoder)
        } catch { failure = error }
        sceneEncoder.endEncoding()
        // A ray-traced sample is averaged into the accumulation; the screen keeps the raster frame (still in
        // `t.hdr.resolve`) until a few samples are in, so the noisy first ones never show.
        var shown = t.hdr.resolve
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
            if sample + 1 >= Self.rasterSamples { shown = accumulation.latest(after: sample) }
        }
        if failure == nil {
            if let toneEncoder = commandBuffer.makeRenderCommandEncoder(descriptor: t.finalPass) {
                do {
                    try scene.encodeTonemap(hdr: shown, frame: address, finalFormat: Self.colorFormat,
                                            width: t.width, height: t.height, into: toneEncoder)
                } catch { failure = error }
                toneEncoder.endEncoding()
            } else {
                failure = Render3DError.resource("render encoder")
            }
        }
        commandBuffer.endCommandBuffer()
        if let failure {
            // Nothing was committed, so give the frame number back and keep the event sequence unbroken.
            frameCount -= 1
            throw failure
        }

        // Metal 4 presentation: the queue waits for the drawable before the work, the work is committed, the queue
        // signals the drawable, then the drawable is presented.
        if let drawable { device.queue.waitForDrawable(drawable) }
        device.queue.commit([commandBuffer])
        if let drawable { device.queue.signalDrawable(drawable) }
        device.queue.signalEvent(event, value: n)
        drawable?.present()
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
        try encodeFrame(targets: t, finalTexture: texture, drawable: nil, sample: nil, readback: true)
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
        return plan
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
