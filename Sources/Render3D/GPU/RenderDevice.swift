import Foundation
import Metal

public enum Render3DError: Error, LocalizedError {
    case noMetal4Device, shaderLibraryMissing, pipeline(String), resource(String), timeout

    public var errorDescription: String? {
        switch self {
        case .noMetal4Device: return "This Mac has no GPU that supports Metal 4."
        case .shaderLibraryMissing: return "The 3D renderer's shader library is missing from the app."
        case .pipeline(let why): return "A 3D render pipeline could not be built: \(why)"
        case .resource(let why): return "A 3D resource could not be created: \(why)"
        case .timeout: return "The GPU did not finish drawing in time."
        }
    }
}

/// The Metal 4 device, queue, shader library and the residency set for long-lived resources, shared by every
/// renderer in the process.
public final class RenderDevice: @unchecked Sendable {
    public static let shared: RenderDevice? = try? RenderDevice()   // nil without a Metal 4 GPU

    public let device: any MTLDevice
    public let queue: any MTL4CommandQueue
    /// Whether ray tracing from render pipelines works here (RayTracing settings are ignored when it doesn't).
    public var supportsRayTracing: Bool { device.supportsRaytracing && device.supportsRaytracingFromRender }
    public let compiler: any MTL4Compiler
    public let library: any MTLLibrary
    /// Long-lived resources (model buffers and textures); added to `queue` once, committed after each change.
    public let residency: any MTLResidencySet

    private let lock = NSLock()
    private var samplers: [SamplerDesc: any MTLSamplerState] = [:]
    /// A 1x1 white texture bound when a material has no base colour texture (an unbound slot is an error).
    let fallbackTexture: any MTLTexture
    let fallbackSampler: any MTLSamplerState

    public init() throws {
        guard let device = MTLCreateSystemDefaultDevice(), device.supportsFamily(.metal4) else {
            throw Render3DError.noMetal4Device
        }
        guard let queue = device.makeMTL4CommandQueue() else {
            throw Render3DError.resource("command queue")
        }
        self.device = device
        self.queue = queue
        do {
            compiler = try device.makeCompiler(descriptor: MTL4CompilerDescriptor())
        } catch {
            throw Render3DError.pipeline("compiler: \(error.localizedDescription)")
        }
        do {
            library = try device.makeDefaultLibrary(bundle: .module)
        } catch {
            throw Render3DError.shaderLibraryMissing
        }
        residency = try device.makeResidencySet(descriptor: MTLResidencySetDescriptor())
        queue.addResidencySet(residency)

        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm_srgb, width: 1, height: 1,
                                                          mipmapped: false)
        td.usage = .shaderRead
        td.storageMode = .shared
        guard let white = device.makeTexture(descriptor: td) else { throw Render3DError.resource("fallback texture") }
        var px: [UInt8] = [255, 255, 255, 255]
        white.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &px, bytesPerRow: 4)
        fallbackTexture = white
        let sd = MTLSamplerDescriptor()
        sd.supportArgumentBuffers = true
        guard let s = device.makeSamplerState(descriptor: sd) else { throw Render3DError.resource("fallback sampler") }
        fallbackSampler = s
        makeResident([white])
    }

    /// A render pipeline from `vertex`/`fragment` function names in `library`, built with the MTL4 compiler.
    /// Depth comes from the render pass, so the pipeline only knows the colour format and sample count.
    /// The fragment functions declare the function constants 0 (ray tracing) and 1 (G-buffer); this one always sets
    /// both: ray tracing as asked (`nil`: off) and no G-buffer.
    public func makeRenderPipeline(vertex: String, fragment: String, colorFormat: MTLPixelFormat,
                                   sampleCount: Int, blending: Bool, rayTracing: Bool? = nil) throws
        -> any MTLRenderPipelineState {
        try makeRenderPipeline(vertex: vertex, fragment: fragment, colorFormats: [colorFormat],
                               sampleCount: sampleCount, blending: blending,
                               constants: [0: rayTracing ?? false, 1: false], colorOnly: false)
    }

    /// A render pipeline over several colour attachments. `blending` (premultiplied alpha) applies to attachment 0
    /// only; `colorOnly` masks every attachment after it (writeMask empty). `constants` are bool function constants
    /// by index (the fragment function is specialised when it is not empty).
    public func makeRenderPipeline(vertex: String, fragment: String, colorFormats: [MTLPixelFormat],
                                   sampleCount: Int, blending: Bool, constants: [Int: Bool],
                                   colorOnly: Bool) throws -> any MTLRenderPipelineState {
        let desc = MTL4RenderPipelineDescriptor()
        let vf = MTL4LibraryFunctionDescriptor()
        vf.name = vertex
        vf.library = library
        let ff = MTL4LibraryFunctionDescriptor()
        ff.name = fragment
        ff.library = library
        desc.vertexFunctionDescriptor = vf
        if constants.isEmpty {
            desc.fragmentFunctionDescriptor = ff
        } else {
            let values = MTLFunctionConstantValues()
            for (index, value) in constants {
                var v = value
                values.setConstantValue(&v, type: .bool, index: index)
            }
            let specialised = MTL4SpecializedFunctionDescriptor()
            specialised.functionDescriptor = ff
            specialised.constantValues = values
            desc.fragmentFunctionDescriptor = specialised
        }
        desc.rasterSampleCount = sampleCount
        Self.configure(desc.colorAttachments, formats: colorFormats, blending: blending, colorOnly: colorOnly)
        do {
            return try compiler.makeRenderPipelineState(descriptor: desc)
        } catch {
            throw Render3DError.pipeline(error.localizedDescription)
        }
    }

    /// A mesh-shader pipeline: `object` culls and launches `mesh` threadgroups whose outputs feed `fragment`
    /// (specialised by `constants` like `makeRenderPipeline`). Thread counts per object and mesh threadgroup are fixed.
    public func makeMeshRenderPipeline(object: String, mesh: String, fragment: String, colorFormats: [MTLPixelFormat],
                                       sampleCount: Int, objectThreads: Int, meshThreads: Int, payloadLength: Int,
                                       constants: [Int: Bool]) throws -> any MTLRenderPipelineState {
        let desc = MTL4MeshRenderPipelineDescriptor()
        func function(_ name: String) -> MTL4LibraryFunctionDescriptor {
            let f = MTL4LibraryFunctionDescriptor()
            f.name = name
            f.library = library
            return f
        }
        desc.objectFunctionDescriptor = function(object)
        desc.meshFunctionDescriptor = function(mesh)
        let values = MTLFunctionConstantValues()
        for (index, value) in constants {
            var v = value
            values.setConstantValue(&v, type: .bool, index: index)
        }
        let specialised = MTL4SpecializedFunctionDescriptor()
        specialised.functionDescriptor = function(fragment)
        specialised.constantValues = values
        desc.fragmentFunctionDescriptor = specialised
        desc.maxTotalThreadsPerObjectThreadgroup = objectThreads
        desc.maxTotalThreadsPerMeshThreadgroup = meshThreads
        desc.payloadMemoryLength = payloadLength
        desc.rasterSampleCount = sampleCount
        Self.configure(desc.colorAttachments, formats: colorFormats, blending: false, colorOnly: false)
        do {
            return try compiler.makeRenderPipelineState(descriptor: desc)
        } catch {
            throw Render3DError.pipeline("mesh pipeline: \(error.localizedDescription)")
        }
    }

    /// Colour formats, and premultiplied blending on attachment 0; `colorOnly` masks every attachment after it.
    private static func configure(_ attachments: MTL4RenderPipelineColorAttachmentDescriptorArray,
                                  formats: [MTLPixelFormat], blending: Bool, colorOnly: Bool) {
        for (i, format) in formats.enumerated() {
            let color = attachments[i]!
            color.pixelFormat = format
            if i > 0 && colorOnly { color.writeMask = [] }
        }
        if blending {
            // Premultiplied alpha: the shader already multiplied rgb by alpha.
            let color = attachments[0]!
            color.blendingState = .enabled
            color.sourceRGBBlendFactor = .one
            color.destinationRGBBlendFactor = .oneMinusSourceAlpha
            color.sourceAlphaBlendFactor = .one
            color.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        }
    }

    /// A depth-only render pipeline (a vertex function, no fragment function, no colour attachment) for shadow
    /// passes; the depth format comes from the render pass.
    public func makeDepthOnlyPipeline(vertex: String) throws -> any MTLRenderPipelineState {
        let desc = MTL4RenderPipelineDescriptor()
        let vf = MTL4LibraryFunctionDescriptor()
        vf.name = vertex
        vf.library = library
        desc.vertexFunctionDescriptor = vf
        desc.rasterSampleCount = 1
        do {
            return try compiler.makeRenderPipelineState(descriptor: desc)
        } catch {
            throw Render3DError.pipeline(error.localizedDescription)
        }
    }

    /// One sampler per distinct `SamplerDesc` (cached; supportArgumentBuffers = true, anisotropy 8 when mipmapped).
    public func sampler(_ desc: SamplerDesc) -> any MTLSamplerState {
        lock.lock()
        defer { lock.unlock() }
        if let s = samplers[desc] { return s }
        let d = MTLSamplerDescriptor()
        d.supportArgumentBuffers = true
        d.magFilter = desc.magFilter == .nearest ? .nearest : .linear
        d.minFilter = desc.minFilter == .nearest ? .nearest : .linear
        d.mipFilter = desc.mipmaps ? .linear : .notMipmapped
        d.maxAnisotropy = desc.mipmaps ? 8 : 1
        d.sAddressMode = Self.address(desc.wrapS)
        d.tAddressMode = Self.address(desc.wrapT)
        let s = device.makeSamplerState(descriptor: d) ?? fallbackSampler
        samplers[desc] = s
        return s
    }

    private static func address(_ wrap: SamplerDesc.Wrap) -> MTLSamplerAddressMode {
        switch wrap {
        case .repeating: return .repeat
        case .clampToEdge: return .clampToEdge
        case .mirroredRepeat: return .mirrorRepeat
        }
    }

    /// Adds allocations to `residency` and commits it (thread-safe).
    public func makeResident(_ allocations: [any MTLAllocation]) {
        lock.lock()
        defer { lock.unlock() }
        residency.addAllocations(allocations)
        residency.commit()
    }

    /// Removes allocations from `residency` and commits it (thread-safe).
    public func evict(_ allocations: [any MTLAllocation]) {
        lock.lock()
        defer { lock.unlock() }
        residency.removeAllocations(allocations)
        residency.commit()
    }
}
