import CoreGraphics
import Foundation
import Metal
import simd

/// One image to render: a camera and a size (the background comes from `RenderSettings.background`).
public struct OffscreenView: Sendable, Equatable {
    public var camera: Camera3D
    public var width: Int
    public var height: Int

    public init(camera: Camera3D, width: Int, height: Int) {
        self.camera = camera
        self.width = width
        self.height = height
    }
}

/// Renders a model to images without a window (agent pictures, thumbnails, tests). Safe to call from any thread;
/// renders are serialized. Render targets and the per-view uniform buffer are cached and reused between calls.
/// Each view is two passes in one command buffer: the HDR scene pass (4× MSAA rgba16Float, resolved), then the
/// tone-map pass into an rgba8Unorm_srgb image that is read back.
public final class OffscreenRenderer: @unchecked Sendable {
    private let device: RenderDevice
    private let lock = NSLock()
    private let allocator: any MTL4CommandAllocator
    private let commandBuffer: any MTL4CommandBuffer
    private let scene: SceneEncoder
    /// The marker instance table (grow-only) and what it currently holds, so unchanged markers aren't re-uploaded.
    private let markerInstances: MarkerInstances
    private var uploadedMarkers: [Marker3D] = []
    private var uploadedMarkerRadius: Float = 0
    private let event: any MTLSharedEvent
    private var eventValue: UInt64 = 0

    /// The HDR targets, the final sRGB image (readback), and the final pass over it, for one size.
    private struct Targets {
        var hdr: HDRTargets
        var final: any MTLTexture
        var finalPass: MTL4RenderPassDescriptor
        var lastUsed: UInt64
        var allocations: [any MTLAllocation] { hdr.allocations + [final] }
    }
    private struct TargetKey: Hashable { var width: Int, height: Int, samples: Int, slot: Int }

    private var targets: [TargetKey: Targets] = [:]
    private var tick: UInt64 = 0
    private static let maxCachedTargets = 8

    private static let uniformSlot = SceneEncoder.uniformSlot
    private var uniforms: any MTLBuffer
    private var uniformCapacity = 4
    /// The cached targets and the uniform buffer, committed only when it changes.
    private let residency: any MTLResidencySet

    private static let finalFormat = MTLPixelFormat.rgba8Unorm_srgb

    /// Marker draw calls and instances drawn so far (for tests: 1000 markers are one draw call).
    var markerStats: (drawCalls: Int, instances: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (scene.markerDrawCalls, scene.markerInstancesDrawn)
    }

    /// How many render-target sets are cached (for tests).
    var cachedTargetCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return targets.count
    }

    public init(device: RenderDevice) throws {
        self.device = device
        guard let allocator = device.device.makeCommandAllocator(),
              let commandBuffer = device.device.makeCommandBuffer(),
              let event = device.device.makeSharedEvent() else {
            throw Render3DError.resource("command allocator, buffer or event")
        }
        self.allocator = allocator
        self.commandBuffer = commandBuffer
        self.event = event

        scene = try SceneEncoder(device: device)
        markerInstances = MarkerInstances(device: device)

        guard let u = device.device.makeBuffer(length: Self.uniformSlot * uniformCapacity,
                                               options: .storageModeShared) else {
            throw Render3DError.resource("frame buffer")
        }
        uniforms = u
        residency = try device.device.makeResidencySet(descriptor: MTLResidencySetDescriptor())
        residency.addAllocation(u)
        residency.commit()
    }

    /// One view (a wrapper over the array form). `environment` nil bakes (or reuses) `EnvironmentMap.bundled(settings.environment)`.
    public func render(_ model: GPUModel, camera: Camera3D, width: Int, height: Int,
                       settings: RenderSettings = .init(), environment: EnvironmentMap? = nil,
                       sampleCount: Int = 4, markers: [Marker3D] = [], markerRadius: Float? = nil) throws -> CGImage {
        let views = [OffscreenView(camera: camera, width: width, height: height)]
        return try render(model, views: views, settings: settings, environment: environment,
                          sampleCount: sampleCount, markers: markers, markerRadius: markerRadius)[0]
    }

    /// Renders every view in one command buffer (two passes each) and returns the images in order (sRGB-encoded
    /// bytes, premultiplied alpha). Blocks until the GPU finishes (timeout 10 s → Render3DError.timeout).
    /// `markers` are drawn in every view as one instanced draw each, `markerRadius` replacing the default size
    /// (the model's bounds radius × 0.018).
    public func render(_ model: GPUModel, views: [OffscreenView], settings: RenderSettings = .init(),
                       environment: EnvironmentMap? = nil, sampleCount: Int = 4, markers: [Marker3D] = [],
                       markerRadius: Float? = nil) throws -> [CGImage] {
        guard !views.isEmpty else { return [] }
        for v in views where v.width <= 0 || v.height <= 0 {
            throw Render3DError.resource("image size \(v.width)x\(v.height)")
        }
        let env = try environment ?? EnvironmentMap.bundled(settings.environment, device: device)
        lock.lock()
        defer { lock.unlock() }

        let samples = device.device.supportsTextureSampleCount(sampleCount) ? sampleCount : 1

        // Cached targets and uniform slots.
        var residencyChanged = false
        if views.count > uniformCapacity {
            var capacity = uniformCapacity
            while capacity < views.count { capacity *= 2 }
            guard let u = device.device.makeBuffer(length: Self.uniformSlot * capacity,
                                                   options: .storageModeShared) else {
                throw Render3DError.resource("frame buffer")
            }
            residency.removeAllocation(uniforms)
            residency.addAllocation(u)
            uniforms = u
            uniformCapacity = capacity
            residencyChanged = true
        }
        tick += 1
        var keys = [TargetKey]()
        keys.reserveCapacity(views.count)
        for (i, v) in views.enumerated() {
            var slot = 0
            for j in 0..<i where views[j].width == v.width && views[j].height == v.height { slot += 1 }
            let key = TargetKey(width: v.width, height: v.height, samples: samples, slot: slot)
            keys.append(key)
            if targets[key] == nil {
                let t = try makeTargets(key)
                residency.addAllocations(t.allocations)
                targets[key] = t
                residencyChanged = true
            }
            targets[key]!.lastUsed = tick
        }
        if residencyChanged { residency.commit() }

        // Markers: the previous render has finished (it blocks), so the table can be rewritten in place.
        let radius = markerRadius ?? Marker3D.defaultRadius(boundsRadius: model.bounds.radius)
        if markers != uploadedMarkers || radius != uploadedMarkerRadius {
            try markerInstances.update(markers, radius: radius)
            uploadedMarkers = markers
            uploadedMarkerRadius = radius
        }

        // Per-view frame data into the renderer's buffer.
        let base = uniforms.contents()
        for (i, v) in views.enumerated() {
            let frame = scene.frameUniforms(camera: v.camera, aspect: Float(v.width) / Float(v.height),
                                            settings: settings, environment: env)
            base.advanced(by: i * Self.uniformSlot).storeBytes(of: frame, as: FrameUniforms.self)
        }

        allocator.reset()
        commandBuffer.beginCommandBuffer(allocator: allocator)
        commandBuffer.useResidencySet(residency)
        for (i, v) in views.enumerated() {
            let t = targets[keys[i]]!
            let address = uniforms.gpuAddress + UInt64(i * Self.uniformSlot)
            guard let sceneEncoder = commandBuffer.makeRenderCommandEncoder(descriptor: t.hdr.pass) else {
                commandBuffer.endCommandBuffer()
                throw Render3DError.resource("render encoder")
            }
            do {
                try scene.encodeScene(model, markers: markerInstances, frame: address,
                                      drawBackground: SceneEncoder.drawsBackground(settings),
                                      sampleCount: samples, width: v.width, height: v.height, into: sceneEncoder)
            } catch {
                sceneEncoder.endEncoding()
                commandBuffer.endCommandBuffer()
                throw error
            }
            sceneEncoder.endEncoding()
            guard let toneEncoder = commandBuffer.makeRenderCommandEncoder(descriptor: t.finalPass) else {
                commandBuffer.endCommandBuffer()
                throw Render3DError.resource("render encoder")
            }
            do {
                try scene.encodeTonemap(hdr: t.hdr.resolve, frame: address, finalFormat: Self.finalFormat,
                                        width: v.width, height: v.height, into: toneEncoder)
            } catch {
                toneEncoder.endEncoding()
                commandBuffer.endCommandBuffer()
                throw error
            }
            toneEncoder.endEncoding()
        }
        commandBuffer.endCommandBuffer()

        eventValue += 1
        device.queue.commit([commandBuffer])
        device.queue.signalEvent(event, value: eventValue)
        guard event.wait(untilSignaledValue: eventValue, timeoutMS: 10_000) else { throw Render3DError.timeout }

        // Read each final image back (sRGB-encoded bytes, premultiplied alpha).
        var images = [CGImage]()
        images.reserveCapacity(views.count)
        let space = CGColorSpace(name: CGColorSpace.sRGB)
        for (i, v) in views.enumerated() {
            let bytesPerRow = v.width * 4
            var pixels = [UInt8](repeating: 0, count: bytesPerRow * v.height)
            targets[keys[i]]!.final.getBytes(&pixels, bytesPerRow: bytesPerRow,
                                             from: MTLRegionMake2D(0, 0, v.width, v.height), mipmapLevel: 0)
            guard let space, let provider = CGDataProvider(data: Data(pixels) as CFData),
                  let image = CGImage(width: v.width, height: v.height, bitsPerComponent: 8, bitsPerPixel: 32,
                                      bytesPerRow: bytesPerRow, space: space,
                                      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                      provider: provider, decode: nil, shouldInterpolate: false,
                                      intent: .defaultIntent) else {
                throw Render3DError.resource("output image")
            }
            images.append(image)
        }

        // Drop the least recently used targets beyond the limit (never ones used by this call).
        if targets.count > Self.maxCachedTargets {
            let stale = targets.filter { $0.value.lastUsed < tick }.sorted { $0.value.lastUsed < $1.value.lastUsed }
            var excess = targets.count - Self.maxCachedTargets
            var removed = [any MTLAllocation]()
            for (key, t) in stale where excess > 0 {
                removed += t.allocations
                targets[key] = nil
                excess -= 1
            }
            if !removed.isEmpty {
                residency.removeAllocations(removed)
                residency.commit()
            }
        }
        return images
    }

    private func makeTargets(_ key: TargetKey) throws -> Targets {
        let hdr = try SceneEncoder.makeHDRTargets(device: device, width: key.width, height: key.height,
                                                  samples: key.samples)
        let finalDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: Self.finalFormat, width: key.width,
                                                                 height: key.height, mipmapped: false)
        finalDesc.usage = .renderTarget
        finalDesc.storageMode = .shared
        guard let final = device.device.makeTexture(descriptor: finalDesc) else {
            throw Render3DError.resource("render targets")
        }
        return Targets(hdr: hdr, final: final, finalPass: SceneEncoder.makeFinalPass(texture: final), lastUsed: tick)
    }
}
