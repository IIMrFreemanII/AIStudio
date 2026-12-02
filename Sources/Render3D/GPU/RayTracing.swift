import Foundation
import Metal
import simd

// Ray-traced shadows, ambient occlusion and reflections, traced inline from the PBR and ground fragment shaders
// against one acceleration structure per model, plus the progressive accumulation targets.

/// The ray-tracing part of the lighting table, 48 bytes, written right after the `LightingGPU` row of the same table
/// slot (offset 352; the slots are 512 bytes apart), so the 3-slot rotation covers it. Mirrors `RayTracingGPU` in
/// Shaders/PBR.metal. Offsets: acceleration structure 0, indices 8, flags 16, AO distance 20, reflection roughness 24,
/// ray epsilon 28, contact distance 32, padding 36.
struct RayTracingGPU {
    /// The model's `primitive_acceleration_structure` (zero when this frame doesn't trace).
    var accelerationStructure = MTLResourceID()
    /// The index stream's GPU address: a hit finds its triangle's three vertex indices here.
    var indicesAddress: UInt64 = 0
    /// Bit 0 shadows, 1 ambient occlusion, 2 reflections (all 0 for a raster frame).
    var flags: UInt32 = 0
    /// `aoRadius` × the bounds radius.
    var aoDistance: Float = 0
    var reflectionMaxRoughness: Float = 0
    /// How far a ray's origin is lifted off the surface (a thousandth of the bounds radius).
    var rayEpsilon: Float = 0
    /// Unused since the ground went back to the contact map in ray-traced frames (kept for the layout).
    var contactDistance: Float = 0
    var pad0: UInt32 = 0
    var pad1: UInt32 = 0
    var pad2: UInt32 = 0

    static let shadowsBit: UInt32 = 1 << 0
    static let ambientOcclusionBit: UInt32 = 1 << 1
    static let reflectionsBit: UInt32 = 1 << 2

    /// The flag bits `settings` ask for.
    static func flags(_ settings: RayTracing) -> UInt32 {
        (settings.shadows ? shadowsBit : 0) | (settings.ambientOcclusion ? ambientOcclusionBit : 0)
            | (settings.reflections ? reflectionsBit : 0)
    }

    init() {}

    init(model: GPUModel, accelerationStructure: any MTLAccelerationStructure, settings: RayTracing) {
        let r = max(model.bounds.radius, 1e-4)
        self.accelerationStructure = accelerationStructure.gpuResourceID
        indicesAddress = model.indices.gpuAddress
        flags = Self.flags(settings)
        aoDistance = max(settings.aoRadius, 0) * r
        reflectionMaxRoughness = settings.reflectionMaxRoughness
        rayEpsilon = 1e-3 * r
        contactDistance = LightingResources.contactHeight * r
    }
}

/// What the ray-tracing row of a built table depends on (a raster frame is `.off`).
struct RayTracingKey: Equatable {
    var model: UInt64
    var flags: UInt32
    var aoRadius: Float
    var reflectionMaxRoughness: Float

    static let off = RayTracingKey(model: 0, flags: 0, aoRadius: 0, reflectionMaxRoughness: 0)
}

/// The accumulation targets of one view size: two rgba32Float images (ping-pong: a sample reads the previous average
/// from one and writes the new one into the other, so no pass reads and writes the same texture), the passes that
/// write them, and the pass the ray-traced scene samples render with.
struct AccumulationTargets {
    var textures: [any MTLTexture]
    var passes: [MTL4RenderPassDescriptor]
    /// The HDR scene pass for ray-traced samples and the image it resolves into: the same as the scene targets' own
    /// pass and resolve, or (the live view, which keeps its raster frame in the scene targets) a separate pair.
    var scenePass: MTL4RenderPassDescriptor
    var sampleImage: any MTLTexture
    var extraAllocations: [any MTLAllocation]

    var allocations: [any MTLAllocation] { textures + extraAllocations }

    /// The texture holding the average after sample `n` (0-based).
    func latest(after n: Int) -> any MTLTexture { textures[n & 1] }
    func previous(before n: Int) -> any MTLTexture { textures[(n + 1) & 1] }
}

extension SceneEncoder {
    static let accumulationFormat = MTLPixelFormat.rgba32Float
    /// Offscreen ray-traced renders split their samples into command buffers of at most this many.
    static let samplesPerCommandBuffer = 8

    /// Whether a frame of `settings` is ray traced on `device`: enabled, supported, a lit view mode and at least one
    /// kind selected.
    static func usesRayTracing(_ settings: RenderSettings, device: RenderDevice) -> Bool {
        guard settings.rayTracing.enabled, device.supportsRayTracing else { return false }
        switch settings.viewMode {
        case .lit, .clay, .wireframe: return RayTracingGPU.flags(settings.rayTracing) != 0
        default: return false
        }
    }

    /// The accumulation targets for `hdr`'s size. `separateSample`: render samples into their own image and pass
    /// instead of `hdr`'s.
    static func makeAccumulationTargets(device: RenderDevice, hdr: HDRTargets, separateSample: Bool) throws
        -> AccumulationTargets {
        let width = hdr.resolve.width, height = hdr.resolve.height
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: accumulationFormat, width: width,
                                                         height: height, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = .private
        guard let a = device.device.makeTexture(descriptor: d), let b = device.device.makeTexture(descriptor: d) else {
            throw Render3DError.resource("accumulation targets")
        }
        var passes = [MTL4RenderPassDescriptor]()
        for t in [a, b] {
            let p = MTL4RenderPassDescriptor()
            let c = p.colorAttachments[0]!
            c.texture = t
            c.loadAction = .dontCare   // the full-screen triangle writes every pixel
            c.storeAction = .store
            passes.append(p)
        }
        var scenePass = hdr.pass
        var image = hdr.resolve
        var extra = [any MTLAllocation]()
        if separateSample {
            let rd = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: hdrFormat, width: width, height: height,
                                                              mipmapped: false)
            rd.usage = [.renderTarget, .shaderRead]
            rd.storageMode = .private
            guard let resolve = device.device.makeTexture(descriptor: rd) else {
                throw Render3DError.resource("accumulation targets")
            }
            let multisampled = hdr.color !== hdr.resolve
            let p = MTL4RenderPassDescriptor()
            let c0 = p.colorAttachments[0]!
            c0.texture = multisampled ? hdr.color : resolve
            c0.loadAction = .clear
            c0.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
            if multisampled {
                c0.resolveTexture = resolve
                c0.storeAction = .multisampleResolve
            } else {
                c0.storeAction = .store
            }
            // The samples' depth also lands in `hdr.depthResolve` (the post effects read the last pass's depth).
            configureDepth(p.depthAttachment!, depth: hdr.depth, resolve: hdr.depthResolve)
            scenePass = p
            image = resolve
            extra = [resolve]
        }
        return AccumulationTargets(textures: [a, b], passes: passes, scenePass: scenePass, sampleImage: image,
                                   extraAllocations: extra)
    }

    /// Halton(2, 3) sub-pixel offset of sample `n` in pixels, within ±0.5 (sample 0 is the pixel centre).
    static func jitter(sample n: Int) -> SIMD2<Float> {
        guard n >= 1 else { return .zero }
        func halton(_ index: Int, _ base: Int) -> Float {
            var f: Float = 1, r: Float = 0
            var i = index
            while i > 0 {
                f /= Float(base)
                r += f * Float(i % base)
                i /= base
            }
            return r
        }
        return SIMD2(halton(n, 2) - 0.5, halton(n, 3) - 0.5)
    }
}

extension GPUModel {
    /// The model's acceleration structure: built on the first call (blocking until the GPU is done) and reused after.
    /// One triangle geometry per draw-list entry in draw-list order, so a hit's `geometry_id` is the draw's row in the
    /// draws table. Vertices are the positions stream (indices are absolute: no vertex offset), indices are each
    /// draw's range of the index stream.
    ///
    /// Every geometry is opaque, so mask and blend materials occlude fully: a deliberate simplification (like the
    /// shadow maps, no per-pixel alpha in the rays).
    func ensureAccelerationStructure() throws -> any MTLAccelerationStructure {
        accelerationLock.lock()
        defer { accelerationLock.unlock() }
        if let accelerationStructure { return accelerationStructure }
        guard drawList.count > 0 else { throw Render3DError.resource("acceleration structure of an empty model") }
        let start = DispatchTime.now().uptimeNanoseconds

        let list = drawList
        var geometries = [MTL4AccelerationStructureGeometryDescriptor]()
        geometries.reserveCapacity(list.count)
        let positionRange = MTL4BufferRange(bufferAddress: positions.gpuAddress, length: UInt64(positions.length))
        for d in 0..<list.count {
            let first = Int(list.firstIndex[d]), count = Int(list.indexCount[d])
            let g = MTL4AccelerationStructureTriangleGeometryDescriptor()
            g.vertexBuffer = positionRange
            g.vertexFormat = .float3
            g.vertexStride = MemoryLayout<Float3>.stride
            g.indexBuffer = MTL4BufferRange(bufferAddress: indices.gpuAddress + UInt64(first * 4),
                                            length: UInt64(count * 4))
            g.indexType = .uint32
            g.triangleCount = count / 3
            g.opaque = true
            geometries.append(g)
        }
        let descriptor = MTL4PrimitiveAccelerationStructureDescriptor()
        descriptor.geometryDescriptors = geometries

        let sizes = device.device.accelerationStructureSizes(descriptor: descriptor)
        guard let accel = device.device.makeAccelerationStructure(size: sizes.accelerationStructureSize),
              let scratch = device.device.makeBuffer(length: max(sizes.buildScratchBufferSize, 16),
                                                     options: .storageModePrivate),
              let allocator = device.device.makeCommandAllocator(),
              let commandBuffer = device.device.makeCommandBuffer(),
              let event = device.device.makeSharedEvent() else {
            throw Render3DError.resource("acceleration structure")
        }
        let residency = try device.device.makeResidencySet(descriptor: MTLResidencySetDescriptor())
        residency.addAllocations([accel, scratch])
        residency.commit()
        commandBuffer.beginCommandBuffer(allocator: allocator)
        commandBuffer.useResidencySet(residency)
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else {
            commandBuffer.endCommandBuffer()
            throw Render3DError.resource("acceleration structure encoder")
        }
        encoder.build(destinationAccelerationStructure: accel, descriptor: descriptor,
                                           scratchBuffer: MTL4BufferRange(bufferAddress: scratch.gpuAddress,
                                                                          length: UInt64(scratch.length)))
        encoder.endEncoding()
        commandBuffer.endCommandBuffer()
        device.queue.commit([commandBuffer])
        device.queue.signalEvent(event, value: 1)
        guard event.wait(untilSignaledValue: 1, timeoutMS: 60_000) else { throw Render3DError.timeout }

        device.makeResident([accel])
        accelerationStructure = accel
        lastBuildMilliseconds = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
        return accel
    }
}
