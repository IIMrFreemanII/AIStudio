import Foundation
import simd

/// Turns a decoded glTF document into a `Model3DAsset`: walks the scene, bakes node transforms into the vertices and
/// converts materials, textures and images. One converter per load.
final class GLTFConverter {
    let doc: GLTFDocument
    let bin: Data?
    let baseURL: URL?
    var bufferCache: [Int: Data] = [:]
    /// glTF texture index -> index in the asset's `textures` (nil: the texture has no usable image).
    private var textureMap: [Int?] = []

    /// Extensions a file may list in `extensionsRequired`.
    private static let supportedExtensions: Set<String> = [
        "KHR_materials_emissive_strength", "KHR_materials_unlit", "KHR_materials_clearcoat",
        "KHR_materials_transmission", "KHR_materials_ior", "KHR_materials_volume", "KHR_materials_sheen",
        "KHR_materials_specular", "KHR_texture_transform", "KHR_mesh_quantization", "EXT_texture_webp",
    ]

    init(json: Data, bin: Data?, baseURL: URL?) throws {
        do {
            doc = try JSONDecoder().decode(GLTFDocument.self, from: json)
        } catch {
            throw GLTFError.invalid("the JSON is malformed (\(Self.describe(error)))")
        }
        self.bin = bin
        self.baseURL = baseURL
    }

    private static func describe(_ error: Error) -> String {
        if let e = error as? DecodingError {
            switch e {
            case .typeMismatch(_, let c), .valueNotFound(_, let c), .keyNotFound(_, let c), .dataCorrupted(let c):
                let path = c.codingPath.map { $0.intValue.map(String.init) ?? $0.stringValue }.joined(separator: "/")
                return path.isEmpty ? c.debugDescription : "\(path): \(c.debugDescription)"
            @unknown default: break
            }
        }
        return error.localizedDescription
    }

    func convert() throws -> Model3DAsset {
        guard let version = doc.asset?.version else { throw GLTFError.invalid("asset.version is missing") }
        guard version == "2" || version.hasPrefix("2.") else { throw GLTFError.unsupportedVersion(version) }
        for name in doc.extensionsRequired ?? [] where !Self.supportedExtensions.contains(name) {
            throw GLTFError.unsupportedExtension(name)
        }

        let (images, missing) = try loadImages()
        let textures = try buildTextures(imageCount: images.count, missing: missing)
        let materials = try (doc.materials ?? []).map(convertMaterial)

        let scene = try sceneInstances()
        var primitives: [DecodedPrimitive] = []
        var decoded: [String: DecodedPrimitive?] = [:]
        for instance in scene.instances {
            let mesh = (doc.meshes ?? [])[instance.mesh]
            for (pi, prim) in (mesh.primitives ?? []).enumerated() {
                let key = "\(instance.mesh)/\(pi)"
                let local: DecodedPrimitive?
                if let cached = decoded[key] {
                    local = cached
                } else {
                    local = try decodePrimitive(mesh: mesh, prim: prim, materialCount: materials.count)
                    decoded[key] = .some(local)
                }
                if let local { primitives.append(Self.bake(local, world: instance.world)) }
            }
        }

        let name = scene.name
            ?? scene.instances.lazy.compactMap { $0.nodeName }.first
            ?? (doc.meshes ?? []).lazy.compactMap { $0.name }.first
        var asset = Model3DAsset(materials: materials, textures: textures, images: images, name: name)
        for p in primitives {
            asset.appendPrimitive(positions: p.positions, normals: p.normals, tangents: p.tangents, uv0: p.uv0,
                                  uv1: p.uv1, colors: p.colors, indices: p.indices, material: p.material,
                                  name: p.name, quadPairs: p.quadPairs)
        }
        return asset
    }

    // MARK: scene graph

    private struct Instance {
        var mesh: Int
        var world: simd_float4x4
        var nodeName: String?
    }

    /// Every (mesh, world matrix) of the scene to draw, in node-tree order.
    private func sceneInstances() throws -> (instances: [Instance], name: String?) {
        let nodes = doc.nodes ?? []
        let meshes = doc.meshes ?? []
        var roots: [Int]
        var sceneName: String?
        if let scenes = doc.scenes, !scenes.isEmpty {
            let index = doc.scene ?? 0
            guard scenes.indices.contains(index) else { throw GLTFError.invalid("scene \(index) doesn't exist") }
            roots = scenes[index].nodes ?? []
            sceneName = scenes[index].name
        } else if !nodes.isEmpty {
            let children = Set(nodes.flatMap { $0.children ?? [] })
            roots = nodes.indices.filter { !children.contains($0) }
        } else {
            return (meshes.indices.map { Instance(mesh: $0, world: matrix_identity_float4x4, nodeName: nil) }, nil)
        }

        var instances: [Instance] = []
        var visited = Set<Int>()
        var stack = roots.reversed().map { ($0, matrix_identity_float4x4) }
        while let (index, parent) = stack.popLast() {
            guard nodes.indices.contains(index) else { throw GLTFError.invalid("node \(index) doesn't exist") }
            // A node reached twice (a cycle or a shared child) is only drawn once.
            guard visited.insert(index).inserted else { continue }
            let node = nodes[index]
            let world = parent * (try Self.localMatrix(node, index: index))
            if let m = node.mesh {
                guard meshes.indices.contains(m) else { throw GLTFError.invalid("node \(index) uses mesh \(m), which doesn't exist") }
                instances.append(Instance(mesh: m, world: world, nodeName: node.name))
            }
            for child in (node.children ?? []).reversed() { stack.append((child, world)) }
        }
        return (instances, sceneName)
    }

    private static func localMatrix(_ node: GLTFDocument.Node, index: Int) throws -> simd_float4x4 {
        if let m = node.matrix {
            guard m.count == 16 else { throw GLTFError.invalid("node \(index) has a matrix without 16 numbers") }
            return simd_float4x4(columns: (SIMD4(m[0], m[1], m[2], m[3]), SIMD4(m[4], m[5], m[6], m[7]),
                                           SIMD4(m[8], m[9], m[10], m[11]), SIMD4(m[12], m[13], m[14], m[15])))
        }
        func fixed(_ values: [Float]?, _ n: Int, _ name: String) throws -> [Float]? {
            guard let values else { return nil }
            guard values.count == n else { throw GLTFError.invalid("node \(index) has \(name) without \(n) numbers") }
            return values
        }
        let t = try fixed(node.translation, 3, "a translation")
        let r = try fixed(node.rotation, 4, "a rotation")
        let s = try fixed(node.scale, 3, "a scale")
        var matrix = matrix_identity_float4x4
        if let t { matrix.columns.3 = SIMD4(t[0], t[1], t[2], 1) }
        if let r {
            var q = simd_quatf(ix: r[0], iy: r[1], iz: r[2], r: r[3])
            let len = simd_length(q.vector)
            q = len > 0 && len.isFinite ? simd_quatf(vector: q.vector / len) : simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
            matrix = matrix * simd_float4x4(q)
        }
        if let s {
            matrix = matrix * simd_float4x4(diagonal: SIMD4(s[0], s[1], s[2], 1))
        }
        return matrix
    }

    /// One glTF primitive decoded and baked into local-to-world space, held until `convert` appends it to the asset.
    /// Indices are local (0..<positions.count).
    private struct DecodedPrimitive {
        var positions: [SIMD3<Float>]
        var normals: [SIMD3<Float>]
        var tangents: [SIMD4<Float>]?
        var uv0: [SIMD2<Float>]?
        var uv1: [SIMD2<Float>]?
        var colors: [SIMD4<Float>]?
        var indices: [UInt32]
        var material: Int?
        var name: String?
        /// The file marks the triangles as quad pairs (see `Model3DAsset.appendPrimitive`).
        var quadPairs = false
    }

    // MARK: baking

    private static func safeNormalize(_ v: SIMD3<Float>) -> SIMD3<Float> {
        let len = simd_length(v)
        return len > 0 && len.isFinite ? v / len : v
    }

    /// The primitive with `world` applied to positions, normals and tangents (and the winding flipped for mirroring).
    private static func bake(_ p: DecodedPrimitive, world: simd_float4x4) -> DecodedPrimitive {
        if world == matrix_identity_float4x4 { return p }
        var out = p
        let m3 = simd_float3x3(SIMD3(world.columns.0.x, world.columns.0.y, world.columns.0.z),
                               SIMD3(world.columns.1.x, world.columns.1.y, world.columns.1.z),
                               SIMD3(world.columns.2.x, world.columns.2.y, world.columns.2.z))
        let det = m3.determinant
        let normalMatrix = det.isFinite && det != 0 ? m3.inverse.transpose : m3
        out.positions = p.positions.map {
            let v = world * SIMD4($0, 1)
            return SIMD3(v.x, v.y, v.z)
        }
        out.normals = p.normals.map { safeNormalize(normalMatrix * $0) }
        out.tangents = p.tangents?.map {
            let t = safeNormalize(m3 * SIMD3($0.x, $0.y, $0.z))
            // A mirror flips the bitangent's side, so the handedness flips with it.
            return SIMD4(t.x, t.y, t.z, det < 0 ? -$0.w : $0.w)
        }
        if det < 0 {
            var i = 0
            while i + 2 < out.indices.count {
                out.indices.swapAt(i + 1, i + 2)
                i += 3
            }
        }
        return out
    }

    // MARK: primitives

    private func vec3(_ a: [Float]) -> [SIMD3<Float>] {
        (0..<(a.count / 3)).map { SIMD3(a[$0 * 3], a[$0 * 3 + 1], a[$0 * 3 + 2]) }
    }

    private func vec2(_ a: [Float]) -> [SIMD2<Float>] {
        (0..<(a.count / 2)).map { SIMD2(a[$0 * 2], a[$0 * 2 + 1]) }
    }

    private func vec4(_ a: [Float]) -> [SIMD4<Float>] {
        (0..<(a.count / 4)).map { SIMD4(a[$0 * 4], a[$0 * 4 + 1], a[$0 * 4 + 2], a[$0 * 4 + 3]) }
    }

    /// One glTF primitive in local space, as a triangle list. nil for points and lines and for primitives without POSITION.
    private func decodePrimitive(mesh: GLTFDocument.Mesh, prim: GLTFDocument.Primitive, materialCount: Int) throws -> DecodedPrimitive? {
        let mode = prim.mode ?? 4
        guard (0...6).contains(mode) else { throw GLTFError.invalid("a primitive has unknown mode \(mode)") }
        if mode < 4 { return nil }
        guard let attributes = prim.attributes, let positionIndex = attributes["POSITION"] else { return nil }

        let positions = vec3(try floats(positionIndex, allowed: ["VEC3"], what: "POSITION").values)
        let n = positions.count
        func attribute(_ name: String, _ allowed: [String]) throws -> (values: [Float], comps: Int)? {
            guard let i = attributes[name] else { return nil }
            let r = try floats(i, allowed: allowed, what: name)
            guard r.values.count / r.comps == n else {
                throw GLTFError.invalid("\(name) has \(r.values.count / r.comps) elements but POSITION has \(n)")
            }
            return r
        }
        let normals = try attribute("NORMAL", ["VEC3"]).map { vec3($0.values) }
        let tangents = try attribute("TANGENT", ["VEC4"]).map { vec4($0.values) }
        var uv0 = try attribute("TEXCOORD_0", ["VEC2"]).map { vec2($0.values) }
        var uv1 = try attribute("TEXCOORD_1", ["VEC2"]).map { vec2($0.values) }
        var colors = try attribute("COLOR_0", ["VEC3", "VEC4"]).map { r -> [SIMD4<Float>] in
            if r.comps == 4 { return vec4(r.values) }
            return vec3(r.values).map { SIMD4($0, 1) }
        }
        var tangentsOut = tangents

        var index: [UInt32]
        if let ii = prim.indices {
            index = try indices(ii)
            if let bad = index.first(where: { Int($0) >= n }) {
                throw GLTFError.invalid("an index (\(bad)) is past the last vertex (\(n))")
            }
        } else {
            index = (0..<UInt32(n)).map { $0 }
        }

        switch mode {
        case 5:
            var tris: [UInt32] = []
            if index.count >= 3 {
                tris.reserveCapacity((index.count - 2) * 3)
                for i in 0..<(index.count - 2) {
                    if i % 2 == 0 {
                        tris += [index[i], index[i + 1], index[i + 2]]
                    } else {
                        tris += [index[i + 1], index[i], index[i + 2]]
                    }
                }
            }
            index = tris
        case 6:
            var tris: [UInt32] = []
            if index.count >= 3 {
                tris.reserveCapacity((index.count - 2) * 3)
                for i in 0..<(index.count - 2) { tris += [index[i + 1], index[i + 2], index[0]] }
            }
            index = tris
        default:
            index.removeLast(index.count % 3)
        }
        guard !index.isEmpty else { return nil }

        if let m = prim.material, !(0..<materialCount).contains(m) {
            throw GLTFError.invalid("a primitive uses material \(m), which doesn't exist")
        }

        var outPositions = positions
        var outNormals: [SIMD3<Float>]
        if let normals {
            outNormals = normals
        } else {
            // No NORMAL: flat normals, so every triangle gets its own three vertices.
            outPositions = index.map { positions[Int($0)] }
            outNormals = []
            outNormals.reserveCapacity(index.count)
            var t = 0
            while t < index.count {
                let a = outPositions[t], b = outPositions[t + 1], c = outPositions[t + 2]
                let cross = simd_cross(b - a, c - a)
                let len = simd_length(cross)
                let normal = len > 0 && len.isFinite ? cross / len : SIMD3<Float>(0, 1, 0)
                outNormals += [normal, normal, normal]
                t += 3
            }
            tangentsOut = tangentsOut.map { src in index.map { src[Int($0)] } }
            uv0 = uv0.map { src in index.map { src[Int($0)] } }
            uv1 = uv1.map { src in index.map { src[Int($0)] } }
            colors = colors.map { src in index.map { src[Int($0)] } }
            index = (0..<UInt32(index.count)).map { $0 }
        }
        return DecodedPrimitive(positions: outPositions, normals: outNormals, tangents: tangentsOut, uv0: uv0, uv1: uv1,
                             colors: colors, indices: index, material: prim.material, name: mesh.name,
                             quadPairs: mode == 4 && prim.extras?.quadPairs == true)
    }

    // MARK: images and textures

    /// Every image, by its index in the file. An external image file that can't be found doesn't fail the load: it
    /// is left empty, listed in `missing`, and the textures that use it are dropped (the model shows untextured).
    private func loadImages() throws -> (images: [ImageSource], missing: Set<Int>) {
        var missing = Set<Int>()
        let images = try (doc.images ?? []).enumerated().map { i, image in
            var mime = image.mimeType
            let data: Data
            if let uri = image.uri {
                let loaded: (data: Data, mimeType: String?)
                do {
                    loaded = try loadURI(uri)
                } catch GLTFError.missingFile {
                    missing.insert(i)
                    return ImageSource(data: Data(), mimeType: nil, name: image.name)
                }
                data = loaded.data
                mime = mime ?? loaded.mimeType ?? Self.mimeType(forPath: uri)
            } else if let view = image.bufferView {
                data = try bufferViewBytes(view)
            } else {
                throw GLTFError.invalid("image \(i) has neither a uri nor a bufferView")
            }
            return ImageSource(data: data, mimeType: mime, name: image.name)
        }
        return (images, missing)
    }

    private static func mimeType(forPath path: String) -> String? {
        let clean = path.split(separator: "?").first.map(String.init) ?? path
        switch (clean as NSString).pathExtension.lowercased() {
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "webp": return "image/webp"
        default: return nil
        }
    }

    private func buildTextures(imageCount: Int, missing: Set<Int>) throws -> [TextureRef] {
        var result: [TextureRef] = []
        textureMap = []
        for (i, texture) in (doc.textures ?? []).enumerated() {
            guard let source = texture.source ?? texture.extensions?.EXT_texture_webp?.source else {
                textureMap.append(nil)
                continue
            }
            guard (0..<imageCount).contains(source) else {
                throw GLTFError.invalid("texture \(i) uses image \(source), which doesn't exist")
            }
            if missing.contains(source) {
                textureMap.append(nil)
                continue
            }
            var sampler = SamplerDesc()
            if let s = texture.sampler {
                guard let list = doc.samplers, list.indices.contains(s) else {
                    throw GLTFError.invalid("texture \(i) uses sampler \(s), which doesn't exist")
                }
                sampler = Self.samplerDesc(list[s])
            }
            textureMap.append(result.count)
            result.append(TextureRef(image: source, sampler: sampler))
        }
        return result
    }

    private static func samplerDesc(_ s: GLTFDocument.Sampler) -> SamplerDesc {
        var d = SamplerDesc()
        switch s.magFilter {
        case 9728?: d.magFilter = .nearest
        default: d.magFilter = .linear
        }
        switch s.minFilter {
        case 9728?: d.minFilter = .nearest; d.mipmaps = false
        case 9729?: d.minFilter = .linear; d.mipmaps = false
        case 9984?, 9986?: d.minFilter = .nearest; d.mipmaps = true
        default: d.minFilter = .linear; d.mipmaps = true
        }
        func wrap(_ w: Int?) -> SamplerDesc.Wrap {
            switch w {
            case 33071?: return .clampToEdge
            case 33648?: return .mirroredRepeat
            default: return .repeating
            }
        }
        d.wrapS = wrap(s.wrapS)
        d.wrapT = wrap(s.wrapT)
        return d
    }

    // MARK: materials

    private func textureInfo(_ t: GLTFDocument.TextureInfo?) throws -> TextureInfo? {
        guard let t, let index = t.index else { return nil }
        guard (0..<textureMap.count).contains(index) else {
            throw GLTFError.invalid("a material uses texture \(index), which doesn't exist")
        }
        guard let mapped = textureMap[index] else { return nil }
        var texCoord = t.texCoord ?? 0
        var transform: TextureTransform?
        if let x = t.extensions?.KHR_texture_transform {
            var tt = TextureTransform()
            if let o = x.offset, o.count == 2 { tt.offset = SIMD2(o[0], o[1]) }
            if let r = x.rotation { tt.rotation = r }
            if let s = x.scale, s.count == 2 { tt.scale = SIMD2(s[0], s[1]) }
            transform = tt
            if let override = x.texCoord { texCoord = override }
        }
        // The asset carries two UV sets; a texture on any other set can't be drawn.
        guard texCoord == 0 || texCoord == 1 else { return nil }
        return TextureInfo(texture: mapped, texCoord: texCoord, transform: transform)
    }

    private func color3(_ a: [Float]?, _ name: String) throws -> SIMD3<Float>? {
        guard let a else { return nil }
        guard a.count == 3 else { throw GLTFError.invalid("\(name) needs 3 numbers") }
        return SIMD3(a[0], a[1], a[2])
    }

    private func convertMaterial(_ m: GLTFDocument.Material) throws -> PBRMaterial {
        var r = PBRMaterial(name: m.name)
        if let pbr = m.pbrMetallicRoughness {
            if let c = pbr.baseColorFactor {
                guard c.count == 4 else { throw GLTFError.invalid("baseColorFactor needs 4 numbers") }
                r.baseColorFactor = SIMD4(c[0], c[1], c[2], c[3])
            }
            r.baseColorTexture = try textureInfo(pbr.baseColorTexture)
            r.metallicFactor = pbr.metallicFactor ?? 1
            r.roughnessFactor = pbr.roughnessFactor ?? 1
            r.metallicRoughnessTexture = try textureInfo(pbr.metallicRoughnessTexture)
        }
        r.normalTexture = try textureInfo(m.normalTexture)
        r.normalScale = m.normalTexture?.scale ?? 1
        r.occlusionTexture = try textureInfo(m.occlusionTexture)
        r.occlusionStrength = m.occlusionTexture?.strength ?? 1
        r.emissiveFactor = try color3(m.emissiveFactor, "emissiveFactor") ?? .zero
        r.emissiveTexture = try textureInfo(m.emissiveTexture)
        r.alphaMode = m.alphaMode.flatMap { AlphaMode(rawValue: $0) } ?? .opaque
        r.alphaCutoff = m.alphaCutoff ?? 0.5
        r.doubleSided = m.doubleSided ?? false

        guard let x = m.extensions else { return r }
        if let e = x.KHR_materials_emissive_strength { r.emissiveStrength = e.emissiveStrength ?? 1 }
        r.unlit = x.KHR_materials_unlit != nil
        if let c = x.KHR_materials_clearcoat {
            r.clearcoatFactor = c.clearcoatFactor ?? 0
            r.clearcoatTexture = try textureInfo(c.clearcoatTexture)
            r.clearcoatRoughnessFactor = c.clearcoatRoughnessFactor ?? 0
            r.clearcoatRoughnessTexture = try textureInfo(c.clearcoatRoughnessTexture)
            r.clearcoatNormalTexture = try textureInfo(c.clearcoatNormalTexture)
        }
        if let t = x.KHR_materials_transmission {
            r.transmissionFactor = t.transmissionFactor ?? 0
            r.transmissionTexture = try textureInfo(t.transmissionTexture)
        }
        if let i = x.KHR_materials_ior { r.ior = i.ior ?? 1.5 }
        if let v = x.KHR_materials_volume {
            r.thicknessFactor = v.thicknessFactor ?? 0
            r.thicknessTexture = try textureInfo(v.thicknessTexture)
            r.attenuationDistance = v.attenuationDistance
            r.attenuationColor = try color3(v.attenuationColor, "attenuationColor") ?? SIMD3(1, 1, 1)
        }
        if let s = x.KHR_materials_sheen {
            r.sheenColorFactor = try color3(s.sheenColorFactor, "sheenColorFactor") ?? .zero
            r.sheenColorTexture = try textureInfo(s.sheenColorTexture)
            r.sheenRoughnessFactor = s.sheenRoughnessFactor ?? 0
            r.sheenRoughnessTexture = try textureInfo(s.sheenRoughnessTexture)
        }
        if let s = x.KHR_materials_specular {
            r.specularFactor = s.specularFactor ?? 1
            r.specularTexture = try textureInfo(s.specularTexture)
            r.specularColorFactor = try color3(s.specularColorFactor, "specularColorFactor") ?? SIMD3(1, 1, 1)
            r.specularColorTexture = try textureInfo(s.specularColorTexture)
        }
        return r
    }
}
