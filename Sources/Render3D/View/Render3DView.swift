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
            setNeedsRender()
        }
    }

    public var settings = RenderSettings() { didSet { setNeedsRender() } }

    /// Lights the model instead of the bundled environment named by `settings.environment` (tests, custom maps).
    public var environmentOverride: EnvironmentMap? { didSet { setNeedsRender() } }

    public var camera: OrbitCamera { didSet { setNeedsRender() } }

    /// Called after a gesture or animation changes the camera (so a document can remember it).
    public var onCameraChange: ((OrbitCamera) -> Void)?

    // MARK: Frame loop state

    private let device: RenderDevice
    private let scene: SceneEncoder
    private var displayLink: CADisplayLink?
    private var needsFrame = true
    private var gestureActive = false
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

    /// The HDR targets for one size, the final pass over the drawable (its texture is set per frame), the residency
    /// set that holds them and the uniforms. `readback` is only made for `renderForTesting`.
    private struct Targets {
        var width: Int, height: Int
        var hdr: HDRTargets
        var finalPass: MTL4RenderPassDescriptor
        var readback: (any MTLTexture)?
        var residency: any MTLResidencySet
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
    public func setNeedsRender() {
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
        if needsFrame {
            needsFrame = false
            do { try drawFrame() } catch { NSLog("Render3DView: \(error.localizedDescription)") }
        }
        if !needsFrame && animation == nil && !gestureActive { link.isPaused = true }
    }

    // MARK: Input

    public override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        gestureActive = true
        animation = nil
        setNeedsRender()
    }

    public override func mouseDragged(with event: NSEvent) {
        changeCamera(camera.orbited(by: SIMD2(Float(event.deltaX), Float(event.deltaY))))
    }

    public override func mouseUp(with event: NSEvent) {
        gestureActive = false
        setNeedsRender()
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

    private func drawFrame() throws {
        let size = metalLayer.drawableSize
        let w = Int(size.width), h = Int(size.height)
        guard w > 0, h > 0 else { return }
        let t = try targets(width: w, height: h, readback: false)
        guard let drawable = metalLayer.nextDrawable() else { return }
        try encodeFrame(targets: t, finalTexture: drawable.texture, drawable: drawable)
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
                             drawable: (any CAMetalDrawable)?) throws {
        let env = currentEnvironment()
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
            of: scene.frameUniforms(camera: camera.camera, aspect: aspect, settings: settings, environment: env),
            as: FrameUniforms.self)
        t.finalPass.colorAttachments[0]!.texture = finalTexture

        let allocator = allocators[slot], commandBuffer = commandBuffers[slot]
        allocator.reset()
        commandBuffer.beginCommandBuffer(allocator: allocator)
        commandBuffer.useResidencySet(t.residency)
        guard let sceneEncoder = commandBuffer.makeRenderCommandEncoder(descriptor: t.hdr.pass) else {
            commandBuffer.endCommandBuffer()
            throw Render3DError.resource("render encoder")
        }
        var failure: Error?
        do {
            try scene.encodeScene(model, frame: address, drawBackground: SceneEncoder.drawsBackground(settings),
                                  sampleCount: sampleCount, width: t.width, height: t.height, into: sceneEncoder)
        } catch { failure = error }
        sceneEncoder.endEncoding()
        if failure == nil {
            if let toneEncoder = commandBuffer.makeRenderCommandEncoder(descriptor: t.finalPass) {
                do {
                    try scene.encodeTonemap(hdr: t.hdr.resolve, frame: address, finalFormat: Self.colorFormat,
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

    // MARK: Testing

    /// Runs the same encode path into an offscreen bgra8Unorm_srgb texture of `size` instead of a drawable, waits,
    /// and reads it back (premultiplied, sRGB-encoded).
    func renderForTesting(size: CGSize) throws -> CGImage {
        let w = Int(size.width), h = Int(size.height)
        guard w > 0, h > 0 else { throw Render3DError.resource("image size \(w)x\(h)") }
        let t = try targets(width: w, height: h, readback: true)
        let texture = t.readback!
        try encodeFrame(targets: t, finalTexture: texture, drawable: nil)
        try waitIdle()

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
