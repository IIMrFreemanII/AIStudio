import Foundation
import Metal

/// The small textures and samplers the PBR shaders always need, made once per device: the fallbacks an absent
/// material texture points at (an unbound bindless slot is an error), and the environment sampler. A class only because
/// it owns GPU lifetimes.
final class PBRResources: @unchecked Sendable {
    /// RGBA 1: colour and mask inputs.
    let white: any MTLTexture
    /// (0.5, 0.5, 1): normal maps.
    let flatNormal: any MTLTexture
    /// Black, alpha 1: emissive.
    let black: any MTLTexture
    /// Trilinear, clamped: the specular cube, the BRDF LUT and the fallbacks.
    let environmentSampler: any MTLSamplerState
    /// The marker sphere (an icosphere), shared by every view of the device.
    let markerMesh: MarkerMesh

    private init(white: any MTLTexture, flatNormal: any MTLTexture, black: any MTLTexture,
                 sampler: any MTLSamplerState, markerMesh: MarkerMesh) {
        self.markerMesh = markerMesh
        self.white = white
        self.flatNormal = flatNormal
        self.black = black
        environmentSampler = sampler
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [ObjectIdentifier: PBRResources] = [:]

    static func shared(_ device: RenderDevice) throws -> PBRResources {
        lock.lock()
        defer { lock.unlock() }
        if let r = cache[ObjectIdentifier(device)] { return r }
        func texture(_ rgba: [UInt8], _ what: String) throws -> any MTLTexture {
            let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 1, height: 1,
                                                              mipmapped: false)
            td.usage = .shaderRead
            td.storageMode = .shared
            guard let t = device.device.makeTexture(descriptor: td) else {
                throw Render3DError.resource("\(what) texture")
            }
            var px = rgba
            t.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &px, bytesPerRow: 4)
            return t
        }
        let white = try texture([255, 255, 255, 255], "white")
        let flat = try texture([128, 128, 255, 255], "flat normal")
        let black = try texture([0, 0, 0, 255], "black")
        let sd = MTLSamplerDescriptor()
        sd.supportArgumentBuffers = true
        sd.minFilter = .linear
        sd.magFilter = .linear
        sd.mipFilter = .linear
        sd.sAddressMode = .clampToEdge
        sd.tAddressMode = .clampToEdge
        sd.rAddressMode = .clampToEdge
        guard let sampler = device.device.makeSamplerState(descriptor: sd) else {
            throw Render3DError.resource("environment sampler")
        }
        device.makeResident([white, flat, black])
        let r = PBRResources(white: white, flatNormal: flat, black: black, sampler: sampler,
                             markerMesh: try MarkerMesh(device: device))
        cache[ObjectIdentifier(device)] = r
        return r
    }

    /// The fallback for each material slot, in `MaterialSlot` order.
    func fallbackTexture(forSlot slot: Int) -> any MTLTexture {
        switch slot {
        case MaterialSlot.normal, MaterialSlot.clearcoatNormal: flatNormal
        case MaterialSlot.emissive: black
        default: white
        }
    }
}
