import Foundation
import Metal
import MetalKit
import simd

/// A `Model3DAsset` on the GPU: one vertex and index buffer per primitive, a material uniform buffer per material,
/// and textures (colour textures as sRGB, data textures linear), all resident in `device.residency` until deinit.
public final class GPUModel: @unchecked Sendable {
    public let bounds: Bounds3D

    /// What a draw needs from one mesh primitive.
    struct Primitive {
        let vertexBuffer: any MTLBuffer
        let indexBuffer: any MTLBuffer
        let indexCount: Int
        let materialBuffer: any MTLBuffer
        let baseColorTexture: (any MTLTexture)?
        let sampler: any MTLSamplerState
        let alphaMode: AlphaMode
        let doubleSided: Bool
    }

    let primitives: [Primitive]
    private let device: RenderDevice
    private let allocations: [any MTLAllocation]

    public init(_ asset: Model3DAsset, device: RenderDevice) throws {
        self.device = device
        bounds = asset.bounds
        var allocations: [any MTLAllocation] = []

        // Textures, one per (image, colour or data) pair a material uses.
        struct ImageKey: Hashable { var image: Int; var srgb: Bool }
        var loaded: [ImageKey: any MTLTexture] = [:]
        let loader = MTKTextureLoader(device: device.device)
        func texture(_ info: TextureInfo?, srgb: Bool) throws -> (any MTLTexture)? {
            guard let info, asset.textures.indices.contains(info.texture) else { return nil }
            let imageIndex = asset.textures[info.texture].image
            guard asset.images.indices.contains(imageIndex) else { return nil }
            let key = ImageKey(image: imageIndex, srgb: srgb)
            if let t = loaded[key] { return t }
            let options: [MTKTextureLoader.Option: Any] = [
                .SRGB: srgb,
                .generateMipmaps: true,
                .textureStorageMode: NSNumber(value: MTLStorageMode.private.rawValue),
                .textureUsage: NSNumber(value: MTLTextureUsage.shaderRead.rawValue),
            ]
            do {
                let t = try loader.newTexture(data: asset.images[imageIndex].data, options: options)
                loaded[key] = t
                allocations.append(t)
                return t
            } catch {
                throw Render3DError.resource("image \(asset.images[imageIndex].name ?? String(imageIndex)): \(error.localizedDescription)")
            }
        }

        // Materials, with the glTF default last for primitives that name none.
        let materials = asset.materials + [PBRMaterial.gltfDefault]
        var materialBuffers: [any MTLBuffer] = []
        var baseTextures: [(any MTLTexture)?] = []
        for m in materials {
            // Load every texture the material uses so colour and data images get their right pixel format.
            let base = try texture(m.baseColorTexture, srgb: true)
            _ = try texture(m.emissiveTexture, srgb: true)
            _ = try texture(m.sheenColorTexture, srgb: true)
            _ = try texture(m.specularColorTexture, srgb: true)
            for info in [m.metallicRoughnessTexture, m.normalTexture, m.occlusionTexture, m.clearcoatTexture,
                         m.clearcoatRoughnessTexture, m.clearcoatNormalTexture, m.transmissionTexture,
                         m.thicknessTexture, m.sheenRoughnessTexture, m.specularTexture] {
                _ = try texture(info, srgb: false)
            }
            var u = MaterialUniforms(baseColorFactor: m.baseColorFactor, uvTransform0: SIMD4(1, 0, 0, 0),
                                     uvTransform1: SIMD4(0, 1, 0, 0), uvTransform2: SIMD4(0, 0, 1, 0),
                                     flags: 0, alphaCutoff: m.alphaCutoff)
            if base != nil, let info = m.baseColorTexture {
                u.flags |= MaterialUniforms.hasBaseColorTexture
                if info.texCoord == 1 { u.flags |= MaterialUniforms.baseColorUsesUV1 }
                if let t = info.transform {
                    let c = t.matrix
                    u.uvTransform0 = SIMD4(c.columns.0, 0)
                    u.uvTransform1 = SIMD4(c.columns.1, 0)
                    u.uvTransform2 = SIMD4(c.columns.2, 0)
                }
            }
            if m.alphaMode == .mask { u.flags |= MaterialUniforms.alphaMask }
            if m.alphaMode == .blend { u.flags |= MaterialUniforms.alphaBlend }
            if m.unlit { u.flags |= MaterialUniforms.unlit }
            guard let buffer = device.device.makeBuffer(bytes: &u, length: MemoryLayout<MaterialUniforms>.stride,
                                                        options: .storageModeShared) else {
                throw Render3DError.resource("material buffer")
            }
            allocations.append(buffer)
            materialBuffers.append(buffer)
            baseTextures.append(base)
        }

        // Geometry.
        var prims: [Primitive] = []
        for p in asset.primitives where !p.positions.isEmpty && p.indices.count >= 3 {
            let count = p.positions.count
            if let bad = p.indices.max(), Int(bad) >= count {
                throw Render3DError.resource("primitive \(p.name ?? "") has an index past its vertices")
            }
            var vertices = [GPUVertex]()
            vertices.reserveCapacity(count)
            for i in 0..<count {
                let n = i < p.normals.count ? p.normals[i] : SIMD3<Float>(0, 0, 1)
                let uv0 = p.uv0.flatMap { i < $0.count ? $0[i] : nil } ?? .zero
                let uv1 = p.uv1.flatMap { i < $0.count ? $0[i] : nil } ?? .zero
                let tangent = p.tangents.flatMap { i < $0.count ? $0[i] : nil } ?? SIMD4(0, 0, 0, 1)
                let color = p.colors.flatMap { i < $0.count ? $0[i] : nil } ?? SIMD4(1, 1, 1, 1)
                vertices.append(GPUVertex(position: SIMD4(p.positions[i], 1), normal: SIMD4(n, 0),
                                          uv: SIMD4(uv0.x, uv0.y, uv1.x, uv1.y), tangent: tangent, color: color))
            }
            guard let vb = device.device.makeBuffer(bytes: vertices,
                                                    length: vertices.count * MemoryLayout<GPUVertex>.stride,
                                                    options: .storageModeShared),
                  let ib = device.device.makeBuffer(bytes: p.indices, length: p.indices.count * 4,
                                                    options: .storageModeShared) else {
                throw Render3DError.resource("vertex or index buffer")
            }
            allocations.append(vb)
            allocations.append(ib)
            let mi = p.material.flatMap { materials.indices.contains($0) && $0 < asset.materials.count ? $0 : nil }
                ?? materials.count - 1
            let m = materials[mi]
            let samplerDesc = m.baseColorTexture.flatMap {
                asset.textures.indices.contains($0.texture) ? asset.textures[$0.texture].sampler : nil
            }
            prims.append(Primitive(vertexBuffer: vb, indexBuffer: ib, indexCount: p.indices.count,
                                   materialBuffer: materialBuffers[mi], baseColorTexture: baseTextures[mi],
                                   sampler: samplerDesc.map { device.sampler($0) } ?? device.fallbackSampler,
                                   alphaMode: m.alphaMode, doubleSided: m.doubleSided))
        }
        primitives = prims
        self.allocations = allocations
        device.makeResident(allocations)
    }

    deinit {
        device.evict(allocations)
    }
}
