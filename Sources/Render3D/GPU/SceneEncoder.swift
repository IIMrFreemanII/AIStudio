import Foundation
import Metal
import simd

/// The render targets of one view size: the HDR scene pass (rgba16Float colour, 4× MSAA when supported, and depth32Float),
/// the single-sample HDR image it resolves into, and the pass descriptor over them (built once per size, not per
/// frame). With one sample the colour target is the resolve texture itself.
struct HDRTargets {
    var color: any MTLTexture
    var depth: any MTLTexture
    var resolve: any MTLTexture
    var pass: MTL4RenderPassDescriptor
    var allocations: [any MTLAllocation] {
        color === resolve ? [depth, resolve] : [color, depth, resolve]
    }
}

/// Owns both passes of a frame and everything they share: the pipelines (cached per device by format, samples and
/// blending), the argument table, the depth states and the per-view uniforms.
///
/// 1. The HDR scene pass (`encodeScene`): the background as a full-screen triangle, then the opaque and mask draws,
///    then the blend draws, all in linear rgba16Float, resolved into a single-sample image.
/// 2. The tone-map pass (`encodeTonemap`): a full-screen triangle reads that image and writes the final sRGB target.
///
/// The encoder never creates passes, targets or command buffers beyond the helpers that make descriptors and
/// targets: its owners (OffscreenRenderer, Render3DView) cache those by size and begin the encoders.
///
/// Not thread-safe: one owner at a time (OffscreenRenderer holds its lock, Render3DView is main-thread).
final class SceneEncoder {
    static let hdrFormat = MTLPixelFormat.rgba16Float
    static let depthFormat = MTLPixelFormat.depth32Float
    /// One slot of FrameUniforms, rounded up so each slot's address is 256-byte aligned.
    static let uniformSlot = (MemoryLayout<FrameUniforms>.stride + 255) & ~255

    private let device: RenderDevice
    private let resources: PBRResources
    private let brdf: BRDFTables
    /// The light rig's shadow maps, contact shadow and table (built by `prepareLighting`, bound by `encodeScene`).
    let lighting: LightingResources
    /// Bound once per pass; its buffer slots are the `ShaderSlot` indices, texture 0 the HDR image.
    private let argumentTable: any MTL4ArgumentTable
    /// Reversed Z: nearer fragments have the larger depth (`greater`).
    private let depthWrite: any MTLDepthStencilState
    private let depthReadOnly: any MTLDepthStencilState
    private let depthOff: any MTLDepthStencilState
    /// Ordinary Z for the shadow and contact passes: nearer fragments have the smaller depth (`less`).
    private let depthLess: any MTLDepthStencilState

    /// Marker draws encoded and instances drawn since creation (for tests: 1000 markers are one draw).
    private(set) var markerDrawCalls = 0
    private(set) var markerInstancesDrawn = 0

    private enum Kind: Hashable {
        case opaque, blend, background, tonemap, marker, shadow, contact, blur, ground
        /// The PBR and ground fragments specialised to trace rays (a function constant, so the raster ones carry no
        /// ray-tracing code), and the accumulation blend.
        case opaqueRT, blendRT, groundRT, accumulate
    }
    private struct PipelineKey: Hashable {
        var device: ObjectIdentifier
        var kind: Kind
        var colorFormat: MTLPixelFormat
        var sampleCount: Int
    }
    private static let pipelineLock = NSLock()
    nonisolated(unsafe) private static var pipelineCache: [PipelineKey: any MTLRenderPipelineState] = [:]

    init(device: RenderDevice) throws {
        self.device = device
        resources = try PBRResources.shared(device)
        brdf = try BRDFTables.shared(device)
        lighting = try LightingResources(device: device)
        let td = MTL4ArgumentTableDescriptor()
        td.maxBufferBindCount = ShaderSlot.count
        td.maxTextureBindCount = 2
        do { argumentTable = try device.device.makeArgumentTable(descriptor: td) } catch {
            throw Render3DError.resource("argument table: \(error.localizedDescription)")
        }
        let dd = MTLDepthStencilDescriptor()
        dd.depthCompareFunction = .greater
        dd.isDepthWriteEnabled = true
        guard let w = device.device.makeDepthStencilState(descriptor: dd) else {
            throw Render3DError.resource("depth state")
        }
        dd.isDepthWriteEnabled = false
        guard let r = device.device.makeDepthStencilState(descriptor: dd) else {
            throw Render3DError.resource("depth state")
        }
        dd.depthCompareFunction = .always
        guard let o = device.device.makeDepthStencilState(descriptor: dd) else {
            throw Render3DError.resource("depth state")
        }
        dd.depthCompareFunction = .less
        dd.isDepthWriteEnabled = true
        guard let ls = device.device.makeDepthStencilState(descriptor: dd) else {
            throw Render3DError.resource("depth state")
        }
        depthLess = ls
        depthWrite = w
        depthReadOnly = r
        depthOff = o
    }

    // MARK: Pipelines

    private func pipeline(_ kind: Kind, colorFormat: MTLPixelFormat, sampleCount: Int) throws
        -> any MTLRenderPipelineState {
        let key = PipelineKey(device: ObjectIdentifier(device), kind: kind, colorFormat: colorFormat,
                              sampleCount: sampleCount)
        Self.pipelineLock.lock()
        defer { Self.pipelineLock.unlock() }
        if let p = Self.pipelineCache[key] { return p }
        let (vertex, fragment): (String, String) = switch kind {
        case .opaque, .blend, .opaqueRT, .blendRT: ("pbrVertex", "pbrFragment")
        case .background: ("backgroundVertex", "backgroundFragment")
        case .tonemap: ("tonemapVertex", "tonemapFragment")
        case .marker: ("markerVertex", "markerFragment")
        case .shadow: ("shadowVertex", "")
        case .contact: ("contactVertex", "contactFragment")
        case .blur: ("blurVertex", "blurFragment")
        case .ground, .groundRT: ("groundVertex", "groundFragment")
        case .accumulate: ("backgroundVertex", "accumulateFragment")
        }
        // Only the PBR and ground fragments declare the ray-tracing function constant.
        let traced: Bool? = switch kind {
        case .opaqueRT, .blendRT, .groundRT: true
        case .opaque, .blend, .ground: false
        default: nil
        }
        let p = kind == .shadow
            ? try device.makeDepthOnlyPipeline(vertex: vertex)
            : try device.makeRenderPipeline(vertex: vertex, fragment: fragment, colorFormat: colorFormat,
                                            sampleCount: sampleCount,
                                            blending: kind == .blend || kind == .ground || kind == .blendRT
                                                || kind == .groundRT,
                                            rayTracing: traced)
        Self.pipelineCache[key] = p
        return p
    }

    // MARK: Targets and passes

    /// The HDR targets for `width`×`height` and their pass descriptor (cleared to transparent black, depth 0 for
    /// reversed Z; the multisampled colour resolves into `resolve`).
    static func makeHDRTargets(device: RenderDevice, width: Int, height: Int, samples: Int) throws -> HDRTargets {
        let resolveDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: hdrFormat, width: width,
                                                                   height: height, mipmapped: false)
        resolveDesc.usage = [.renderTarget, .shaderRead]
        resolveDesc.storageMode = .private
        let depthDesc = MTLTextureDescriptor()
        depthDesc.textureType = samples > 1 ? .type2DMultisample : .type2D
        depthDesc.pixelFormat = depthFormat
        depthDesc.width = width
        depthDesc.height = height
        depthDesc.sampleCount = samples
        depthDesc.usage = .renderTarget
        depthDesc.storageMode = .private
        guard let resolve = device.device.makeTexture(descriptor: resolveDesc),
              let depth = device.device.makeTexture(descriptor: depthDesc) else {
            throw Render3DError.resource("render targets")
        }
        var color = resolve
        if samples > 1 {
            let msaaDesc = depthDesc.copy() as! MTLTextureDescriptor
            msaaDesc.pixelFormat = hdrFormat
            guard let c = device.device.makeTexture(descriptor: msaaDesc) else {
                throw Render3DError.resource("render targets")
            }
            color = c
        }
        let pass = MTL4RenderPassDescriptor()
        let c0 = pass.colorAttachments[0]!
        c0.texture = color
        c0.loadAction = .clear
        c0.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        if samples > 1 {
            c0.resolveTexture = resolve
            c0.storeAction = .multisampleResolve
        } else {
            c0.storeAction = .store
        }
        let d0 = pass.depthAttachment!
        d0.texture = depth
        d0.loadAction = .clear
        d0.clearDepth = 0
        d0.storeAction = .dontCare
        return HDRTargets(color: color, depth: depth, resolve: resolve, pass: pass)
    }

    /// The tone-map pass descriptor: its colour texture is set per frame (a drawable) or once (a readback texture).
    static func makeFinalPass(texture: (any MTLTexture)? = nil) -> MTL4RenderPassDescriptor {
        let pass = MTL4RenderPassDescriptor()
        let c0 = pass.colorAttachments[0]!
        c0.texture = texture
        c0.loadAction = .dontCare   // the full-screen triangle writes every pixel
        c0.storeAction = .store
        return pass
    }

    // MARK: Encoding

    /// Encodes the HDR scene pass into `encoder` (pass already begun on `HDRTargets.pass`): the background, then
    /// `model`'s draws. `frame` is the GPU address of this pass's FrameUniforms.
    /// `markers` (if it holds any) are drawn right after the opaque draws as one instanced draw.
    func encodeScene(_ model: GPUModel?, markers: MarkerInstances? = nil, frame: MTLGPUAddress, drawBackground: Bool,
                     sampleCount: Int, width: Int, height: Int, into encoder: any MTL4RenderCommandEncoder) throws {
        // The previous frame's tone-map pass may still be reading the targets this pass clears.
        encoder.barrier(afterQueueStages: .fragment, beforeStages: .vertex, visibilityOptions: .device)
        encoder.setViewport(MTLViewport(originX: 0, originY: 0, width: Double(width), height: Double(height),
                                        znear: 0, zfar: 1))
        encoder.setFrontFacing(.counterClockwise)
        argumentTable.setAddress(frame, index: ShaderSlot.frame)
        argumentTable.setAddress(lighting.currentAddress, index: ShaderSlot.lighting)
        if let model { bindModel(model) }
        var drawnMarkers: MarkerInstances?
        if let markers, markers.count > 0, let buffer = markers.buffer {
            drawnMarkers = markers
            argumentTable.setAddress(resources.markerMesh.positions.gpuAddress, index: ShaderSlot.markerMesh)
            argumentTable.setAddress(buffer.gpuAddress, index: ShaderSlot.markerInstances)
        }
        encoder.setArgumentTable(argumentTable, stages: [.vertex, .fragment])

        if drawBackground {
            encoder.setRenderPipelineState(try pipeline(.background, colorFormat: Self.hdrFormat,
                                                        sampleCount: sampleCount))
            encoder.setDepthStencilState(depthOff)
            encoder.setCullMode(.none)
            encoder.drawPrimitives(primitiveType: .triangle, vertexStart: 0, vertexCount: 3)
        }
        if let model, model.drawList.count > 0 {
            try encodeModel(model, markers: drawnMarkers, sampleCount: sampleCount,
                            traced: lighting.tracesRays(model: model.generation), into: encoder)
        } else if let drawnMarkers {
            try encodeMarkers(drawnMarkers, sampleCount: sampleCount, into: encoder)
        }
    }

    /// The model's draws (opaque and mask, then the markers, then blend).
    private func encodeModel(_ model: GPUModel, markers: MarkerInstances?, sampleCount: Int, traced: Bool,
                             into encoder: any MTL4RenderCommandEncoder) throws {
        let list = model.drawList
        let indexBase = model.indices.gpuAddress
        var cull: Int8 = -1   // 0 back, 1 none, -1 not set yet
        func walk(_ range: Range<Int>) {
            for d in range {
                let ds: Int8 = list.doubleSided[d] ? 1 : 0
                if ds != cull {
                    cull = ds
                    encoder.setCullMode(ds == 1 ? .none : .back)
                }
                let first = Int(list.firstIndex[d])
                encoder.drawIndexedPrimitives(primitiveType: .triangle, indexCount: Int(list.indexCount[d]),
                                              indexType: .uint32, indexBuffer: indexBase + UInt64(first * 4),
                                              indexBufferLength: model.indexByteCount - first * 4,
                                              instanceCount: 1, baseVertex: 0, baseInstance: d)
            }
        }
        if list.blendStart > 0 {
            encoder.setRenderPipelineState(try pipeline(traced ? .opaqueRT : .opaque, colorFormat: Self.hdrFormat,
                                                        sampleCount: sampleCount))
            encoder.setDepthStencilState(depthWrite)
            walk(0..<list.blendStart)
        }
        if let markers { try encodeMarkers(markers, sampleCount: sampleCount, into: encoder) }
        if let table = lighting.key, table.viewModeLit, table.ground.enabled, table.model == model.generation {
            // The shadow catcher: a quad on the ground plane that only darkens what is behind it.
            encoder.setRenderPipelineState(try pipeline(traced ? .groundRT : .ground, colorFormat: Self.hdrFormat,
                                                        sampleCount: sampleCount))
            encoder.setDepthStencilState(depthReadOnly)
            encoder.setCullMode(.none)
            encoder.drawPrimitives(primitiveType: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
        if list.blendStart < list.count {
            encoder.setRenderPipelineState(try pipeline(traced ? .blendRT : .blend, colorFormat: Self.hdrFormat,
                                                        sampleCount: sampleCount))
            encoder.setDepthStencilState(depthReadOnly)
            walk(list.blendStart..<list.count)
        }
    }

    /// One instanced draw of the marker sphere: unlit, depth test and write on.
    private func encodeMarkers(_ markers: MarkerInstances, sampleCount: Int,
                               into encoder: any MTL4RenderCommandEncoder) throws {
        let mesh = resources.markerMesh
        encoder.setRenderPipelineState(try pipeline(.marker, colorFormat: Self.hdrFormat, sampleCount: sampleCount))
        encoder.setDepthStencilState(depthWrite)
        encoder.setCullMode(.back)
        encoder.drawIndexedPrimitives(primitiveType: .triangle, indexCount: mesh.indexCount, indexType: .uint16,
                                      indexBuffer: mesh.indices.gpuAddress,
                                      indexBufferLength: mesh.indexCount * 2, instanceCount: markers.count,
                                      baseVertex: 0, baseInstance: 0)
        markerDrawCalls += 1
        markerInstancesDrawn += markers.count
    }

    /// Encodes the tone-map pass into `encoder` (begun on a pass whose colour is the final `finalFormat` target):
    /// reads `hdr` (the resolved scene) and the frame uniforms' exposure, curve and view mode.
    func encodeTonemap(hdr: any MTLTexture, frame: MTLGPUAddress, finalFormat: MTLPixelFormat, width: Int,
                       height: Int, into encoder: any MTL4RenderCommandEncoder) throws {
        // Wait for the scene pass's resolve.
        encoder.barrier(afterQueueStages: .fragment, beforeStages: .fragment, visibilityOptions: .device)
        encoder.setViewport(MTLViewport(originX: 0, originY: 0, width: Double(width), height: Double(height),
                                        znear: 0, zfar: 1))
        argumentTable.setAddress(frame, index: ShaderSlot.frame)
        argumentTable.setTexture(hdr.gpuResourceID, index: ShaderSlot.hdrTexture)
        encoder.setArgumentTable(argumentTable, stages: [.vertex, .fragment])
        encoder.setRenderPipelineState(try pipeline(.tonemap, colorFormat: finalFormat, sampleCount: 1))
        encoder.setCullMode(.none)
        encoder.drawPrimitives(primitiveType: .triangle, vertexStart: 0, vertexCount: 3)
    }

    /// Encodes the accumulation pass into `encoder` (begun on one of `AccumulationTargets.passes`): the running
    /// average of the samples so far (`previous`) and this sample's image blended as `1 / (n + 1)`, n being the
    /// frame's `sampleIndex` (sample 0 just copies). `frame` is the GPU address of this sample's FrameUniforms.
    func encodeAccumulate(sample: any MTLTexture, previous: any MTLTexture, frame: MTLGPUAddress, width: Int,
                          height: Int, into encoder: any MTL4RenderCommandEncoder) throws {
        // The scene pass's resolve and the previous sample's average, and earlier frames still reading the target.
        encoder.barrier(afterQueueStages: .fragment, beforeStages: .vertex, visibilityOptions: .device)
        encoder.setViewport(MTLViewport(originX: 0, originY: 0, width: Double(width), height: Double(height),
                                        znear: 0, zfar: 1))
        argumentTable.setAddress(frame, index: ShaderSlot.frame)
        argumentTable.setTexture(sample.gpuResourceID, index: ShaderSlot.hdrTexture)
        argumentTable.setTexture(previous.gpuResourceID, index: ShaderSlot.previousTexture)
        encoder.setArgumentTable(argumentTable, stages: [.vertex, .fragment])
        encoder.setRenderPipelineState(try pipeline(.accumulate, colorFormat: Self.accumulationFormat, sampleCount: 1))
        encoder.setCullMode(.none)
        encoder.drawPrimitives(primitiveType: .triangle, vertexStart: 0, vertexCount: 3)
    }

    /// The model's streams and tables in the argument table.
    private func bindModel(_ model: GPUModel) {
        argumentTable.setAddress(model.positions.gpuAddress, index: ShaderSlot.positions)
        argumentTable.setAddress(model.attributes.gpuAddress, index: ShaderSlot.attributes)
        argumentTable.setAddress(model.materials.gpuAddress, index: ShaderSlot.materials)
        argumentTable.setAddress(model.draws.gpuAddress, index: ShaderSlot.draws)
        argumentTable.setAddress(model.textureTransforms.gpuAddress, index: ShaderSlot.textureTransforms)
    }

    // MARK: Lighting

    /// Builds what the light rig and the ground need for `model` and `settings` into `commandBuffer`, when that
    /// changed since the last call (the shadow maps, the contact shadow and the lighting table depend only on the
    /// model, the lights and the ground, never on the camera). Call once per command buffer, before the HDR scene
    /// pass encoder is created. Unchanged: nothing is encoded (the scene pass binds the current table).
    ///
    /// Each pass is its own render pass: one depth-only pass per shadow caster, then the contact shadow (a top-down
    /// height pass and two blur passes that also turn height into occlusion).
    ///
    /// `rayTracing`: this frame traces (shadows, AO, reflections as `settings.rayTracing` selects); false writes a
    /// raster table. Switching only rewrites the table's ray-tracing row (the first traced frame of a model builds
    /// its acceleration structure and waits for it).
    func prepareLighting(_ model: GPUModel?, settings: RenderSettings, rayTracing: Bool = false,
                         into commandBuffer: any MTL4CommandBuffer) throws {
        guard let model else { return }
        let lit = settings.viewMode == .lit || settings.viewMode == .clay || settings.viewMode == .wireframe
        let key = LightingKey(model: model.generation, lights: lit ? settings.lights : [],
                              ground: lit ? settings.ground : Ground(), viewModeLit: lit)
        var rtTable = RayTracingGPU()
        var rtKey = RayTracingKey.off
        if rayTracing, Self.usesRayTracing(settings, device: device), model.drawList.count > 0 {
            let accel = try model.ensureAccelerationStructure()
            rtTable = RayTracingGPU(model: model, accelerationStructure: accel, settings: settings.rayTracing)
            rtKey = RayTracingKey(model: model.generation, flags: rtTable.flags,
                                  aoRadius: settings.rayTracing.aoRadius,
                                  reflectionMaxRoughness: settings.rayTracing.reflectionMaxRoughness)
        }
        if key == lighting.key {
            if rtKey != lighting.rayTracingKey { lighting.rewriteRayTracing(rtTable, key: rtKey) }
            return
        }
        let start = DispatchTime.now().uptimeNanoseconds
        lighting.invalidate()
        let (slot, casters) = try lighting.write(key, bounds: model.bounds, rayTracing: rtTable)
        do {
            if casters > 0 { try encodeShadowPasses(model, slot: slot, casters: casters, into: commandBuffer) }
            if key.ground.enabled { try encodeContactPasses(model, slot: slot, into: commandBuffer) }
        } catch {
            lighting.invalidate()
            throw error
        }
        let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
        lighting.commit(key, rayTracing: rtKey, slot: slot, milliseconds: ms)
    }

    /// One depth-only pass per shadow caster into its layer of the shadow map: positions only, solid casters (mask
    /// and blend materials cast solid shadows, a deliberate simplification), cull none, depth bias against acne.
    private func encodeShadowPasses(_ model: GPUModel, slot: Int, casters: Int,
                                    into commandBuffer: any MTL4CommandBuffer) throws {
        let list = model.drawList
        let indexBase = model.indices.gpuAddress
        let size = Double(LightingResources.shadowSize)
        let pipeline = try pipeline(.shadow, colorFormat: .invalid, sampleCount: 1)
        argumentTable.setAddress(model.positions.gpuAddress, index: ShaderSlot.positions)
        for c in 0..<casters {
            guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: lighting.shadowPasses[c]) else {
                throw Render3DError.resource("shadow encoder")
            }
            // Earlier frames may still be reading the shadow map this pass clears.
            encoder.barrier(afterQueueStages: .fragment, beforeStages: .vertex, visibilityOptions: .device)
            encoder.setViewport(MTLViewport(originX: 0, originY: 0, width: size, height: size, znear: 0, zfar: 1))
            encoder.setRenderPipelineState(pipeline)
            encoder.setDepthStencilState(depthLess)
            encoder.setCullMode(.none)
            encoder.setFrontFacing(.counterClockwise)
            encoder.setDepthClipMode(.clamp)
            encoder.setDepthBias(2, slopeScale: 2, clamp: 0)
            argumentTable.setAddress(lighting.passAddress(slot: slot, row: c), index: ShaderSlot.pass)
            encoder.setArgumentTable(argumentTable, stages: [.vertex, .fragment])
            for d in 0..<list.count {
                let first = Int(list.firstIndex[d])
                encoder.drawIndexedPrimitives(primitiveType: .triangle, indexCount: Int(list.indexCount[d]),
                                              indexType: .uint32, indexBuffer: indexBase + UInt64(first * 4),
                                              indexBufferLength: model.indexByteCount - first * 4,
                                              instanceCount: 1, baseVertex: 0, baseInstance: 0)
            }
            encoder.endEncoding()
        }
    }

    /// The contact shadow: the model's height above the ground seen from below (the lowest surface wins), then a
    /// horizontal and a vertical Gaussian that turn the height into occlusion.
    private func encodeContactPasses(_ model: GPUModel, slot: Int, into commandBuffer: any MTL4CommandBuffer) throws {
        let list = model.drawList
        let indexBase = model.indices.gpuAddress
        let size = Double(LightingResources.contactSize)
        let viewport = MTLViewport(originX: 0, originY: 0, width: size, height: size, znear: 0, zfar: 1)

        guard let height = commandBuffer.makeRenderCommandEncoder(descriptor: lighting.contactPass) else {
            throw Render3DError.resource("contact encoder")
        }
        height.barrier(afterQueueStages: .fragment, beforeStages: .vertex, visibilityOptions: .device)
        height.setViewport(viewport)
        height.setRenderPipelineState(try pipeline(.contact, colorFormat: .r16Float, sampleCount: 1))
        height.setDepthStencilState(depthLess)
        height.setCullMode(.none)
        height.setFrontFacing(.counterClockwise)
        argumentTable.setAddress(model.positions.gpuAddress, index: ShaderSlot.positions)
        argumentTable.setAddress(lighting.passAddress(slot: slot, row: 2), index: ShaderSlot.pass)
        height.setArgumentTable(argumentTable, stages: [.vertex, .fragment])
        for d in 0..<list.count {
            let first = Int(list.firstIndex[d])
            height.drawIndexedPrimitives(primitiveType: .triangle, indexCount: Int(list.indexCount[d]),
                                         indexType: .uint32, indexBuffer: indexBase + UInt64(first * 4),
                                         indexBufferLength: model.indexByteCount - first * 4,
                                         instanceCount: 1, baseVertex: 0, baseInstance: 0)
        }
        height.endEncoding()

        let blurPipeline = try pipeline(.blur, colorFormat: .r16Float, sampleCount: 1)
        let blurs: [(MTL4RenderPassDescriptor, any MTLTexture, Int)] = [
            (lighting.blurPassH, lighting.contactHeight, 3), (lighting.blurPassV, lighting.contactA, 4)]
        for (pass, source, row) in blurs {
            guard let blur = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else {
                throw Render3DError.resource("contact blur encoder")
            }
            // Wait for the previous pass's writes (and for earlier frames still reading the target).
            blur.barrier(afterQueueStages: .fragment, beforeStages: [.vertex, .fragment], visibilityOptions: .device)
            blur.setViewport(viewport)
            blur.setRenderPipelineState(blurPipeline)
            blur.setDepthStencilState(depthOff)
            blur.setCullMode(.none)
            argumentTable.setTexture(source.gpuResourceID, index: ShaderSlot.hdrTexture)
            argumentTable.setAddress(lighting.passAddress(slot: slot, row: row), index: ShaderSlot.pass)
            blur.setArgumentTable(argumentTable, stages: [.vertex, .fragment])
            blur.drawPrimitives(primitiveType: .triangle, vertexStart: 0, vertexCount: 3)
            blur.endEncoding()
        }
    }

    // MARK: Uniforms

    /// The FrameUniforms for `camera` at `aspect`, lit by `environment` as `settings` say.
    ///
    /// `sample` is the ray-traced sample number (0 for raster frames): it seeds the shaders' random sequences and, from
    /// 1 on, shifts the image by a Halton(2, 3) offset within ±0.5 `size` pixels (the view-projection is jittered on
    /// the CPU, so nothing else changes).
    func frameUniforms(camera: Camera3D, aspect: Float, settings: RenderSettings, environment: EnvironmentMap,
                       sample: Int = 0, size: (width: Int, height: Int)? = nil) -> FrameUniforms {
        var viewProjection = camera.projectionMatrix(aspect: aspect) * camera.viewMatrix
        if sample >= 1, let size {
            let j = Self.jitter(sample: sample)
            var shift = matrix_identity_float4x4
            shift.columns.3.x = 2 * j.x / Float(size.width)
            shift.columns.3.y = 2 * j.y / Float(size.height)
            viewProjection = shift * viewProjection
        }
        var backgroundMode: UInt32 = 0
        var blur: Float = 0
        var color = SIMD4<Float>.zero
        switch settings.background {
        case .environment(let b):
            backgroundMode = 0
            blur = b
        case .color(let c):
            backgroundMode = 1
            color = SIMD4(SIMD3(c.x, c.y, c.z) * c.w, c.w)
        case .transparent:
            backgroundMode = 2
        }
        let sh = environment.irradianceSH
        func coefficient(_ i: Int) -> SIMD4<Float> { i < sh.count ? sh[i] : .zero }
        return FrameUniforms(
            viewProjection: viewProjection, inverseViewProjection: viewProjection.inverse,
            cameraPosition: SIMD4(camera.position, 1), exposure: exp2(settings.exposure),
            environmentIntensity: settings.environmentIntensity, rotationCos: cos(settings.environmentRotation),
            rotationSin: sin(settings.environmentRotation), specularMipCount: Float(environment.specularMipCount),
            viewMode: settings.viewMode.shaderIndex, backgroundMode: backgroundMode, backgroundBlur: blur,
            backgroundColor: color, specularCube: environment.specular.gpuResourceID,
            brdfLUT: brdf.lut.gpuResourceID, environmentSampler: resources.environmentSampler.gpuResourceID,
            tonemap: settings.tonemap.shaderIndex, sampleIndex: UInt32(max(sample, 0)),
            sh: (coefficient(0), coefficient(1), coefficient(2), coefficient(3), coefficient(4), coefficient(5),
                 coefficient(6), coefficient(7), coefficient(8)))
    }

    /// Whether the scene pass has to draw the background triangle (a transparent one is the clear).
    static func drawsBackground(_ settings: RenderSettings) -> Bool {
        if case .transparent = settings.background { return false }
        return true
    }
}
