import Foundation
import Metal
import simd

/// Per-frame camera values of the post stage.
struct PostFrame {
    /// The projection's depth terms for a reversed-Z depth value d: view distance = y / (d + x).
    /// x = projection.columns.2.z, y = projection.columns.3.z of `Camera3D.projectionMatrix(aspect:)`
    /// (that matrix has row 2 = (0, 0, n/(f−n), f·n/(f−n)), so d = 0 maps to distance f).
    var depthToDistance: SIMD2<Float>
    /// The sharp distance (world units from the camera) for depth of field.
    var focusDistance: Float

    /// From the camera: `focusDistance` = settings.depthOfField.focusDistance ?? distance(camera.position, camera.target).
    static func make(camera: Camera3D, aspect: Float, settings: PostEffects) -> PostFrame {
        let p = camera.projectionMatrix(aspect: aspect)
        return PostFrame(depthToDistance: SIMD2(p.columns.2.z, p.columns.3.z),
                         focusDistance: settings.depthOfField.focusDistance
                            ?? simd_distance(camera.position, camera.target))
    }
}

/// Mirrored by `PostParams` in Shaders/Post.metal. 64 bytes.
struct PostParamsGPU {
    var size: SIMD2<Float>            // output width, height in pixels
    var depthToDistance: SIMD2<Float>
    var focusDistance: Float
    var cocScale: Float               // pixels: aperture × maxBlur × height
    var maxCoC: Float                 // pixels: maxBlur × height (the cap; also the gather radius)
    var bloomIntensity: Float
    var bloomRadius: Float            // tent filter radius in source texels (settings.bloom.radius)
    var bloomLevels: Float            // number of mip levels in the bloom chain
    var vignetteIntensity: Float
    var vignetteSmoothness: Float
    var flags: UInt32                 // 1 depth of field, 2 bloom, 4 vignette
    var focusRange: Float = 0         // share of focusDistance in front and behind that stays sharp
    var pad1: UInt32 = 0, pad2: UInt32 = 0
}

/// Depth of field, bloom and vignette for one image size: compute passes from the HDR image (rgba16Float,
/// premultiplied linear) to an rgba16Float image the tone-map pass reads. Everything is made once per size.
final class PostProcessor: @unchecked Sendable {
    /// Whether `settings` asks for any effect in a view mode they apply to (.lit, .clay, .wireframe only).
    static func applies(_ settings: RenderSettings) -> Bool {
        switch settings.viewMode {
        case .lit, .clay, .wireframe: return settings.post.anyEnabled
        default: return false
        }
    }

    private static let slotStride = 256
    private static let slotCount = 3 * 2

    let width: Int, height: Int
    /// Everything this object made that has to be resident (outputs, stage, both bloom chains, params buffer).
    let allocations: [any MTLAllocation]

    private let outputs: [any MTLTexture]
    private let stage: any MTLTexture
    private let down: any MTLTexture
    private let up: any MTLTexture
    private let downViews: [any MTLTexture]
    private let upViews: [any MTLTexture]
    private let levels: Int
    private let params: any MTLBuffer
    private let pipelines: Pipelines
    private let argumentTable: any MTL4ArgumentTable

    private struct Pipelines {
        var depthOfField, downFirst, down, up, composite: any MTLComputePipelineState
    }

    private static let pipelineLock = NSLock()
    nonisolated(unsafe) private static var pipelineCache: [ObjectIdentifier: Pipelines] = [:]

    private static func pipelines(_ device: RenderDevice) throws -> Pipelines {
        pipelineLock.lock()
        defer { pipelineLock.unlock() }
        let key = ObjectIdentifier(device)
        if let p = pipelineCache[key] { return p }
        func make(_ name: String) throws -> any MTLComputePipelineState {
            let fd = MTL4LibraryFunctionDescriptor()
            fd.name = name
            fd.library = device.library
            let desc = MTL4ComputePipelineDescriptor()
            desc.computeFunctionDescriptor = fd
            do { return try device.compiler.makeComputePipelineState(descriptor: desc) } catch {
                throw Render3DError.pipeline("\(name): \(error.localizedDescription)")
            }
        }
        let p = Pipelines(depthOfField: try make("postDepthOfField"), downFirst: try make("postBloomDownFirst"),
                          down: try make("postBloomDown"), up: try make("postBloomUp"),
                          composite: try make("postComposite"))
        pipelineCache[key] = p
        return p
    }

    init(device: RenderDevice, width: Int, height: Int) throws {
        self.width = width
        self.height = height
        func texture(_ w: Int, _ h: Int, levels: Int = 1) throws -> any MTLTexture {
            let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: w, height: h,
                                                              mipmapped: levels > 1)
            td.mipmapLevelCount = levels
            td.usage = [.shaderRead, .shaderWrite]
            td.storageMode = .private
            guard let t = device.device.makeTexture(descriptor: td) else {
                throw Render3DError.resource("post effects texture")
            }
            return t
        }
        let halfW = max(1, width / 2), halfH = max(1, height / 2)
        let n = min(max(Int(log2(Double(min(halfW, halfH)))) - 2, 1), 6)
        levels = n
        outputs = [try texture(width, height), try texture(width, height)]
        stage = try texture(width, height)
        down = try texture(halfW, halfH, levels: n)
        up = try texture(halfW, halfH, levels: n)
        func views(_ t: any MTLTexture) throws -> [any MTLTexture] {
            try (0..<n).map { i in
                guard let v = t.makeTextureView(pixelFormat: .rgba16Float, textureType: .type2D,
                                                levels: i..<(i + 1), slices: 0..<1) else {
                    throw Render3DError.resource("post effects texture view")
                }
                return v
            }
        }
        downViews = try views(down)
        upViews = try views(up)
        guard let buffer = device.device.makeBuffer(length: Self.slotStride * Self.slotCount,
                                                    options: .storageModeShared) else {
            throw Render3DError.resource("post effects params buffer")
        }
        params = buffer
        pipelines = try Self.pipelines(device)
        let td = MTL4ArgumentTableDescriptor()
        td.maxBufferBindCount = 1
        td.maxTextureBindCount = 4
        do { argumentTable = try device.device.makeArgumentTable(descriptor: td) } catch {
            throw Render3DError.resource("argument table: \(error.localizedDescription)")
        }
        allocations = [outputs[0], outputs[1], stage, down, up, buffer]
    }

    /// Encodes the enabled effects and returns what the tone-map pass should read: `hdr` itself when none is enabled
    /// (nothing encoded), else outputs[output]. `depth` is depth32Float reversed Z at any size (sampled with normalized
    /// coordinates, nearest). `output` is 0 or 1 (two results per frame: a frame and its in-between frame). `slot` 0..<3 is
    /// the frame-in-flight slot; the params ring has 3 × 2 slots of 256 bytes, index slot * 2 + output.
    /// `fence`: when non-nil, the compute encoder waits for it before its first dispatch and updates it after its last.
    func encode(hdr: any MTLTexture, depth: any MTLTexture, settings: PostEffects, frame: PostFrame, output: Int,
                slot: Int, fence: (any MTLFence)?, into commandBuffer: any MTL4CommandBuffer) throws -> any MTLTexture {
        precondition(output == 0 || output == 1, "post output index out of range")
        precondition(slot >= 0 && slot < 3, "post params slot out of range")
        let dof = settings.depthOfField.enabled, bloom = settings.bloom.enabled, vignette = settings.vignette.enabled
        guard dof || bloom || vignette else { return hdr }

        let maxCoC = settings.depthOfField.maxBlur * Float(height)
        var flags: UInt32 = 0
        if dof { flags |= 1 }
        if bloom { flags |= 2 }
        if vignette { flags |= 4 }
        let offset = (slot * 2 + output) * Self.slotStride
        (params.contents() + offset).storeBytes(
            of: PostParamsGPU(size: SIMD2(Float(width), Float(height)), depthToDistance: frame.depthToDistance,
                              focusDistance: frame.focusDistance,
                              cocScale: settings.depthOfField.aperture * maxCoC, maxCoC: maxCoC,
                              bloomIntensity: min(max(settings.bloom.intensity, 0), 1),
                              bloomRadius: settings.bloom.radius, bloomLevels: Float(levels),
                              vignetteIntensity: settings.vignette.intensity,
                              vignetteSmoothness: settings.vignette.smoothness, flags: flags,
                              focusRange: max(settings.depthOfField.focusRange, 0)),
            as: PostParamsGPU.self)
        argumentTable.setAddress(params.gpuAddress + UInt64(offset), index: 0)

        guard let encoder = commandBuffer.makeComputeCommandEncoder() else {
            throw Render3DError.resource("post effects encoder")
        }
        encoder.barrier(afterQueueStages: [.fragment, .dispatch], beforeStages: .dispatch, visibilityOptions: .device)
        if let fence { encoder.waitForFence(fence, beforeEncoderStages: .dispatch) }
        encoder.setArgumentTable(argumentTable)

        let result = outputs[output]
        var dispatched = false
        // Textures go to slots 0, 1 (and 2); the last one is the target. No arrays: nothing is allocated per frame.
        func dispatch(_ pipeline: any MTLComputePipelineState, _ t0: any MTLTexture, _ t1: any MTLTexture,
                      _ t2: (any MTLTexture)? = nil, gridOf target: any MTLTexture) {
            if dispatched {
                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch,
                                visibilityOptions: .device)
            }
            dispatched = true
            argumentTable.setTexture(t0.gpuResourceID, index: 0)
            argumentTable.setTexture(t1.gpuResourceID, index: 1)
            if let t2 { argumentTable.setTexture(t2.gpuResourceID, index: 2) }
            encoder.setComputePipelineState(pipeline)
            encoder.dispatchThreadgroups(
                threadgroupsPerGrid: MTLSize(width: (target.width + 7) / 8, height: (target.height + 7) / 8, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
        }

        var source = hdr
        if dof {
            let target = (bloom || vignette) ? stage : result
            dispatch(pipelines.depthOfField, hdr, depth, target, gridOf: target)
            source = target
        }
        var bloomTexture = downViews[0]
        if bloom {
            dispatch(pipelines.downFirst, source, downViews[0], gridOf: downViews[0])
            for i in 1..<levels { dispatch(pipelines.down, downViews[i - 1], downViews[i], gridOf: downViews[i]) }
            if levels > 1 {
                for i in stride(from: levels - 2, through: 0, by: -1) {
                    let smaller = i + 1 == levels - 1 ? downViews[levels - 1] : upViews[i + 1]
                    dispatch(pipelines.up, smaller, downViews[i], upViews[i], gridOf: upViews[i])
                }
                bloomTexture = upViews[0]
            }
        }
        if bloom || vignette {
            dispatch(pipelines.composite, source, bloomTexture, result, gridOf: result)
        }
        if let fence { encoder.updateFence(fence, afterEncoderStages: .dispatch) }
        encoder.endEncoding()
        return result
    }
}
