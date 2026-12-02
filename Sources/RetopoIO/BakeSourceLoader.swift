import Foundation
import Render3D
import Retopo

extension BakeSource {
    /// A `.glb`/`.gltf` as a bake source: all primitives concatenated in world space (as GLTFLoader gives them), the
    /// first primitive's material (factors and decoded textures). Untextured or missing images → nil textures.
    /// UVs: GLTFLoader keeps glTF's convention (v down from the image's top, no flip), so they pass through unchanged.
    /// A stream (normals, uvs, tangents) comes through only when every primitive has it, else it is empty.
    public static func load(_ url: URL) throws -> BakeSource {
        let asset = try GLTFLoader.load(contentsOf: url)
        let m = asset.mesh
        var positions = [Float](); positions.reserveCapacity(m.positions.count * 3)
        for p in m.positions { positions.append(p.x); positions.append(p.y); positions.append(p.z) }
        let all = asset.primitives.map(\.attributes)
        let hasNormals = !all.isEmpty && all.allSatisfy { $0.contains(.normals) }
        let hasUVs = !all.isEmpty && all.allSatisfy { $0.contains(.uv0) }
        let hasTangents = !all.isEmpty && all.allSatisfy { $0.contains(.tangents) }
        var normals = [Float](), uvs = [Float](), tangents = [Float]()
        if hasNormals { normals.reserveCapacity(m.normals.count * 3); for v in m.normals { normals.append(v.x); normals.append(v.y); normals.append(v.z) } }
        if hasUVs { uvs.reserveCapacity(m.uv0.count * 2); for v in m.uv0 { uvs.append(v.x); uvs.append(v.y) } }
        if hasTangents { tangents.reserveCapacity(m.tangents.count * 4); for v in m.tangents { tangents.append(v.x); tangents.append(v.y); tangents.append(v.z); tangents.append(v.w) } }
        var source = BakeSource(positions: positions, normals: normals, uvs: uvs, tangents: tangents,
                                triangles: m.indices.map { Int32(bitPattern: $0) })

        guard let first = asset.primitives.first, first.material >= 0, Int(first.material) < asset.materials.count else {
            return source
        }
        let material = asset.materials[Int(first.material)]
        func decode(_ info: TextureInfo?, channels: Int) -> TextureImage? {
            guard let info, asset.textures.indices.contains(info.texture) else { return nil }
            let image = asset.textures[info.texture].image
            guard asset.images.indices.contains(image), !asset.images[image].data.isEmpty else { return nil }
            return PNGCodec.decode(asset.images[image].data, channels: channels)
        }
        source.baseColorFactor = material.baseColorFactor
        source.metallicFactor = material.metallicFactor
        source.roughnessFactor = material.roughnessFactor
        source.normalScale = material.normalScale
        source.baseColor = decode(material.baseColorTexture, channels: 4)
        source.metallicRoughness = decode(material.metallicRoughnessTexture, channels: 3)
        source.normalMap = decode(material.normalTexture, channels: 3)
        return source
    }
}
