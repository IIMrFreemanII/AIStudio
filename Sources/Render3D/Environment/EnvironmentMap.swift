import Foundation
import Metal
import simd

/// Parameters of one bake dispatch, 32 bytes. Mirrors `BakeParams` in Shaders/Environment.metal.
struct BakeParams {
    var faceSize: UInt32
    var sampleCount: UInt32
    var roughness: Float
    var sourceMaxLevel: Float
    var sourceTexelSolidAngle: Float
    var pad0: UInt32 = 0
    var pad1: UInt32 = 0
    var pad2: UInt32 = 0
}

extension RenderDevice {
    /// A compute pipeline for the kernel `name` in the shader library, built with the MTL4 compiler.
    func makeComputePipeline(_ name: String) throws -> any MTLComputePipelineState {
        let desc = MTL4ComputePipelineDescriptor()
        let fd = MTL4LibraryFunctionDescriptor()
        fd.name = name
        fd.library = library
        desc.computeFunctionDescriptor = fd
        do {
            return try compiler.makeComputePipelineState(descriptor: desc)
        } catch {
            throw Render3DError.pipeline("\(name): \(error.localizedDescription)")
        }
    }

    /// Runs `body` on one compute encoder in a fresh MTL4 command buffer and waits for the GPU (timeout 20 s).
    /// `argumentTable` is bound to the encoder first. Used by one-off bakes (never per frame).
    func runCompute(argumentTable: any MTL4ArgumentTable,
                    _ body: (any MTL4ComputeCommandEncoder) -> Void) throws {
        guard let allocator = device.makeCommandAllocator(), let commandBuffer = device.makeCommandBuffer(),
              let event = device.makeSharedEvent() else {
            throw Render3DError.resource("command allocator, buffer or event")
        }
        commandBuffer.beginCommandBuffer(allocator: allocator)
        commandBuffer.useResidencySet(residency)
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else {
            commandBuffer.endCommandBuffer()
            throw Render3DError.resource("compute encoder")
        }
        encoder.setArgumentTable(argumentTable)
        body(encoder)
        encoder.endEncoding()
        commandBuffer.endCommandBuffer()
        queue.commit([commandBuffer])
        queue.signalEvent(event, value: 1)
        guard event.wait(untilSignaledValue: 1, timeoutMS: 20_000) else { throw Render3DError.timeout }
    }
}

/// The bake kernels, built once per device.
private final class BakePipelines: @unchecked Sendable {
    let toCube: any MTLComputePipelineState
    let prefilter: any MTLComputePipelineState

    init(device: RenderDevice) throws {
        toCube = try device.makeComputePipeline("equirectToCube")
        prefilter = try device.makeComputePipeline("prefilterSpecular")
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [ObjectIdentifier: BakePipelines] = [:]

    static func shared(_ device: RenderDevice) throws -> BakePipelines {
        lock.lock()
        defer { lock.unlock() }
        if let p = cache[ObjectIdentifier(device)] { return p }
        let p = try BakePipelines(device: device)
        cache[ObjectIdentifier(device)] = p
        return p
    }
}

/// A baked image-based-lighting environment: a GGX-prefiltered specular cube and 9 spherical-harmonic coefficients
/// for diffuse. A class only because it owns GPU textures.
///
/// Directions: right-handed, y up (glTF's world). The source equirect has u = 0.5 + atan2(d.x, −d.z) / (2π) and
/// v = acos(d.y) / π (v = 0 is +Y, the top row), so the image centre looks down −Z. The cube uses Metal's standard
/// face orientation: sample it with the world direction.
public final class EnvironmentMap: @unchecked Sendable {
    public let name: String
    /// Prefiltered specular radiance, rgba16Float cube with 512-pixel faces from a 2K source (face = width / 4,
    /// clamped 64...1024). Mip i holds GGX roughness i / (specularMipCount − 1). Mip 0 is the sharp environment
    /// (also the viewer's background), the last mip has 8-pixel faces.
    public let specular: any MTLTexture
    public let specularMipCount: Int
    /// 9 L2 spherical-harmonic coefficients (rgb, w = 0) of the IRRADIANCE convolved with the clamped cosine and
    /// divided by π, so diffuse = albedo × Σ shᵢ·Yᵢ(n) (Ramamoorthi & Hanrahan; order: Y00, Y1-1, Y10, Y11, Y2-2,
    /// Y2-1, Y20, Y21, Y22 with the usual real-SH constants 0.282095, 0.488603, 1.092548, 0.315392, 0.546274).
    public let irradianceSH: [SIMD4<Float>]

    /// GGX samples per prefiltered texel.
    static let prefilterSamples: UInt32 = 256
    /// Face size of the last mip.
    static let lastMipFace = 8

    public init(image: HDRImage, name: String, device: RenderDevice) throws {
        guard image.width > 0, image.height > 0, image.pixels.count == image.width * image.height * 4 else {
            throw Render3DError.resource("environment \(name): bad image size")
        }
        self.name = name
        irradianceSH = Self.projectIrradiance(image)

        let face = min(max(image.width / 4, 64), 1024)
        var mips = 1
        while face >> mips >= Self.lastMipFace { mips += 1 }
        specularMipCount = mips

        // Equirect source with a full mip chain (shared so the pixels go in with `replace`).
        let srcDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: image.width,
                                                               height: image.height, mipmapped: true)
        srcDesc.usage = [.shaderRead, .shaderWrite, .renderTarget]
        srcDesc.storageMode = .shared
        let cubeDesc = MTLTextureDescriptor.textureCubeDescriptor(pixelFormat: .rgba16Float, size: face,
                                                                  mipmapped: mips > 1)
        cubeDesc.mipmapLevelCount = mips
        cubeDesc.usage = [.shaderRead, .shaderWrite, .pixelFormatView]
        cubeDesc.storageMode = .private
        guard let source = device.device.makeTexture(descriptor: srcDesc),
              let cube = device.device.makeTexture(descriptor: cubeDesc) else {
            throw Render3DError.resource("environment \(name): textures")
        }
        specular = cube
        image.pixels.withUnsafeBytes { bytes in
            source.replace(region: MTLRegionMake2D(0, 0, image.width, image.height), mipmapLevel: 0,
                           withBytes: bytes.baseAddress!, bytesPerRow: image.width * 8)
        }

        // One view per cube mip as a 6-slice 2D array (the kernels write faces as array slices).
        var views = [any MTLTexture]()
        views.reserveCapacity(mips)
        for m in 0..<mips {
            guard let v = cube.makeTextureView(pixelFormat: .rgba16Float, textureType: .type2DArray, levels: m..<m + 1,
                                               slices: 0..<6) else {
                throw Render3DError.resource("environment \(name): cube view")
            }
            views.append(v)
        }

        // One parameter table for every dispatch, one buffer.
        let stride = MemoryLayout<BakeParams>.stride
        guard let paramBuffer = device.device.makeBuffer(length: stride * mips, options: .storageModeShared) else {
            throw Render3DError.resource("environment \(name): parameters")
        }
        let sourceMaxLevel = Float(source.mipmapLevelCount - 1)
        let texelSolidAngle = 4 * Float.pi / Float(image.width * image.height)
        let table = paramBuffer.contents().bindMemory(to: BakeParams.self, capacity: mips)
        for m in 0..<mips {
            table[m] = BakeParams(faceSize: UInt32(face >> m), sampleCount: m == 0 ? 1 : Self.prefilterSamples,
                                  roughness: Float(m) / Float(max(mips - 1, 1)), sourceMaxLevel: sourceMaxLevel,
                                  sourceTexelSolidAngle: texelSolidAngle)
        }

        let pipelines = try BakePipelines.shared(device)
        let td = MTL4ArgumentTableDescriptor()
        td.maxBufferBindCount = 1
        td.maxTextureBindCount = 2
        let argumentTable: any MTL4ArgumentTable
        do { argumentTable = try device.device.makeArgumentTable(descriptor: td) } catch {
            throw Render3DError.resource("argument table: \(error.localizedDescription)")
        }

        let transient: [any MTLAllocation] = [source, paramBuffer]
        device.makeResident([cube] + transient)
        defer { device.evict(transient) }

        try device.runCompute(argumentTable: argumentTable) { encoder in
            // Mip chain of the source; every dispatch waits for it.
            encoder.generateMipmaps(texture: source)
            encoder.barrier(afterEncoderStages: .blit, beforeEncoderStages: .dispatch, visibilityOptions: .device)
            argumentTable.setTexture(source.gpuResourceID, index: 0)
            for m in 0..<mips {
                encoder.setComputePipelineState(m == 0 ? pipelines.toCube : pipelines.prefilter)
                argumentTable.setTexture(views[m].gpuResourceID, index: 1)
                argumentTable.setAddress(paramBuffer.gpuAddress + UInt64(m * stride), index: 0)
                let size = face >> m
                encoder.dispatchThreads(threadsPerGrid: MTLSize(width: size, height: size, depth: 6),
                                        threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
            }
        }
    }

    // MARK: Irradiance SH

    /// Projects the environment onto L2 spherical harmonics and applies the cosine lobe (π, 2π/3, π/4) over π.
    /// The image is box-downsampled to at most 256×128 as it is read (one pass), each pixel weighted by its solid
    /// angle sinθ·dθ·dφ.
    static func projectIrradiance(_ image: HDRImage) -> [SIMD4<Float>] {
        let outW = min(256, image.width), outH = min(128, image.height)
        var sums = [SIMD3<Float>](repeating: .zero, count: 9)
        var row = [SIMD3<Float>](repeating: .zero, count: outW)   // sums of the current output row
        var sinPhi = [Float](repeating: 0, count: outW), cosPhi = [Float](repeating: 0, count: outW)
        var xStart = [Int](repeating: 0, count: outW + 1)
        for x in 0..<outW {
            let phi = ((Float(x) + 0.5) / Float(outW) - 0.5) * 2 * .pi
            sinPhi[x] = sin(phi)
            cosPhi[x] = cos(phi)
        }
        for x in 0...outW { xStart[x] = x * image.width / outW }
        let dOmega = (Float.pi / Float(outH)) * (2 * Float.pi / Float(outW))
        image.pixels.withUnsafeBufferPointer { px in
            for oy in 0..<outH {
                let y0 = oy * image.height / outH, y1 = max((oy + 1) * image.height / outH, y0 + 1)
                for i in 0..<outW { row[i] = .zero }
                for y in y0..<y1 {
                    for ox in 0..<outW {
                        var acc = SIMD3<Float>.zero
                        var o = (y * image.width + xStart[ox]) * 4
                        for _ in xStart[ox]..<max(xStart[ox + 1], xStart[ox] + 1) {
                            acc += SIMD3(Float(px[o]), Float(px[o + 1]), Float(px[o + 2]))
                            o += 4
                        }
                        row[ox] += acc
                    }
                }
                let theta = (Float(oy) + 0.5) / Float(outH) * .pi
                let sinT = sin(theta), y = cos(theta)
                for ox in 0..<outW {
                    let texels = Float((y1 - y0) * max(xStart[ox + 1] - xStart[ox], 1))
                    let l = row[ox] * (dOmega * sinT / texels)
                    let x = sinT * sinPhi[ox], z = -sinT * cosPhi[ox]
                    sums[0] += l * 0.282095
                    sums[1] += l * (0.488603 * y)
                    sums[2] += l * (0.488603 * z)
                    sums[3] += l * (0.488603 * x)
                    sums[4] += l * (1.092548 * x * y)
                    sums[5] += l * (1.092548 * y * z)
                    sums[6] += l * (0.315392 * (3 * z * z - 1))
                    sums[7] += l * (1.092548 * x * z)
                    sums[8] += l * (0.546274 * (x * x - y * y))
                }
            }
        }
        // Cosine lobe A_l = π, 2π/3, π/4, then / π.
        let band: [Float] = [1, 2.0 / 3, 2.0 / 3, 2.0 / 3, 0.25, 0.25, 0.25, 0.25, 0.25]
        return (0..<9).map { SIMD4(sums[$0] * band[$0], 0) }
    }

    // MARK: Constructors

    /// The bundled environment, decoded and prefiltered once per process (cached; thread-safe).
    public static func bundled(_ env: BundledEnvironment, device: RenderDevice) throws -> EnvironmentMap {
        bundledLock.lock()
        defer { bundledLock.unlock() }
        let key = BundledKey(device: ObjectIdentifier(device), env: env)
        if let hit = bundledCache[key] { return hit }
        guard let url = env.url else { throw Render3DError.resource("environment file \(env.fileName) is missing") }
        let image: HDRImage
        do {
            image = try HDRDecoder.decode(Data(contentsOf: url, options: .mappedIfSafe))
        } catch let error as Render3DError {
            throw error
        } catch {
            throw Render3DError.resource("environment file \(env.fileName): \(error.localizedDescription)")
        }
        let map = try EnvironmentMap(image: image, name: env.rawValue, device: device)
        bundledCache[key] = map
        return map
    }

    private struct BundledKey: Hashable { var device: ObjectIdentifier; var env: BundledEnvironment }
    private static let bundledLock = NSLock()
    nonisolated(unsafe) private static var bundledCache: [BundledKey: EnvironmentMap] = [:]

    /// A constant environment of `radiance` everywhere (tests and the fallback while a real one loads): a 64×32
    /// source, so a 64-pixel-face cube with 4 mips.
    public static func uniform(_ radiance: SIMD3<Float>, device: RenderDevice) throws -> EnvironmentMap {
        let w = 64, h = 32
        var pixels = [Float16](repeating: 1, count: w * h * 4)
        let c = (Float16(radiance.x), Float16(radiance.y), Float16(radiance.z))
        for i in 0..<w * h {
            pixels[i * 4] = c.0
            pixels[i * 4 + 1] = c.1
            pixels[i * 4 + 2] = c.2
        }
        return try EnvironmentMap(image: HDRImage(width: w, height: h, pixels: pixels), name: "uniform",
                                  device: device)
    }
}
