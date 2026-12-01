import Foundation
import Metal

/// Parameters of the LUT dispatch, 16 bytes. Mirrors `BRDFParams` in Shaders/Environment.metal.
struct BRDFParams {
    var size: UInt32
    var sampleCount: UInt32
    var pad0: UInt32 = 0
    var pad1: UInt32 = 0
}

/// The split-sum lookup table, made once per process: rgba16Float 128×128, x = N·V (0…1), y = perceptual roughness
/// (0…1), both at texel centres (so the shader samples it with uv = (N·V, roughness) directly). r = GGX scale A,
/// g = GGX bias B (single-scatter: specular ≈ F0·A + B; the shader adds Fdez-Agüera multi-scatter from them),
/// b = Charlie sheen directional albedo E(N·V, roughness) (for sheen energy compensation), a = 1.
public final class BRDFTables: @unchecked Sendable {
    public let lut: any MTLTexture

    static let size = 128
    static let sampleCount: UInt32 = 1024

    private init(lut: any MTLTexture) { self.lut = lut }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [ObjectIdentifier: BRDFTables] = [:]

    public static func shared(_ device: RenderDevice) throws -> BRDFTables {
        lock.lock()
        defer { lock.unlock() }
        if let t = cache[ObjectIdentifier(device)] { return t }
        let t = try bake(device)
        cache[ObjectIdentifier(device)] = t
        return t
    }

    static func bake(_ device: RenderDevice) throws -> BRDFTables {
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: size, height: size,
                                                            mipmapped: false)
        desc.usage = [.shaderRead, .shaderWrite]
        desc.storageMode = .shared
        guard let lut = device.device.makeTexture(descriptor: desc),
              let paramBuffer = device.device.makeBuffer(length: MemoryLayout<BRDFParams>.stride,
                                                         options: .storageModeShared) else {
            throw Render3DError.resource("BRDF table")
        }
        paramBuffer.contents().storeBytes(of: BRDFParams(size: UInt32(size), sampleCount: sampleCount),
                                          as: BRDFParams.self)
        let pipeline = try device.makeComputePipeline("integrateBRDF")
        let td = MTL4ArgumentTableDescriptor()
        td.maxBufferBindCount = 1
        td.maxTextureBindCount = 1
        let argumentTable: any MTL4ArgumentTable
        do { argumentTable = try device.device.makeArgumentTable(descriptor: td) } catch {
            throw Render3DError.resource("argument table: \(error.localizedDescription)")
        }
        device.makeResident([lut, paramBuffer])
        defer { device.evict([paramBuffer]) }
        try device.runCompute(argumentTable: argumentTable) { encoder in
            encoder.setComputePipelineState(pipeline)
            argumentTable.setTexture(lut.gpuResourceID, index: 0)
            argumentTable.setAddress(paramBuffer.gpuAddress, index: 0)
            encoder.dispatchThreads(threadsPerGrid: MTLSize(width: size, height: size, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
        }
        return BRDFTables(lut: lut)
    }
}
