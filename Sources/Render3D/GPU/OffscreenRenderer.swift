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
    /// The line instance table and what it holds.
    private let lineInstances: LineInstances
    private var uploadedLines = Lines3D()
    private let event: any MTLSharedEvent
    private var eventValue: UInt64 = 0

    /// The HDR targets, the final sRGB image (readback), and the final pass over it, for one size.
    private struct Targets {
        var hdr: HDRTargets
        var final: any MTLTexture
        var finalPass: MTL4RenderPassDescriptor
        var lastUsed: UInt64
        /// The ray-traced accumulation targets, made the first time this size renders with ray tracing.
        var accumulation: AccumulationTargets?
        /// Depth of field, bloom and vignette, made the first time this size renders with one.
        var post: PostProcessor?
        var allocations: [any MTLAllocation] {
            hdr.allocations + [final] + (accumulation?.allocations ?? []) + (post?.allocations ?? [])
        }
    }
    private struct TargetKey: Hashable { var width: Int, height: Int, samples: Int, slot: Int }

    private var targets: [TargetKey: Targets] = [:]
    private var tick: UInt64 = 0
    private static let maxCachedTargets = 8

    private static let uniformSlot = SceneEncoder.uniformSlot
    private var uniforms: any MTLBuffer
    private var uniformCapacity = 4
    /// The linear readback buffer (grow-only), allocated on the first `renderLinear`.
    private var readback: (any MTLBuffer)?
    private var readbackCapacity = 0
    /// The cached targets and the uniform buffer, committed only when it changes.
    private let residency: any MTLResidencySet

    private static let finalFormat = MTLPixelFormat.rgba8Unorm_srgb

    /// Marker draw calls and instances drawn so far (for tests: 1000 markers are one draw call).
    var markerStats: (drawCalls: Int, instances: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (scene.markerDrawCalls, scene.markerInstancesDrawn)
    }

    /// Line draw calls and segments drawn so far (for tests: 10 000 lines are one draw call, two with x-ray).
    var lineStats: (drawCalls: Int, segments: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (scene.lineDrawCalls, scene.lineSegmentsDrawn)
    }

    /// Mesh draws encoded so far (for tests: the opaque draws of a scene pass are at most two).
    var meshletDrawCalls: Int {
        lock.lock()
        defer { lock.unlock() }
        return scene.meshletDrawCalls
    }

    /// Lighting rebuilds (shadow maps, contact shadow, table) since creation, and the last one's CPU encode time in
    /// milliseconds (for tests and timing).
    var lightingStats: (rebuilds: Int, lastBuildMilliseconds: Double) {
        lock.lock()
        defer { lock.unlock() }
        return (scene.lighting.rebuilds, scene.lighting.lastBuildMilliseconds)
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
        lineInstances = LineInstances(device: device)

        guard let u = device.device.makeBuffer(length: Self.uniformSlot * uniformCapacity,
                                               options: .storageModeShared) else {
            throw Render3DError.resource("frame buffer")
        }
        uniforms = u
        residency = try device.device.makeResidencySet(descriptor: MTLResidencySetDescriptor())
        residency.addAllocation(u)
        residency.commit()
    }

    /// How many views of `width`×`height` one render call should take so the targets it caches stay within
    /// `budget` bytes: 1…8. Per pixel: the multisampled rgba16Float colour and depth32Float (12 B per sample),
    /// the single-sample resolve (8 B, when multisampled) and the rgba8 final image (4 B); with `accumulates`
    /// (ray tracing) the two rgba32Float accumulation images too (32 B).
    public static func batchSize(width: Int, height: Int, sampleCount: Int = 4, budget: Int = 512 << 20,
                                 accumulates: Bool = false) -> Int {
        let s = max(1, sampleCount)
        let perView = max(1, width * height * (s * 12 + (s > 1 ? 8 : 0) + 4 + (accumulates ? 32 : 0)))
        return max(1, min(maxCachedTargets, budget / perView))
    }

    /// Frees every cached render target (after a turntable or a big still, so they don't stay resident).
    public func purgeTargets() {
        lock.lock()
        defer { lock.unlock() }
        guard !targets.isEmpty else { return }
        var removed = [any MTLAllocation]()
        for t in targets.values { removed += t.allocations }
        targets.removeAll()
        residency.removeAllocations(removed)
        residency.commit()
    }

    /// Like `render(_:views:…)` but returns the linear HDR scene colour of each view (the resolved rgba16Float
    /// image: before exposure and tone mapping, premultiplied alpha) for stills saved as EXR. Markers aren't drawn.
    public func renderLinear(_ model: GPUModel, views: [OffscreenView], settings: RenderSettings = .init(),
                             environment: EnvironmentMap? = nil, sampleCount: Int = 4) throws -> [LinearImage] {
        guard !views.isEmpty else { return [] }
        for v in views where v.width <= 0 || v.height <= 0 {
            throw Render3DError.resource("image size \(v.width)x\(v.height)")
        }
        let env = try environment ?? EnvironmentMap.bundled(settings.environment, device: device)
        lock.lock()
        defer { lock.unlock() }

        let samples = device.device.supportsTextureSampleCount(sampleCount) ? sampleCount : 1
        let traced = SceneEncoder.usesRayTracing(settings, device: device)
        let posts = PostProcessor.applies(settings)
        let keys = try prepareTargets(views, samples: samples, accumulates: traced, post: posts)
        if !traced { writeUniforms(views, settings: settings, environment: env) }

        // One readback buffer for every view (8 bytes per pixel, rows tightly packed; 16 for the float32
        // accumulation images of ray-traced renders without post effects, whose output is rgba16Float), grow-only.
        let wide = traced && !posts
        let bytesPerPixel = wide ? 16 : 8
        var offsets = [Int]()
        offsets.reserveCapacity(views.count)
        var total = 0
        for v in views {
            offsets.append(total)
            total += v.width * v.height * bytesPerPixel
        }
        if total > readbackCapacity {
            guard let b = device.device.makeBuffer(length: total, options: .storageModeShared) else {
                throw Render3DError.resource("readback buffer")
            }
            if let old = readback { residency.removeAllocation(old) }
            residency.addAllocation(b)
            residency.commit()
            readback = b
            readbackCapacity = total
        }
        guard let readback else { throw Render3DError.resource("readback buffer") }

        if traced {
            // Every view takes its samples in chunks, and its average is copied into the readback buffer.
            for (i, v) in views.enumerated() {
                let t = targets[keys[i]]!
                try accumulate(model, view: v, key: keys[i], settings: settings, environment: env, samples: samples,
                               markers: nil) { commandBuffer, accumulated, _ in
                    let image = try postEffects(t, hdr: accumulated, camera: v.camera, view: v, settings: settings,
                                                into: commandBuffer)
                    guard let copy = commandBuffer.makeComputeCommandEncoder() else {
                        throw Render3DError.resource("copy encoder")
                    }
                    copy.barrier(afterQueueStages: [.fragment, .dispatch], beforeStages: .blit,
                                 visibilityOptions: .device)
                    copy.copy(sourceTexture: image, sourceSlice: 0, sourceLevel: 0,
                              sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                              sourceSize: MTLSize(width: v.width, height: v.height, depth: 1),
                              destinationBuffer: readback, destinationOffset: offsets[i],
                              destinationBytesPerRow: v.width * bytesPerPixel,
                              destinationBytesPerImage: v.width * v.height * bytesPerPixel)
                    copy.endEncoding()
                }
            }
            var images = [LinearImage]()
            images.reserveCapacity(views.count)
            let base = readback.contents()
            for (i, v) in views.enumerated() {
                let count = v.width * v.height * 4
                let pixels = [UInt16](unsafeUninitializedCapacity: count) { buffer, initialized in
                    if wide {
                        let source = (base + offsets[i]).assumingMemoryBound(to: Float.self)
                        for k in 0..<count { buffer[k] = Float16(source[k]).bitPattern }
                    } else {
                        buffer.baseAddress!.update(from: (base + offsets[i]).assumingMemoryBound(to: UInt16.self),
                                                   count: count)
                    }
                    initialized = count
                }
                images.append(LinearImage(width: v.width, height: v.height, pixels: pixels))
            }
            evictStaleTargets()
            return images
        }

        allocator.reset()
        commandBuffer.beginCommandBuffer(allocator: allocator)
        commandBuffer.useResidencySet(residency)
        do { try scene.prepareLighting(model, settings: settings, into: commandBuffer) } catch {
            commandBuffer.endCommandBuffer()
            throw error
        }
        for (i, v) in views.enumerated() {
            let t = targets[keys[i]]!
            let address = uniforms.gpuAddress + UInt64(i * Self.uniformSlot)
            guard let sceneEncoder = commandBuffer.makeRenderCommandEncoder(descriptor: t.hdr.pass) else {
                commandBuffer.endCommandBuffer()
                throw Render3DError.resource("render encoder")
            }
            do {
                // No marker table: zero markers are drawn.
                try scene.encodeScene(model, markers: nil, frame: address,
                                      drawBackground: SceneEncoder.drawsBackground(settings),
                                      sampleCount: samples, width: v.width, height: v.height, into: sceneEncoder,
                                      meshlets: settings.meshletCulling)
            } catch {
                sceneEncoder.endEncoding()
                commandBuffer.endCommandBuffer()
                throw error
            }
            sceneEncoder.endEncoding()
        }
        // Post effects per view, then copy the images into the buffer after all fragment and compute work.
        var linear = [any MTLTexture]()
        linear.reserveCapacity(views.count)
        do {
            for (i, v) in views.enumerated() {
                let t = targets[keys[i]]!
                linear.append(try postEffects(t, hdr: t.hdr.resolve, camera: v.camera, view: v, settings: settings,
                                              into: commandBuffer))
            }
        } catch {
            commandBuffer.endCommandBuffer()
            throw error
        }
        guard let copy = commandBuffer.makeComputeCommandEncoder() else {
            commandBuffer.endCommandBuffer()
            throw Render3DError.resource("copy encoder")
        }
        copy.barrier(afterQueueStages: [.fragment, .dispatch], beforeStages: .blit, visibilityOptions: .device)
        for (i, v) in views.enumerated() {
            copy.copy(sourceTexture: linear[i], sourceSlice: 0, sourceLevel: 0,
                      sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                      sourceSize: MTLSize(width: v.width, height: v.height, depth: 1),
                      destinationBuffer: readback, destinationOffset: offsets[i],
                      destinationBytesPerRow: v.width * 8, destinationBytesPerImage: v.width * v.height * 8)
        }
        copy.endEncoding()
        commandBuffer.endCommandBuffer()

        eventValue += 1
        device.queue.commit([commandBuffer])
        device.queue.signalEvent(event, value: eventValue)
        guard event.wait(untilSignaledValue: eventValue, timeoutMS: 10_000) else { throw Render3DError.timeout }

        var images = [LinearImage]()
        images.reserveCapacity(views.count)
        let base = readback.contents()
        for (i, v) in views.enumerated() {
            let count = v.width * v.height * 4
            let pixels = [UInt16](unsafeUninitializedCapacity: count) { buffer, initialized in
                buffer.baseAddress!.update(from: (base + offsets[i]).assumingMemoryBound(to: UInt16.self), count: count)
                initialized = count
            }
            images.append(LinearImage(width: v.width, height: v.height, pixels: pixels))
        }
        evictStaleTargets()
        return images
    }

    /// Rewrites the line table when `lines` differ from what it holds. The previous render has finished (they block),
    /// so the table can be rewritten in place. Call with `lock` held.
    private func uploadLines(_ lines: Lines3D) throws {
        guard lines != uploadedLines else { return }
        try lineInstances.update(lines)
        uploadedLines = lines
    }

    /// One view (a wrapper over the array form). `environment` nil bakes (or reuses) `EnvironmentMap.bundled(settings.environment)`.
    public func render(_ model: GPUModel, camera: Camera3D, width: Int, height: Int,
                       settings: RenderSettings = .init(), environment: EnvironmentMap? = nil,
                       sampleCount: Int = 4, markers: [Marker3D] = [], markerRadius: Float? = nil,
                       lines: Lines3D = Lines3D()) throws -> CGImage {
        let views = [OffscreenView(camera: camera, width: width, height: height)]
        return try render(model, views: views, settings: settings, environment: environment,
                          sampleCount: sampleCount, markers: markers, markerRadius: markerRadius, lines: lines)[0]
    }

    /// Renders every view in one command buffer (two passes each) and returns the images in order (sRGB-encoded
    /// bytes, premultiplied alpha). Blocks until the GPU finishes (timeout 10 s → Render3DError.timeout).
    /// `markers` are drawn in every view as one instanced draw each, `markerRadius` replacing the default size
    /// (the model's bounds radius × 0.018). `lines` are drawn over the model in every view (one instanced draw each,
    /// two with x-ray); their width is in pixels here.
    public func render(_ model: GPUModel, views: [OffscreenView], settings: RenderSettings = .init(),
                       environment: EnvironmentMap? = nil, sampleCount: Int = 4, markers: [Marker3D] = [],
                       markerRadius: Float? = nil, lines: Lines3D = Lines3D()) throws -> [CGImage] {
        guard !views.isEmpty else { return [] }
        for v in views where v.width <= 0 || v.height <= 0 {
            throw Render3DError.resource("image size \(v.width)x\(v.height)")
        }
        let env = try environment ?? EnvironmentMap.bundled(settings.environment, device: device)
        lock.lock()
        defer { lock.unlock() }

        let samples = device.device.supportsTextureSampleCount(sampleCount) ? sampleCount : 1
        let traced = SceneEncoder.usesRayTracing(settings, device: device)
        let keys = try prepareTargets(views, samples: samples, accumulates: traced,
                                      post: PostProcessor.applies(settings))

        // Markers: the previous render has finished (it blocks), so the table can be rewritten in place.
        let radius = markerRadius ?? Marker3D.defaultRadius(boundsRadius: model.bounds.radius)
        if markers != uploadedMarkers || radius != uploadedMarkerRadius {
            try markerInstances.update(markers, radius: radius)
            uploadedMarkers = markers
            uploadedMarkerRadius = radius
        }
        try uploadLines(lines)

        if traced {
            // Every view takes its samples (chunks of a few per command buffer), then the tone map reads the average.
            for (i, v) in views.enumerated() {
                let t = targets[keys[i]]!
                try accumulate(model, view: v, key: keys[i], settings: settings, environment: env, samples: samples,
                               markers: markerInstances, lines: lineInstances) { commandBuffer, accumulated, frame in
                    let image = try postEffects(t, hdr: accumulated, camera: v.camera, view: v, settings: settings,
                                                into: commandBuffer)
                    guard let toneEncoder = commandBuffer.makeRenderCommandEncoder(descriptor: t.finalPass) else {
                        throw Render3DError.resource("render encoder")
                    }
                    do {
                        try scene.encodeTonemap(hdr: image, frame: frame, finalFormat: Self.finalFormat,
                                                width: v.width, height: v.height, into: toneEncoder)
                    } catch {
                        toneEncoder.endEncoding()
                        throw error
                    }
                    toneEncoder.endEncoding()
                }
            }
            let images = try readImages(views, keys: keys)
            evictStaleTargets()
            return images
        }

        writeUniforms(views, settings: settings, environment: env)

        allocator.reset()
        commandBuffer.beginCommandBuffer(allocator: allocator)
        commandBuffer.useResidencySet(residency)
        do { try scene.prepareLighting(model, settings: settings, into: commandBuffer) } catch {
            commandBuffer.endCommandBuffer()
            throw error
        }
        for (i, v) in views.enumerated() {
            let t = targets[keys[i]]!
            let address = uniforms.gpuAddress + UInt64(i * Self.uniformSlot)
            guard let sceneEncoder = commandBuffer.makeRenderCommandEncoder(descriptor: t.hdr.pass) else {
                commandBuffer.endCommandBuffer()
                throw Render3DError.resource("render encoder")
            }
            do {
                try scene.encodeScene(model, markers: markerInstances, lines: lineInstances, frame: address,
                                      drawBackground: SceneEncoder.drawsBackground(settings),
                                      sampleCount: samples, width: v.width, height: v.height, into: sceneEncoder,
                                      meshlets: settings.meshletCulling)
            } catch {
                sceneEncoder.endEncoding()
                commandBuffer.endCommandBuffer()
                throw error
            }
            sceneEncoder.endEncoding()
            let image: any MTLTexture
            do {
                image = try postEffects(t, hdr: t.hdr.resolve, camera: v.camera, view: v, settings: settings,
                                        into: commandBuffer)
            } catch {
                commandBuffer.endCommandBuffer()
                throw error
            }
            guard let toneEncoder = commandBuffer.makeRenderCommandEncoder(descriptor: t.finalPass) else {
                commandBuffer.endCommandBuffer()
                throw Render3DError.resource("render encoder")
            }
            do {
                try scene.encodeTonemap(hdr: image, frame: address, finalFormat: Self.finalFormat,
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

        let images = try readImages(views, keys: keys)
        evictStaleTargets()
        return images
    }

    /// Reads each view's final image back (sRGB-encoded bytes, premultiplied alpha). Call with `lock` held, after the
    /// GPU finished.
    private func readImages(_ views: [OffscreenView], keys: [TargetKey]) throws -> [CGImage] {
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
        return images
    }

    /// Renders `rayTracing.samples` samples of one view into its accumulation target, `samplesPerCommandBuffer` per
    /// command buffer (each committed and waited on, so no wait nears the timeout). A sample is the scene pass (sample
    /// 0 unjittered, the rest with a sub-pixel offset) and the accumulation pass. `finish` encodes what reads the
    /// average, into the last command buffer: it gets the buffer, the accumulation texture and the GPU address of the
    /// last sample's FrameUniforms. Call with `lock` held.
    private func accumulate(_ model: GPUModel, view v: OffscreenView, key: TargetKey, settings: RenderSettings,
                            environment: EnvironmentMap, samples: Int, markers: MarkerInstances?,
                            lines: LineInstances? = nil,
                            finish: (any MTL4CommandBuffer, any MTLTexture, MTLGPUAddress) throws -> Void) throws {
        let t = targets[key]!
        guard let accumulation = t.accumulation else { throw Render3DError.resource("accumulation targets") }
        let total = max(settings.rayTracing.samples, 1)
        let aspect = Float(v.width) / Float(v.height)
        let base = uniforms.contents()
        var done = 0
        while done < total {
            let chunk = min(SceneEncoder.samplesPerCommandBuffer, total - done)
            allocator.reset()
            commandBuffer.beginCommandBuffer(allocator: allocator)
            commandBuffer.useResidencySet(residency)
            do {
                try scene.prepareLighting(model, settings: settings, rayTracing: true, into: commandBuffer)
                for j in 0..<chunk {
                    let n = done + j
                    base.advanced(by: j * Self.uniformSlot).storeBytes(
                        of: scene.frameUniforms(camera: v.camera, aspect: aspect, settings: settings,
                                                environment: environment, sample: n,
                                                size: (v.width, v.height)),
                        as: FrameUniforms.self)
                    let address = uniforms.gpuAddress + UInt64(j * Self.uniformSlot)
                    guard let sceneEncoder = commandBuffer.makeRenderCommandEncoder(descriptor: accumulation.scenePass)
                    else { throw Render3DError.resource("render encoder") }
                    do {
                        try scene.encodeScene(model, markers: markers, lines: lines, frame: address,
                                              drawBackground: SceneEncoder.drawsBackground(settings),
                                              sampleCount: samples, width: v.width, height: v.height,
                                              into: sceneEncoder, meshlets: settings.meshletCulling)
                    } catch {
                        sceneEncoder.endEncoding()
                        throw error
                    }
                    sceneEncoder.endEncoding()
                    guard let accumulateEncoder = commandBuffer.makeRenderCommandEncoder(
                        descriptor: accumulation.passes[n & 1]) else {
                        throw Render3DError.resource("render encoder")
                    }
                    do {
                        try scene.encodeAccumulate(sample: accumulation.sampleImage,
                                                   previous: accumulation.previous(before: n), frame: address,
                                                   width: v.width, height: v.height, into: accumulateEncoder)
                    } catch {
                        accumulateEncoder.endEncoding()
                        throw error
                    }
                    accumulateEncoder.endEncoding()
                }
                if done + chunk == total {
                    try finish(commandBuffer, accumulation.latest(after: total - 1),
                               uniforms.gpuAddress + UInt64((chunk - 1) * Self.uniformSlot))
                }
            } catch {
                commandBuffer.endCommandBuffer()
                throw error
            }
            commandBuffer.endCommandBuffer()
            eventValue += 1
            device.queue.commit([commandBuffer])
            device.queue.signalEvent(event, value: eventValue)
            guard event.wait(untilSignaledValue: eventValue, timeoutMS: 10_000) else { throw Render3DError.timeout }
            done += chunk
        }
    }

    /// One G-buffer pass of `model`, read back as Float arrays. For tests.
    struct GBufferReadback {
        var width: Int, height: Int
        var color, diffuseAlbedo, specularAlbedo, normal, roughness, motion, depth: [Float]
    }

    /// One G-buffer pass of `model` (ray traced when settings ask and the device can) and its seven images read back as
    /// Float arrays (row-major, top row first, `components` floats per pixel: colour, albedos and normal 4, roughness
    /// and depth 1, motion 2). `previous` is the camera of the previous frame (nil: no motion). For tests; the targets
    /// are made per call. `markers` are drawn like in `render`.
    func renderGBufferForTesting(_ model: GPUModel, camera: Camera3D, previous: Camera3D?, settings: RenderSettings,
                                 width: Int, height: Int, sample: Int = 1, markers: [Marker3D] = [],
                                 lines: Lines3D = Lines3D()) throws
        -> GBufferReadback {
        guard width > 0, height > 0 else { throw Render3DError.resource("image size \(width)x\(height)") }
        let env = try EnvironmentMap.bundled(settings.environment, device: device)
        lock.lock()
        defer { lock.unlock() }

        let g = try SceneEncoder.makeGBufferTargets(device: device, width: width, height: height, usage: [])
        // Per image: bytes per pixel and the offset in one shared readback buffer (256-byte aligned).
        let textures: [any MTLTexture] = [g.color, g.diffuseAlbedo, g.specularAlbedo, g.normal, g.roughness, g.motion,
                                          g.depth]
        let bytesPerPixel = [8, 4, 4, 8, 2, 4, 4]
        var offsets = [Int]()
        var total = 0
        for b in bytesPerPixel {
            offsets.append(total)
            total += (width * height * b + 255) & ~255
        }
        guard let buffer = device.device.makeBuffer(length: total, options: .storageModeShared) else {
            throw Render3DError.resource("readback buffer")
        }
        let temporary = g.allocations + [buffer]
        residency.addAllocations(temporary)
        residency.commit()
        defer {
            residency.removeAllocations(temporary)
            residency.commit()
        }

        let radius = Marker3D.defaultRadius(boundsRadius: model.bounds.radius)
        if markers != uploadedMarkers || radius != uploadedMarkerRadius {
            try markerInstances.update(markers, radius: radius)
            uploadedMarkers = markers
            uploadedMarkerRadius = radius
        }
        try uploadLines(lines)
        let aspect = Float(width) / Float(height)
        let previousViewProjection = previous.map { $0.projectionMatrix(aspect: aspect) * $0.viewMatrix }
        uniforms.contents().storeBytes(
            of: scene.frameUniforms(camera: camera, aspect: aspect, settings: settings, environment: env,
                                    sample: sample, size: (width, height),
                                    previousViewProjection: previousViewProjection),
            as: FrameUniforms.self)

        allocator.reset()
        commandBuffer.beginCommandBuffer(allocator: allocator)
        commandBuffer.useResidencySet(residency)
        do {
            try scene.prepareLighting(model, settings: settings, rayTracing: true, into: commandBuffer)
            guard let sceneEncoder = commandBuffer.makeRenderCommandEncoder(descriptor: g.pass) else {
                throw Render3DError.resource("render encoder")
            }
            do {
                try scene.encodeScene(model, markers: markerInstances, lines: lineInstances, frame: uniforms.gpuAddress,
                                      drawBackground: SceneEncoder.drawsBackground(settings), sampleCount: 1,
                                      width: width, height: height, into: sceneEncoder, gbuffer: true,
                                      meshlets: settings.meshletCulling)
            } catch {
                sceneEncoder.endEncoding()
                throw error
            }
            sceneEncoder.endEncoding()
            guard let copy = commandBuffer.makeComputeCommandEncoder() else {
                throw Render3DError.resource("copy encoder")
            }
            copy.barrier(afterQueueStages: .fragment, beforeStages: .blit, visibilityOptions: .device)
            for (i, t) in textures.enumerated() {
                copy.copy(sourceTexture: t, sourceSlice: 0, sourceLevel: 0,
                          sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                          sourceSize: MTLSize(width: width, height: height, depth: 1),
                          destinationBuffer: buffer, destinationOffset: offsets[i],
                          destinationBytesPerRow: width * bytesPerPixel[i],
                          destinationBytesPerImage: width * height * bytesPerPixel[i],
                          options: i == 6 ? .depthFromDepthStencil : [])
            }
            copy.endEncoding()
        } catch {
            commandBuffer.endCommandBuffer()
            throw error
        }
        commandBuffer.endCommandBuffer()
        eventValue += 1
        device.queue.commit([commandBuffer])
        device.queue.signalEvent(event, value: eventValue)
        guard event.wait(untilSignaledValue: eventValue, timeoutMS: 10_000) else { throw Render3DError.timeout }

        let base = buffer.contents()
        let count = width * height
        func halves(_ i: Int, _ components: Int) -> [Float] {
            let p = (base + offsets[i]).assumingMemoryBound(to: UInt16.self)
            return (0..<count * components).map { Float(Float16(bitPattern: p[$0])) }
        }
        func unorm8(_ i: Int) -> [Float] {
            let p = (base + offsets[i]).assumingMemoryBound(to: UInt8.self)
            return (0..<count * 4).map { Float(p[$0]) / 255 }
        }
        let depth = (base + offsets[6]).assumingMemoryBound(to: Float.self)
        return GBufferReadback(width: width, height: height, color: halves(0, 4), diffuseAlbedo: unorm8(1),
                               specularAlbedo: unorm8(2), normal: halves(3, 4), roughness: halves(4, 1),
                               motion: halves(5, 2), depth: Array(UnsafeBufferPointer(start: depth, count: count)))
    }

    /// Grows the uniform buffer, creates the cached targets this call needs (slot = nth view of the same size) and
    /// commits the residency set if it changed. Returns one target key per view. Call with `lock` held.
    private func prepareTargets(_ views: [OffscreenView], samples: Int, accumulates: Bool = false,
                                post: Bool = false) throws
        -> [TargetKey] {
        var residencyChanged = false
        // Ray-traced samples share one chunk's worth of frame slots.
        let slots = max(views.count, accumulates ? SceneEncoder.samplesPerCommandBuffer : 0)
        if slots > uniformCapacity {
            var capacity = uniformCapacity
            while capacity < slots { capacity *= 2 }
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
            if accumulates && targets[key]!.accumulation == nil {
                let a = try SceneEncoder.makeAccumulationTargets(device: device, hdr: targets[key]!.hdr,
                                                                 separateSample: false)
                residency.addAllocations(a.allocations)
                targets[key]!.accumulation = a
                residencyChanged = true
            }
            if post && targets[key]!.post == nil {
                let p = try PostProcessor(device: device, width: v.width, height: v.height)
                residency.addAllocations(p.allocations)
                targets[key]!.post = p
                residencyChanged = true
            }
            targets[key]!.lastUsed = tick
        }
        if residencyChanged { residency.commit() }
        return keys
    }

    /// Encodes the view's post effects on `hdr` (the scene's resolve or the ray-traced average, with the last scene
    /// pass's depth) and returns the image to tone-map or read back: `hdr` itself when none applies. Views render
    /// one after another into their own targets, so the post stage's first params slot is always free.
    private func postEffects(_ t: Targets, hdr: any MTLTexture, camera: Camera3D, view v: OffscreenView,
                             settings: RenderSettings, into commandBuffer: any MTL4CommandBuffer) throws
        -> any MTLTexture {
        guard let post = t.post, PostProcessor.applies(settings) else { return hdr }
        let frame = PostFrame.make(camera: camera, aspect: Float(v.width) / Float(v.height), settings: settings.post)
        return try post.encode(hdr: hdr, depth: t.hdr.depthResolve, settings: settings.post, frame: frame, output: 0,
                               slot: 0, fence: nil, into: commandBuffer)
    }

    /// Per-view frame data into the renderer's uniform buffer. Call with `lock` held.
    private func writeUniforms(_ views: [OffscreenView], settings: RenderSettings, environment: EnvironmentMap) {
        let base = uniforms.contents()
        for (i, v) in views.enumerated() {
            let frame = scene.frameUniforms(camera: v.camera, aspect: Float(v.width) / Float(v.height),
                                            settings: settings, environment: environment)
            base.advanced(by: i * Self.uniformSlot).storeBytes(of: frame, as: FrameUniforms.self)
        }
    }

    /// Drops the least recently used targets beyond the limit (never ones used by the current call).
    private func evictStaleTargets() {
        guard targets.count > Self.maxCachedTargets else { return }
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
