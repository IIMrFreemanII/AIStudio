import Foundation
import Metal
import MetalKit
import simd

/// A `Model3DAsset` on the GPU, laid out like the asset: one buffer per stream (positions, attributes, indices), one
/// material table with bindless texture and sampler handles inside, one per-draw table, and a draw list sorted once
/// by (blend, double-sided, material). Everything stays resident in `device.residency` until deinit. A class only
/// because it owns those GPU lifetimes.
public final class GPUModel: @unchecked Sendable {
    public let bounds: Bounds3D

    let positions: any MTLBuffer
    let attributes: any MTLBuffer
    let indices: any MTLBuffer
    let indexByteCount: Int
    let materials: any MTLBuffer
    let draws: any MTLBuffer

    /// The draw list, struct of arrays, in draw order (the index is `base_instance` and the row in `draws`).
    struct DrawList {
        var firstIndex: [UInt32] = []
        var indexCount: [UInt32] = []
        var doubleSided: [Bool] = []
        /// Draws before this are opaque or mask; from it on they blend.
        var blendStart = 0
        var count: Int { firstIndex.count }
    }
    let drawList: DrawList

    private let device: RenderDevice
    /// Owns the textures (the material table only holds their handles).
    private let textures: [any MTLTexture]
    private let allocations: [any MTLAllocation]

    public init(_ asset: Model3DAsset, device: RenderDevice) throws {
        self.device = device
        bounds = asset.bounds
        let mesh = asset.mesh
        let vertexCount = mesh.positions.count

        // Validate once: every index lands inside the streams, every stream is as long as the positions.
        guard mesh.normals.count == vertexCount, mesh.tangents.count == vertexCount, mesh.uv0.count == vertexCount,
              mesh.uv1.count == vertexCount, mesh.colors.count == vertexCount else {
            throw Render3DError.resource("vertex streams differ in length")
        }
        var maxIndex: UInt32 = 0
        for i in mesh.indices where i > maxIndex { maxIndex = i }
        if !mesh.indices.isEmpty, Int(maxIndex) >= vertexCount {
            throw Render3DError.resource("an index points past the \(vertexCount) vertices")
        }

        // Textures: one per (image, colour or data) pair a material uses, decoded in one batch.
        // sRGB for base colour, emissive, sheen colour and specular colour; linear for the rest.
        let materialRows = asset.materials + [PBRMaterial.gltfDefault]
        let imageCount = asset.images.count
        var wanted = [Bool](repeating: false, count: imageCount * 2)   // image * 2 + (srgb ? 1 : 0)
        func want(_ info: TextureInfo?, srgb: Bool) {
            guard let info, asset.textures.indices.contains(info.texture) else { return }
            let image = asset.textures[info.texture].image
            if image >= 0 && image < imageCount { wanted[image * 2 + (srgb ? 1 : 0)] = true }
        }
        for m in materialRows {
            want(m.baseColorTexture, srgb: true)
            want(m.emissiveTexture, srgb: true)
            want(m.sheenColorTexture, srgb: true)
            want(m.specularColorTexture, srgb: true)
            for info in [m.metallicRoughnessTexture, m.normalTexture, m.occlusionTexture, m.clearcoatTexture,
                         m.clearcoatRoughnessTexture, m.clearcoatNormalTexture, m.transmissionTexture,
                         m.thicknessTexture, m.sheenRoughnessTexture, m.specularTexture] {
                want(info, srgb: false)
            }
        }
        var loaded = [(any MTLTexture)?](repeating: nil, count: imageCount * 2)
        var owned: [any MTLTexture] = []
        let loader = MTKTextureLoader(device: device.device)
        for slot in 0..<wanted.count where wanted[slot] {
            let image = slot / 2, srgb = slot % 2 == 1
            let options: [MTKTextureLoader.Option: Any] = [
                .SRGB: srgb,
                .generateMipmaps: true,
                .textureStorageMode: NSNumber(value: MTLStorageMode.private.rawValue),
                .textureUsage: NSNumber(value: MTLTextureUsage.shaderRead.rawValue),
            ]
            do {
                let t = try loader.newTexture(data: asset.images[image].data, options: options)
                loaded[slot] = t
                owned.append(t)
            } catch {
                throw Render3DError.resource("image \(asset.images[image].name ?? String(image)): \(error.localizedDescription)")
            }
        }

        // Material table, the glTF default last (for ranges whose material is -1).
        var rows = [MaterialGPU]()
        rows.reserveCapacity(materialRows.count)
        for m in materialRows {
            var row = MaterialGPU(baseColorFactor: m.baseColorFactor, uvTransform0: SIMD4(1, 0, 0, 0),
                                  uvTransform1: SIMD4(0, 1, 0, 0), uvTransform2: SIMD4(0, 0, 1, 0),
                                  baseColorTexture: device.fallbackTexture.gpuResourceID,
                                  baseColorSampler: device.fallbackSampler.gpuResourceID,
                                  flags: 0, alphaCutoff: m.alphaCutoff)
            if let info = m.baseColorTexture, asset.textures.indices.contains(info.texture) {
                let ref = asset.textures[info.texture]
                if ref.image >= 0 && ref.image < imageCount, let t = loaded[ref.image * 2 + 1] {
                    row.baseColorTexture = t.gpuResourceID
                    row.baseColorSampler = device.sampler(ref.sampler).gpuResourceID
                    row.flags |= MaterialGPU.hasBaseColorTexture
                    if info.texCoord == 1 { row.flags |= MaterialGPU.baseColorUsesUV1 }
                    if let t = info.transform {
                        let c = t.matrix
                        row.uvTransform0 = SIMD4(c.columns.0, 0)
                        row.uvTransform1 = SIMD4(c.columns.1, 0)
                        row.uvTransform2 = SIMD4(c.columns.2, 0)
                    }
                }
            }
            if m.alphaMode == .mask { row.flags |= MaterialGPU.alphaMask }
            if m.alphaMode == .blend { row.flags |= MaterialGPU.alphaBlend }
            if m.unlit { row.flags |= MaterialGPU.unlit }
            rows.append(row)
        }

        // Draw list: one draw per range with a triangle, sorted by (blend, double-sided, material).
        let defaultMaterial = asset.materials.count
        struct Keyed { var key: UInt64; var range: Int }
        let groups: [UInt64] = materialRows.map { ($0.alphaMode == .blend ? 2 : 0) + ($0.doubleSided ? 1 : 0) }
        var keyed = [Keyed]()
        keyed.reserveCapacity(asset.primitives.count)
        for (i, r) in asset.primitives.enumerated() where r.indexCount >= 3 {
            guard Int(r.firstIndex) + Int(r.indexCount) <= mesh.indices.count else {
                throw Render3DError.resource("primitive \(i) reaches past the index stream")
            }
            let mi = r.material >= 0 && Int(r.material) < defaultMaterial ? Int(r.material) : defaultMaterial
            keyed.append(Keyed(key: groups[mi] << 32 | UInt64(mi), range: i))
        }
        keyed.sort { $0.key != $1.key ? $0.key < $1.key : $0.range < $1.range }
        var list = DrawList()
        list.firstIndex.reserveCapacity(keyed.count)
        list.indexCount.reserveCapacity(keyed.count)
        list.doubleSided.reserveCapacity(keyed.count)
        var drawRows = [DrawGPU]()
        drawRows.reserveCapacity(keyed.count)
        var blendStart = keyed.count
        for (n, k) in keyed.enumerated() {
            let r = asset.primitives[k.range]
            list.firstIndex.append(r.firstIndex)
            list.indexCount.append(r.indexCount)
            list.doubleSided.append(k.key >> 32 & 1 == 1)
            drawRows.append(DrawGPU(material: UInt32(truncatingIfNeeded: k.key)))
            if k.key >> 33 & 1 == 1 && blendStart == keyed.count { blendStart = n }
        }
        list.blendStart = blendStart
        drawList = list

        // Vertex attributes packed in one pass over the streams.
        var packed = [VertexAttributes]()
        packed.reserveCapacity(vertexCount)
        for i in 0..<vertexCount {
            let c = mesh.colors[i]
            packed.append(VertexAttributes(tangent: mesh.tangents[i], normal: mesh.normals[i],
                                           color: Self.packUnorm8(c), uv0: mesh.uv0[i], uv1: mesh.uv1[i]))
        }

        // One buffer per stream.
        func buffer<T>(_ array: [T], _ what: String) throws -> any MTLBuffer {
            let length = array.count * MemoryLayout<T>.stride
            let b = array.withUnsafeBytes {
                device.device.makeBuffer(bytes: $0.baseAddress ?? UnsafeRawPointer(bitPattern: 16)!,
                                         length: max(length, 16), options: .storageModeShared)
            }
            guard let b else { throw Render3DError.resource("\(what) buffer") }
            return b
        }
        positions = try buffer(mesh.positions, "positions")
        attributes = try buffer(packed, "attributes")
        indices = try buffer(mesh.indices, "indices")
        indexByteCount = mesh.indices.count * 4
        materials = try buffer(rows, "materials")
        draws = try buffer(drawRows, "draws")

        textures = owned
        allocations = [positions, attributes, indices, materials, draws] + owned
        device.makeResident(allocations)
    }

    deinit {
        device.evict(allocations)
    }

    /// RGBA8 unorm, R in the low byte, components clamped to 0...1 and rounded.
    @inline(__always)
    static func packUnorm8(_ c: SIMD4<Float>) -> UInt32 {
        let v = (c.clamped(lowerBound: .zero, upperBound: SIMD4(repeating: 1)) * 255 + 0.5)
        return UInt32(v.x) | UInt32(v.y) << 8 | UInt32(v.z) << 16 | UInt32(v.w) << 24
    }
}
