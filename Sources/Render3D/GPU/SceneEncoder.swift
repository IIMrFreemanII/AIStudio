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
    /// Single-sample depth32Float (reversed Z) of the last scene pass, readable by shaders (depth of field): the
    /// multisampled depth resolved to its nearest sample, or `depth` itself without MSAA.
    var depthResolve: any MTLTexture
    var pass: MTL4RenderPassDescriptor
    var allocations: [any MTLAllocation] {
        var a: [any MTLAllocation] = color === resolve ? [depth, resolve] : [color, depth, resolve]
        if depthResolve !== depth { a.append(depthResolve) }
        return a
    }
}

/// The single-sample G-buffer of a denoised ray-traced frame, at the denoiser's input size.
struct GBufferTargets {
    static let colorFormats: [MTLPixelFormat] = [.rgba16Float, .rgba8Unorm, .rgba8Unorm, .rgba16Float, .r16Float,
                                                 .rg16Float, .r16Float]
    var width: Int, height: Int
    var color: any MTLTexture          // premultiplied linear HDR; alpha = coverage
    var depth: any MTLTexture          // depth32Float, reversed Z
    var diffuseAlbedo: any MTLTexture
    var specularAlbedo: any MTLTexture
    var normal: any MTLTexture
    var roughness: any MTLTexture
    var motion: any MTLTexture
    var specularHitDistance: any MTLTexture   // r16Float, world units (0: no traced reflection)
    var pass: MTL4RenderPassDescriptor
    var allocations: [any MTLAllocation] {
        [color, depth, diffuseAlbedo, specularAlbedo, normal, roughness, motion, specularHitDistance]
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
/// targets: its owners (OffscreenRenderer, Render3DFrameDriver) cache those by size and begin the encoders.
///
/// Not thread-safe: one owner at a time (OffscreenRenderer holds its lock, a Render3DFrameDriver belongs to its
/// host's thread).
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
    /// The line overlay: read-only, passing where the lines are in front of or at the scene (`greaterEqual`, reversed
    /// Z), and where they are behind it (`less`: the x-ray pass).
    private let depthLines: any MTLDepthStencilState
    private let depthLinesHidden: any MTLDepthStencilState
    /// Per-pass line parameters (`LineParamsGPU`, one 256-byte slot each), a ring: a slot is rewritten only after
    /// `lineParamSlots` later scene passes were encoded, and no more than that many are ever in flight.
    private let lineParams: any MTLBuffer
    private var lineParamNext = 0
    static let lineParamSlots = 16
    /// Ordinary Z for the shadow and contact passes: nearer fragments have the smaller depth (`less`).
    private let depthLess: any MTLDepthStencilState

    /// Marker draws encoded and instances drawn since creation (for tests: 1000 markers are one draw).
    private(set) var markerDrawCalls = 0
    private(set) var markerInstancesDrawn = 0
    /// Line draws encoded and segments drawn since creation (for tests: 10 000 lines are one draw, two with x-ray).
    private(set) var lineDrawCalls = 0
    private(set) var lineSegmentsDrawn = 0
    /// Mesh draws encoded since creation (for tests: at most two per scene pass).
    private(set) var meshletDrawCalls = 0

    private enum Kind: Hashable {
        case opaque, blend, background, tonemap, marker, shadow, contact, blur, ground, lines, linesXray
        /// The PBR and ground fragments specialised to trace rays (a function constant, so the raster ones carry no
        /// ray-tracing code), and the accumulation blend.
        case opaqueRT, blendRT, groundRT, accumulate
        /// The opaque draws through the meshlet object and mesh shaders (raster and ray-traced fragments).
        case opaqueMesh, opaqueMeshRT
    }

    /// Meshlets per object threadgroup (one SIMD-group) and threads per mesh threadgroup (≥ 124 triangles, ≥ 64
    /// vertices); the object shader's payload is one meshlet index per object thread.
    static let meshletsPerObjectGroup = 32
    static let meshThreads = 128

    private struct PipelineKey: Hashable {
        var device: ObjectIdentifier
        var kind: Kind
        var colorFormat: MTLPixelFormat
        var sampleCount: Int
        var gbuffer: Bool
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
        dd.depthCompareFunction = .greaterEqual
        dd.isDepthWriteEnabled = false
        guard let dl = device.device.makeDepthStencilState(descriptor: dd) else {
            throw Render3DError.resource("depth state")
        }
        dd.depthCompareFunction = .less
        guard let dh = device.device.makeDepthStencilState(descriptor: dd) else {
            throw Render3DError.resource("depth state")
        }
        depthLines = dl
        depthLinesHidden = dh
        guard let lp = device.device.makeBuffer(length: Self.lineParamSlots * 256, options: .storageModeShared) else {
            throw Render3DError.resource("line parameters")
        }
        device.makeResident([lp])
        lineParams = lp
        depthWrite = w
        depthReadOnly = r
        depthOff = o
    }

    // MARK: Pipelines

    private func pipeline(_ kind: Kind, colorFormat: MTLPixelFormat, sampleCount: Int, gbuffer: Bool = false) throws
        -> any MTLRenderPipelineState {
        let key = PipelineKey(device: ObjectIdentifier(device), kind: kind, colorFormat: colorFormat,
                              sampleCount: sampleCount, gbuffer: gbuffer)
        Self.pipelineLock.lock()
        defer { Self.pipelineLock.unlock() }
        if let p = Self.pipelineCache[key] { return p }
        if kind == .opaqueMesh || kind == .opaqueMeshRT {
            let p = try device.makeMeshRenderPipeline(
                object: "meshletObject", mesh: "meshletMesh", fragment: "pbrFragment",
                colorFormats: gbuffer ? GBufferTargets.colorFormats : [colorFormat],
                sampleCount: gbuffer ? 1 : sampleCount, objectThreads: Self.meshletsPerObjectGroup,
                meshThreads: Self.meshThreads, payloadLength: Self.meshletsPerObjectGroup * 4,
                constants: [0: kind == .opaqueMeshRT, 1: gbuffer])
            Self.pipelineCache[key] = p
            return p
        }
        let (vertex, fragment): (String, String) = switch kind {
        case .opaque, .blend, .opaqueRT, .blendRT: ("pbrVertex", "pbrFragment")
        case .opaqueMesh, .opaqueMeshRT: ("", "")   // handled above
        case .background: ("backgroundVertex", "backgroundFragment")
        case .tonemap: ("tonemapVertex", "tonemapFragment")
        case .marker: ("markerVertex", "markerFragment")
        case .lines: ("lineVertex", "lineFragment")
        case .linesXray: ("lineVertex", "lineXrayFragment")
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
        let blending = kind == .blend || kind == .ground || kind == .lines || kind == .linesXray || kind == .blendRT || kind == .groundRT
        let p: any MTLRenderPipelineState
        if kind == .shadow {
            p = try device.makeDepthOnlyPipeline(vertex: vertex)
        } else if gbuffer, kind != .accumulate {
            // The scene fragments write all six targets; the ground masks attachments 1-5 (its values mean nothing).
            p = try device.makeRenderPipeline(vertex: vertex, fragment: fragment,
                                              colorFormats: GBufferTargets.colorFormats, sampleCount: 1,
                                              blending: blending, constants: [0: traced ?? false, 1: true],
                                              colorOnly: kind == .ground || kind == .lines || kind == .linesXray)
        } else {
            p = try device.makeRenderPipeline(vertex: vertex, fragment: fragment, colorFormat: colorFormat,
                                              sampleCount: sampleCount, blending: blending, rayTracing: traced)
        }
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
        depthDesc.usage = samples > 1 ? .renderTarget : [.renderTarget, .shaderRead]
        depthDesc.storageMode = .private
        guard let resolve = device.device.makeTexture(descriptor: resolveDesc),
              let depth = device.device.makeTexture(descriptor: depthDesc) else {
            throw Render3DError.resource("render targets")
        }
        var depthResolve = depth
        if samples > 1 {
            let rd = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: depthFormat, width: width, height: height,
                                                              mipmapped: false)
            rd.usage = [.renderTarget, .shaderRead]
            rd.storageMode = .private
            guard let r = device.device.makeTexture(descriptor: rd) else {
                throw Render3DError.resource("render targets")
            }
            depthResolve = r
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
        configureDepth(pass.depthAttachment!, depth: depth, resolve: depthResolve)
        return HDRTargets(color: color, depth: depth, resolve: resolve, depthResolve: depthResolve, pass: pass)
    }

    /// A scene pass's depth attachment: cleared to 0 (reversed Z) and kept for the post effects, resolved to the
    /// nearest sample (the largest value) when multisampled.
    static func configureDepth(_ d0: MTLRenderPassDepthAttachmentDescriptor, depth: any MTLTexture,
                               resolve: any MTLTexture) {
        d0.texture = depth
        d0.loadAction = .clear
        d0.clearDepth = 0
        if resolve !== depth {
            d0.resolveTexture = resolve
            d0.depthResolveFilter = .max
            d0.storeAction = .multisampleResolve
        } else {
            d0.storeAction = .store
        }
    }

    /// The G-buffer targets for `width`×`height` and their pass descriptor (built once per size). Every texture is
    /// private with `usage` plus render target and shader read. Cleared to: colour 0, diffuse albedo 1, specular
    /// albedo 0, normal 0, roughness 1, motion 0, depth 0 (reversed Z). Everything is stored, depth included (the
    /// denoiser reads it).
    static func makeGBufferTargets(device: RenderDevice, width: Int, height: Int, usage: MTLTextureUsage) throws
        -> GBufferTargets {
        func texture(_ format: MTLPixelFormat) throws -> any MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height,
                                                             mipmapped: false)
            d.usage = usage.union([.renderTarget, .shaderRead])
            d.storageMode = .private
            guard let t = device.device.makeTexture(descriptor: d) else {
                throw Render3DError.resource("G-buffer targets")
            }
            return t
        }
        let formats = GBufferTargets.colorFormats
        let color = try texture(formats[0]), diffuse = try texture(formats[1]), specular = try texture(formats[2])
        let normal = try texture(formats[3]), roughness = try texture(formats[4]), motion = try texture(formats[5])
        let hitDistance = try texture(formats[6])
        let depth = try texture(depthFormat)
        let pass = MTL4RenderPassDescriptor()
        let attachments: [(any MTLTexture, MTLClearColor)] = [
            (color, MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)),
            (diffuse, MTLClearColor(red: 1, green: 1, blue: 1, alpha: 1)),
            (specular, MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)),
            (normal, MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)),
            (roughness, MTLClearColor(red: 1, green: 0, blue: 0, alpha: 0)),
            (motion, MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)),
            (hitDistance, MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0))]
        for (i, a) in attachments.enumerated() {
            let c = pass.colorAttachments[i]!
            c.texture = a.0
            c.loadAction = .clear
            c.clearColor = a.1
            c.storeAction = .store
        }
        let d0 = pass.depthAttachment!
        d0.texture = depth
        d0.loadAction = .clear
        d0.clearDepth = 0
        d0.storeAction = .store
        return GBufferTargets(width: width, height: height, color: color, depth: depth, diffuseAlbedo: diffuse,
                              specularAlbedo: specular, normal: normal, roughness: roughness, motion: motion,
                              specularHitDistance: hitDistance, pass: pass)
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
    /// `lines` (if it holds any) are drawn last, over everything, depth-tested against the opaque draws: one
    /// instanced draw, and a second for the hidden parts when it has x-ray on. `lineViewHeight` is the height in
    /// points of the view this pass is for (its width in points is `lines.width`; the default, the pass's own height,
    /// makes a point one pixel): the line width in pixels is `lines.width` × `height` / `lineViewHeight`.
    /// `gbuffer`: the pass is on a `GBufferTargets.pass` (single sample): the pipelines write all six targets, and the
    /// ground (shadow maps only, masked G-buffer attachments) never traces rays.
    /// `meshlets`: the opaque draws go through the meshlet mesh shaders (culling clusters outside the view or facing
    /// away) instead of the vertex pipeline.
    func encodeScene(_ model: GPUModel?, markers: MarkerInstances? = nil, lines: LineInstances? = nil,
                     lineViewHeight: Float? = nil, frame: MTLGPUAddress, drawBackground: Bool,
                     sampleCount: Int, width: Int, height: Int, into encoder: any MTL4RenderCommandEncoder,
                     gbuffer: Bool = false, meshlets: Bool = true) throws {
        precondition(!gbuffer || sampleCount == 1, "the G-buffer pass is single-sample")
        let format = Self.hdrFormat
        // The previous frame's tone-map pass (or its denoiser, a compute pass) may still be reading the targets this
        // pass clears.
        encoder.barrier(afterQueueStages: [.fragment, .dispatch], beforeStages: [.vertex, .object, .mesh],
                        visibilityOptions: .device)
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
        var drawnLines: LineInstances?
        var lineBindings: (instances: MTLGPUAddress, params: MTLGPUAddress)?
        if let lines, lines.count > 0, let buffer = lines.buffer {
            drawnLines = lines
            let slot = lineParamNext
            lineParamNext = (lineParamNext + 1) % Self.lineParamSlots
            let scale = Float(height) / max(lineViewHeight ?? Float(height), 1)
            lineParams.contents().advanced(by: slot * 256).storeBytes(
                of: LineParamsGPU(viewport: SIMD2(Float(width), Float(height)), width: lines.width * scale),
                as: LineParamsGPU.self)
            lineBindings = (buffer.gpuAddress, lineParams.gpuAddress + UInt64(slot * 256))
        }
        encoder.setArgumentTable(argumentTable, stages: [.vertex, .fragment, .object, .mesh])

        if drawBackground {
            encoder.setRenderPipelineState(try pipeline(.background, colorFormat: format, sampleCount: sampleCount,
                                                        gbuffer: gbuffer))
            encoder.setDepthStencilState(depthOff)
            encoder.setCullMode(.none)
            encoder.drawPrimitives(primitiveType: .triangle, vertexStart: 0, vertexCount: 3)
        }
        if let model, model.drawList.count > 0 {
            try encodeModel(model, markers: drawnMarkers, sampleCount: sampleCount,
                            traced: lighting.tracesRays(model: model.generation), gbuffer: gbuffer,
                            meshlets: meshlets, into: encoder)
        } else if let drawnMarkers {
            try encodeMarkers(drawnMarkers, sampleCount: sampleCount, gbuffer: gbuffer, into: encoder)
        }
        if let drawnLines, let lineBindings {
            try encodeLines(drawnLines, bindings: lineBindings, sampleCount: sampleCount, gbuffer: gbuffer, into: encoder)
        }
    }

    /// One instanced draw of every line segment (6 vertices each): unlit, alpha blended, no depth write, passing
    /// where the line is in front of the scene. With `lines.xray`, a second instanced draw of the parts behind it.
    private func encodeLines(_ lines: LineInstances, bindings: (instances: MTLGPUAddress, params: MTLGPUAddress),
                             sampleCount: Int, gbuffer: Bool, into encoder: any MTL4RenderCommandEncoder) throws {
        argumentTable.setAddress(bindings.instances, index: ShaderSlot.lineInstances)
        argumentTable.setAddress(bindings.params, index: ShaderSlot.lineParams)
        encoder.setCullMode(.none)
        let passes: [(Kind, any MTLDepthStencilState)] = lines.xray
            ? [(.lines, depthLines), (.linesXray, depthLinesHidden)] : [(.lines, depthLines)]
        for (kind, depth) in passes {
            encoder.setRenderPipelineState(try pipeline(kind, colorFormat: Self.hdrFormat, sampleCount: sampleCount,
                                                        gbuffer: gbuffer))
            encoder.setDepthStencilState(depth)
            encoder.drawPrimitives(primitiveType: .triangle, vertexStart: 0, vertexCount: 6,
                                   instanceCount: lines.count, baseInstance: 0)
            lineDrawCalls += 1
            lineSegmentsDrawn += lines.count
        }
    }

    /// The model's draws (opaque and mask, then the markers, then blend).
    private func encodeModel(_ model: GPUModel, markers: MarkerInstances?, sampleCount: Int, traced: Bool,
                             gbuffer: Bool, meshlets: Bool, into encoder: any MTL4RenderCommandEncoder) throws {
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
        if list.blendStart > 0 && meshlets {
            // Two mesh draws: the single-sided meshlets (back faces culled) and the double-sided ones. The object
            // shader reads its draw's range from the range table.
            encoder.setRenderPipelineState(try pipeline(traced ? .opaqueMeshRT : .opaqueMesh,
                                                        colorFormat: Self.hdrFormat, sampleCount: sampleCount,
                                                        gbuffer: gbuffer))
            encoder.setDepthStencilState(depthWrite)
            for (i, range) in model.meshletRanges.enumerated() where range.count > 0 {
                encoder.setCullMode(i == 0 ? .back : .none)
                argumentTable.setAddress(model.meshletRangeTable.gpuAddress
                                         + UInt64(i * GPUModel.meshletRangeStride), index: ShaderSlot.meshletRange)
                let groups = (Int(range.count) + Self.meshletsPerObjectGroup - 1) / Self.meshletsPerObjectGroup
                encoder.drawMeshThreadgroups(threadgroupsPerGrid: MTLSize(width: groups, height: 1, depth: 1),
                                             threadsPerObjectThreadgroup: MTLSize(width: Self.meshletsPerObjectGroup,
                                                                                  height: 1, depth: 1),
                                             threadsPerMeshThreadgroup: MTLSize(width: Self.meshThreads, height: 1,
                                                                                depth: 1))
                meshletDrawCalls += 1
            }
            cull = -1
        } else if list.blendStart > 0 {
            encoder.setRenderPipelineState(try pipeline(traced ? .opaqueRT : .opaque, colorFormat: Self.hdrFormat,
                                                        sampleCount: sampleCount, gbuffer: gbuffer))
            encoder.setDepthStencilState(depthWrite)
            walk(0..<list.blendStart)
        }
        if let markers { try encodeMarkers(markers, sampleCount: sampleCount, gbuffer: gbuffer, into: encoder) }
        if let table = lighting.key, table.viewModeLit, table.ground.enabled, table.model == model.generation {
            // The shadow catcher: a quad on the ground plane that only darkens what is behind it.
            encoder.setRenderPipelineState(try pipeline(traced && !gbuffer ? .groundRT : .ground,
                                                        colorFormat: Self.hdrFormat, sampleCount: sampleCount,
                                                        gbuffer: gbuffer))
            encoder.setDepthStencilState(depthReadOnly)
            encoder.setCullMode(.none)
            encoder.drawPrimitives(primitiveType: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
        if list.blendStart < list.count {
            encoder.setRenderPipelineState(try pipeline(traced ? .blendRT : .blend, colorFormat: Self.hdrFormat,
                                                        sampleCount: sampleCount, gbuffer: gbuffer))
            encoder.setDepthStencilState(depthReadOnly)
            walk(list.blendStart..<list.count)
        }
    }

    /// One instanced draw of the marker sphere: unlit, depth test and write on.
    private func encodeMarkers(_ markers: MarkerInstances, sampleCount: Int, gbuffer: Bool,
                               into encoder: any MTL4RenderCommandEncoder) throws {
        let mesh = resources.markerMesh
        encoder.setRenderPipelineState(try pipeline(.marker, colorFormat: Self.hdrFormat, sampleCount: sampleCount,
                                                    gbuffer: gbuffer))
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
        // Wait for the scene pass's resolve (or the denoiser's composite, a compute pass).
        encoder.barrier(afterQueueStages: [.fragment, .dispatch], beforeStages: .fragment, visibilityOptions: .device)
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
        argumentTable.setAddress(model.meshlets.gpuAddress, index: ShaderSlot.meshlets)
        argumentTable.setAddress(model.meshletVertices.gpuAddress, index: ShaderSlot.meshletVertices)
        argumentTable.setAddress(model.meshletTriangles.gpuAddress, index: ShaderSlot.meshletTriangles)
        argumentTable.setAddress(model.meshletRangeTable.gpuAddress, index: ShaderSlot.meshletRange)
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
                       sample: Int = 0, size: (width: Int, height: Int)? = nil,
                       previousViewProjection: simd_float4x4? = nil) -> FrameUniforms {
        let unjittered = camera.projectionMatrix(aspect: aspect) * camera.viewMatrix
        var viewProjection = unjittered
        var pixelJitter = SIMD2<Float>.zero
        if sample >= 1, let size {
            let j = Self.jitter(sample: sample)
            pixelJitter = SIMD2(j.x, -j.y)   // NDC y is up, image y is down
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
                 coefficient(6), coefficient(7), coefficient(8)),
            previousViewProjection: previousViewProjection ?? unjittered, unjitteredViewProjection: unjittered,
            jitterAndSize: SIMD4(pixelJitter.x, pixelJitter.y, Float(size?.width ?? 0), Float(size?.height ?? 0)))
    }

    /// Whether the scene pass has to draw the background triangle (a transparent one is the clear).
    static func drawsBackground(_ settings: RenderSettings) -> Bool {
        if case .transparent = settings.background { return false }
        return true
    }
}
