import Foundation
import Testing
import simd
import Render3D

// MARK: builder

/// Assembles glTF files for the tests: a JSON dictionary plus one binary buffer, written as a GLB or as a .gltf
/// with the buffer embedded as a data: URI.
private struct GLTFBuilder {
    var root: [String: Any] = ["asset": ["version": "2.0"]]
    var bin = Data()

    static let trianglePositions: [Float] = [0, 0, 0, 1, 0, 0, 0, 1, 0]
    static let triangleNormals: [Float] = [0, 0, 1, 0, 0, 1, 0, 0, 1]

    @discardableResult
    mutating func append(_ key: String, _ item: [String: Any]) -> Int {
        var list = root[key] as? [[String: Any]] ?? []
        list.append(item)
        root[key] = list
        return list.count - 1
    }

    static func bytes<T>(_ values: [T]) -> Data {
        values.withUnsafeBytes { Data($0) }
    }

    mutating func view(_ data: Data, stride: Int? = nil) -> Int {
        while bin.count % 4 != 0 { bin.append(0) }
        var v: [String: Any] = ["buffer": 0, "byteOffset": bin.count, "byteLength": data.count]
        if let stride { v["byteStride"] = stride }
        bin.append(data)
        return append("bufferViews", v)
    }

    mutating func accessor(view: Int?, byteOffset: Int = 0, component: Int = 5126, count: Int, type: String,
                           normalized: Bool = false, extra: [String: Any] = [:]) -> Int {
        var a: [String: Any] = ["componentType": component, "count": count, "type": type]
        if let view { a["bufferView"] = view }
        if byteOffset != 0 { a["byteOffset"] = byteOffset }
        if normalized { a["normalized"] = true }
        a.merge(extra) { $1 }
        return append("accessors", a)
    }

    mutating func floats(_ values: [Float], type: String) -> Int {
        let comps = ["SCALAR": 1, "VEC2": 2, "VEC3": 3, "VEC4": 4][type]!
        return accessor(view: view(Self.bytes(values)), count: values.count / comps, type: type)
    }

    mutating func indices16(_ values: [UInt16]) -> Int {
        accessor(view: view(Self.bytes(values)), component: 5123, count: values.count, type: "SCALAR")
    }

    /// A primitive dictionary with the given attribute data; `indices` nil leaves it non-indexed.
    mutating func primitive(positions: [Float] = trianglePositions, normals: [Float]? = triangleNormals,
                            indices: [UInt16]? = [0, 1, 2], mode: Int? = nil, material: Int? = nil,
                            extra: [String: Int] = [:]) -> [String: Any] {
        var attributes: [String: Int] = ["POSITION": floats(positions, type: "VEC3")]
        if let normals { attributes["NORMAL"] = floats(normals, type: "VEC3") }
        attributes.merge(extra) { $1 }
        var p: [String: Any] = ["attributes": attributes]
        if let indices { p["indices"] = indices16(indices) }
        if let mode { p["mode"] = mode }
        if let material { p["material"] = material }
        return p
    }

    @discardableResult
    mutating func mesh(_ primitives: [[String: Any]], name: String? = nil) -> Int {
        var m: [String: Any] = ["primitives": primitives]
        if let name { m["name"] = name }
        return append("meshes", m)
    }

    private func json(_ object: [String: Any]) -> Data {
        try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    private static func le32(_ v: UInt32) -> Data {
        var x = v.littleEndian
        return Data(bytes: &x, count: 4)
    }

    func glb() -> Data {
        var r = root
        if !bin.isEmpty { r["buffers"] = [["byteLength": bin.count]] }
        var jsonData = json(r)
        while jsonData.count % 4 != 0 { jsonData.append(0x20) }
        var binData = bin
        while binData.count % 4 != 0 { binData.append(0) }
        var out = Data()
        let total = 12 + 8 + jsonData.count + (bin.isEmpty ? 0 : 8 + binData.count)
        out += Self.le32(0x4654_6C67) + Self.le32(2) + Self.le32(UInt32(total))
        out += Self.le32(UInt32(jsonData.count)) + Self.le32(0x4E4F_534A) + jsonData
        if !bin.isEmpty { out += Self.le32(UInt32(binData.count)) + Self.le32(0x004E_4942) + binData }
        return out
    }

    func gltf() -> Data {
        var r = root
        if !bin.isEmpty {
            r["buffers"] = [["byteLength": bin.count, "uri": "data:application/octet-stream;base64," + bin.base64EncodedString()]]
        }
        return json(r)
    }
}

private func close(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ tol: Float = 1e-5) -> Bool {
    simd_length(a - b) <= tol
}

private func expectInvalid(_ data: Data, sourceLocation: SourceLocation = #_sourceLocation) {
    do {
        _ = try GLTFLoader.load(glb: data)
        Issue.record("expected GLTFError.invalid, but the file loaded", sourceLocation: sourceLocation)
    } catch GLTFError.invalid {
    } catch {
        Issue.record("expected GLTFError.invalid, got \(error)", sourceLocation: sourceLocation)
    }
}

private let tri: [SIMD3<Float>] = [SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(0, 1, 0)]

// MARK: tests

@Suite struct GLTFLoaderTests {
    @Test func indexedTriangleUInt16() throws {
        var b = GLTFBuilder()
        b.mesh([b.primitive()])
        let asset = try GLTFLoader.load(glb: b.glb())
        #expect(asset.primitives.count == 1)
        let p = asset.primitiveCopy(0)
        #expect(p.positions == tri)
        #expect(try #require(p.normals) == [SIMD3<Float>](repeating: SIMD3(0, 0, 1), count: 3))
        #expect(p.indices == [0, 1, 2])
        #expect(p.tangents == nil && p.uv0 == nil && p.uv1 == nil && p.colors == nil && p.material == nil)
        #expect(asset.faceCount == 1 && asset.vertexCount == 3)
    }

    @Test func nonIndexedTriangle() throws {
        var b = GLTFBuilder()
        b.mesh([b.primitive(indices: nil)])
        let p = try GLTFLoader.load(glb: b.glb()).primitiveCopy(0)
        #expect(p.indices == [0, 1, 2])
        #expect(p.positions == tri)
    }

    @Test func interleavedWithByteStride() throws {
        // position (12) + normal (12) + uv (8) = 32 bytes per vertex.
        var data: [Float] = []
        let uvs: [Float] = [0, 0, 1, 0, 0, 1]
        for i in 0..<3 {
            data += Array(GLTFBuilder.trianglePositions[i * 3..<i * 3 + 3])
            data += [0, 0, 1]
            data += Array(uvs[i * 2..<i * 2 + 2])
        }
        var b = GLTFBuilder()
        let v = b.view(GLTFBuilder.bytes(data), stride: 32)
        let pos = b.accessor(view: v, count: 3, type: "VEC3")
        let nor = b.accessor(view: v, byteOffset: 12, count: 3, type: "VEC3")
        let uv = b.accessor(view: v, byteOffset: 24, count: 3, type: "VEC2")
        b.mesh([["attributes": ["POSITION": pos, "NORMAL": nor, "TEXCOORD_0": uv]]])
        let p = try GLTFLoader.load(glb: b.glb()).primitiveCopy(0)
        #expect(p.positions == tri)
        #expect(try #require(p.normals) == [SIMD3<Float>](repeating: SIMD3(0, 0, 1), count: 3))
        #expect(p.uv0 == [SIMD2(0, 0), SIMD2(1, 0), SIMD2(0, 1)])
    }

    @Test func normalizedIntegerAttributes() throws {
        var b = GLTFBuilder()
        // UV as normalized UInt8 (padded to 4 bytes per element), COLOR_0 VEC3 as normalized UInt8 likewise.
        let uvBytes: [UInt8] = [0, 255, 0, 0, 255, 0, 0, 0, 128, 128, 0, 0]
        let uv = b.accessor(view: b.view(GLTFBuilder.bytes(uvBytes), stride: 4), component: 5121, count: 3, type: "VEC2", normalized: true)
        let colorBytes: [UInt8] = [255, 0, 128, 0, 0, 255, 0, 0, 10, 20, 30, 0]
        let color = b.accessor(view: b.view(GLTFBuilder.bytes(colorBytes), stride: 4), component: 5121, count: 3, type: "VEC3", normalized: true)
        // TEXCOORD_1 as normalized Int8: -128 clamps to -1.
        let uv1Bytes: [Int8] = [-128, 127, 0, 0, 0, 0, 0, 0, 64, -64, 0, 0]
        let uv1 = b.accessor(view: b.view(GLTFBuilder.bytes(uv1Bytes), stride: 4), component: 5120, count: 3, type: "VEC2", normalized: true)
        b.mesh([b.primitive(extra: ["TEXCOORD_0": uv, "TEXCOORD_1": uv1, "COLOR_0": color])])
        let p = try GLTFLoader.load(glb: b.glb()).primitiveCopy(0)
        let uv0 = try #require(p.uv0)
        #expect(uv0[0] == SIMD2(0, 1) && uv0[1] == SIMD2(1, 0))
        #expect(abs(uv0[2].x - 128.0 / 255) < 1e-6)
        let c = try #require(p.colors)
        #expect(c[0] == SIMD4(1, 0, 128.0 / 255, 1))
        #expect(c[1] == SIMD4(0, 1, 0, 1))
        let u1 = try #require(p.uv1)
        #expect(u1[0] == SIMD2(-1, 1))
        #expect(abs(u1[2].x - 64.0 / 127) < 1e-6 && abs(u1[2].y + 64.0 / 127) < 1e-6)
    }

    @Test func colorVec4UInt16() throws {
        var b = GLTFBuilder()
        let values: [UInt16] = [65535, 0, 0, 32768, 0, 65535, 0, 65535, 0, 0, 65535, 0]
        let color = b.accessor(view: b.view(GLTFBuilder.bytes(values)), component: 5123, count: 3, type: "VEC4", normalized: true)
        b.mesh([b.primitive(extra: ["COLOR_0": color])])
        let c = try #require(GLTFLoader.load(glb: b.glb()).primitiveCopy(0).colors)
        #expect(c[0].x == 1 && abs(c[0].w - 32768.0 / 65535) < 1e-6)
        #expect(c[2] == SIMD4(0, 0, 1, 0))
    }

    @Test func nodeHierarchyBakesTransforms() throws {
        var b = GLTFBuilder()
        b.mesh([b.primitive()], name: "plain")
        b.mesh([b.primitive(normals: [1, 1, 0, 1, 1, 0, 1, 1, 0])], name: "skewed")
        let s = Float(0.5).squareRoot()
        // Root: translate (1,2,3), rotate 90 degrees about Z, scale 2. Child: a column-major matrix translating (0,0,5).
        b.append("nodes", ["translation": [1, 2, 3], "rotation": [0, 0, s, s], "scale": [2, 2, 2], "children": [1]])
        b.append("nodes", ["matrix": [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 5, 1], "mesh": 0])
        b.append("nodes", ["translation": [10, 0, 0], "scale": [1, 2, 1], "mesh": 1])
        b.append("scenes", ["nodes": [0, 2]])
        let asset = try GLTFLoader.load(glb: b.glb())
        #expect(asset.primitives.count == 2)

        let a = asset.primitiveCopy(0)
        #expect(close(a.positions[0], SIMD3(1, 2, 13)))
        #expect(close(a.positions[1], SIMD3(1, 4, 13)))
        #expect(close(a.positions[2], SIMD3(-1, 2, 13)))
        #expect(close(try #require(a.normals)[0], SIMD3(0, 0, 1)))
        #expect(a.indices == [0, 1, 2])

        // T * R * S order, and normals use the inverse transpose: (1,1,0) under scale (1,2,1) is (1,0.5,0).
        let c = asset.primitiveCopy(1)
        #expect(close(c.positions[1], SIMD3(11, 0, 0)))
        #expect(close(c.positions[2], SIMD3(10, 2, 0)))
        #expect(close(try #require(c.normals)[0], simd_normalize(SIMD3(1, 0.5, 0))))
        #expect(abs(simd_length(try #require(c.normals)[1]) - 1) < 1e-5)
    }

    @Test func tangentsAreTransformedAndKeepHandedness() throws {
        var b = GLTFBuilder()
        let tangents = b.floats([1, 0, 0, -1, 1, 0, 0, -1, 1, 0, 0, -1], type: "VEC4")
        b.mesh([b.primitive(extra: ["TANGENT": tangents])])
        b.append("nodes", ["scale": [3, 1, 1], "rotation": [0, 0, Float(0.5).squareRoot(), Float(0.5).squareRoot()], "mesh": 0])
        let t = try #require(GLTFLoader.load(glb: b.glb()).primitiveCopy(0).tangents)
        #expect(abs(t[0].x) < 1e-5 && abs(t[0].y - 1) < 1e-5 && t[0].w == -1)
    }

    @Test func mirroredNodeFlipsWinding() throws {
        var b = GLTFBuilder()
        b.mesh([b.primitive()])
        b.append("nodes", ["scale": [-1, 1, 1], "mesh": 0])
        let p = try GLTFLoader.load(glb: b.glb()).primitiveCopy(0)
        #expect(p.indices == [0, 2, 1])
        #expect(close(p.positions[1], SIMD3(-1, 0, 0)))
        // The face still points along +z, so it is still counter-clockwise from the front.
        let a = p.positions[Int(p.indices[0])], c = p.positions[Int(p.indices[1])], d = p.positions[Int(p.indices[2])]
        #expect(simd_cross(c - a, d - a).z > 0)
    }

    @Test func mirroredNodeFlipsTangentHandedness() throws {
        var b = GLTFBuilder()
        let tangents = b.floats([1, 0, 0, 1, 1, 0, 0, 1, 1, 0, 0, 1], type: "VEC4")
        b.mesh([b.primitive(extra: ["TANGENT": tangents])])
        b.append("nodes", ["scale": [-1, 1, 1], "mesh": 0])
        let t = try #require(GLTFLoader.load(glb: b.glb()).primitiveCopy(0).tangents)
        #expect(close(SIMD3(t[0].x, t[0].y, t[0].z), SIMD3(-1, 0, 0)) && t[0].w == -1)
    }

    @Test func missingNormalsGiveFlatNormalsAndUnweld() throws {
        var b = GLTFBuilder()
        let uv = b.floats([0, 0, 1, 0, 1, 1, 0, 1], type: "VEC2")
        let quad = b.primitive(positions: [0, 0, 0, 1, 0, 0, 1, 1, 0, 0, 1, 0], normals: nil,
                               indices: [0, 1, 2, 0, 2, 3], extra: ["TEXCOORD_0": uv])
        let degenerate = b.primitive(positions: [0, 0, 0, 1, 0, 0, 2, 0, 0], normals: nil, indices: nil)
        b.mesh([quad, degenerate])
        let asset = try GLTFLoader.load(glb: b.glb())
        let q = asset.primitiveCopy(0)
        #expect(q.positions.count == 6)
        #expect(q.indices == [0, 1, 2, 3, 4, 5])
        #expect(try #require(q.normals).allSatisfy { close($0, SIMD3(0, 0, 1)) })
        #expect(q.uv0 == [SIMD2(0, 0), SIMD2(1, 0), SIMD2(1, 1), SIMD2(0, 0), SIMD2(1, 1), SIMD2(0, 1)])
        #expect(q.tangents == nil)
        let d = asset.primitiveCopy(1)
        #expect(try #require(d.normals) == [SIMD3<Float>](repeating: SIMD3(0, 1, 0), count: 3))
    }

    @Test func triangleStripAndFanBecomeTriangleLists() throws {
        var b = GLTFBuilder()
        let five: [Float] = [0, 0, 0, 1, 0, 0, 0, 1, 0, 1, 1, 0, 0, 2, 0]
        let normals = [Float](repeating: 0, count: 15).enumerated().map { $0.offset % 3 == 2 ? Float(1) : 0 }
        let strip = b.primitive(positions: five, normals: normals, indices: nil, mode: 5)
        let fan = b.primitive(positions: five, normals: normals, indices: [0, 1, 2, 3, 4], mode: 6)
        let points = b.primitive(mode: 0)
        let lines = b.primitive(mode: 1)
        b.mesh([strip, fan, points, lines])
        let asset = try GLTFLoader.load(glb: b.glb())
        #expect(asset.primitives.count == 2)
        #expect(asset.primitiveCopy(0).indices == [0, 1, 2, 2, 1, 3, 2, 3, 4])
        #expect(asset.primitiveCopy(1).indices == [1, 2, 0, 2, 3, 0, 3, 4, 0])
    }

    @Test func sparseAccessors() throws {
        var b = GLTFBuilder()
        // Positions: no bufferView (zeros) with two sparse overrides.
        let positions = b.accessor(
            view: nil, count: 3, type: "VEC3",
            extra: ["sparse": ["count": 2,
                               "indices": ["bufferView": b.view(GLTFBuilder.bytes([UInt16(0), 2])), "componentType": 5123],
                               "values": ["bufferView": b.view(GLTFBuilder.bytes([Float](arrayLiteral: 1, 2, 3, 4, 5, 6)))]]])
        // Normals: a real base with one sparse override.
        let base = b.view(GLTFBuilder.bytes(GLTFBuilder.triangleNormals))
        let normals = b.accessor(
            view: base, count: 3, type: "VEC3",
            extra: ["sparse": ["count": 1,
                               "indices": ["bufferView": b.view(GLTFBuilder.bytes([UInt8(1)])), "componentType": 5121],
                               "values": ["bufferView": b.view(GLTFBuilder.bytes([Float](arrayLiteral: 0, 1, 0)))]]])
        b.mesh([["attributes": ["POSITION": positions, "NORMAL": normals], "indices": b.indices16([0, 1, 2])]])
        let p = try GLTFLoader.load(glb: b.glb()).primitiveCopy(0)
        #expect(p.positions == [SIMD3(1, 2, 3), SIMD3(0, 0, 0), SIMD3(4, 5, 6)])
        #expect(try #require(p.normals) == [SIMD3(0, 0, 1), SIMD3(0, 1, 0), SIMD3(0, 0, 1)])
    }

    @Test func materialWithEveryExtension() throws {
        var b = GLTFBuilder()
        let imageView = b.view(Data([1, 2, 3, 4, 5, 6, 7, 8]))
        b.append("images", ["bufferView": imageView, "mimeType": "image/png", "name": "first"])
        b.append("images", ["bufferView": imageView, "mimeType": "image/jpeg"])
        for i in 0..<14 { b.append("textures", ["source": i % 2]) }
        // Texture 14 only has a Basis Universal source, which can't be used.
        b.append("textures", ["extensions": ["KHR_texture_basisu": ["source": 0]]])

        func tex(_ i: Int, _ extra: [String: Any] = [:]) -> [String: Any] { ["index": i].merging(extra) { $1 } }
        let transform: [String: Any] = ["KHR_texture_transform": ["offset": [0.1, 0.2], "rotation": 0.5, "scale": [2, 3], "texCoord": 1]]
        b.append("materials", [
            "name": "everything",
            "pbrMetallicRoughness": [
                "baseColorFactor": [0.1, 0.2, 0.3, 0.4], "baseColorTexture": tex(0, ["texCoord": 1]),
                "metallicFactor": 0.5, "roughnessFactor": 0.25, "metallicRoughnessTexture": tex(1),
            ],
            "normalTexture": tex(2, ["scale": 0.7]),
            "occlusionTexture": tex(3, ["strength": 0.6]),
            "emissiveTexture": tex(4, ["extensions": transform]),
            "emissiveFactor": [0.5, 0.6, 0.7],
            "alphaMode": "MASK", "alphaCutoff": 0.3, "doubleSided": true,
            "extensions": [
                "KHR_materials_emissive_strength": ["emissiveStrength": 4.0],
                "KHR_materials_unlit": [String: Any](),
                "KHR_materials_clearcoat": [
                    "clearcoatFactor": 0.8, "clearcoatTexture": tex(5), "clearcoatRoughnessFactor": 0.15,
                    "clearcoatRoughnessTexture": tex(6), "clearcoatNormalTexture": tex(7),
                ],
                "KHR_materials_transmission": ["transmissionFactor": 0.9, "transmissionTexture": tex(8)],
                "KHR_materials_ior": ["ior": 1.33],
                "KHR_materials_volume": [
                    "thicknessFactor": 2.5, "thicknessTexture": tex(9), "attenuationDistance": 7.0,
                    "attenuationColor": [0.9, 0.5, 0.1],
                ],
                "KHR_materials_sheen": [
                    "sheenColorFactor": [0.2, 0.3, 0.4], "sheenColorTexture": tex(10),
                    "sheenRoughnessFactor": 0.35, "sheenRoughnessTexture": tex(11),
                ],
                "KHR_materials_specular": [
                    "specularFactor": 0.45, "specularTexture": tex(12),
                    "specularColorFactor": [0.8, 0.7, 0.6], "specularColorTexture": tex(13),
                ],
            ],
        ])
        b.append("materials", ["pbrMetallicRoughness": ["baseColorTexture": tex(14)]])
        b.append("materials", [String: Any]())
        b.mesh([b.primitive(material: 0)])
        b.root["extensionsUsed"] = ["VENDOR_unknown_thing"]
        b.root["extensionsRequired"] = [
            "KHR_materials_emissive_strength", "KHR_materials_unlit", "KHR_materials_clearcoat",
            "KHR_materials_transmission", "KHR_materials_ior", "KHR_materials_volume", "KHR_materials_sheen",
            "KHR_materials_specular", "KHR_texture_transform", "KHR_mesh_quantization", "EXT_texture_webp",
        ]
        let asset = try GLTFLoader.load(glb: b.glb())
        #expect(asset.images.count == 2)
        #expect(asset.images[0] == ImageSource(data: Data([1, 2, 3, 4, 5, 6, 7, 8]), mimeType: "image/png", name: "first"))
        #expect(asset.textures.count == 14)
        #expect(asset.textures[1].image == 1)
        #expect(asset.primitiveCopy(0).material == 0)

        let m = asset.materials[0]
        #expect(m.name == "everything")
        #expect(m.baseColorFactor == SIMD4(0.1, 0.2, 0.3, 0.4))
        #expect(m.baseColorTexture == TextureInfo(texture: 0, texCoord: 1))
        #expect(m.metallicFactor == 0.5 && m.roughnessFactor == 0.25)
        #expect(m.metallicRoughnessTexture == TextureInfo(texture: 1))
        #expect(m.normalTexture == TextureInfo(texture: 2) && m.normalScale == 0.7)
        #expect(m.occlusionTexture == TextureInfo(texture: 3) && m.occlusionStrength == 0.6)
        #expect(m.emissiveFactor == SIMD3(0.5, 0.6, 0.7))
        // KHR_texture_transform: values read, and its texCoord replaces the textureInfo's (0).
        let emissive = try #require(m.emissiveTexture)
        #expect(emissive.texture == 4 && emissive.texCoord == 1)
        #expect(emissive.transform == TextureTransform(offset: SIMD2(0.1, 0.2), rotation: 0.5, scale: SIMD2(2, 3)))
        #expect(m.alphaMode == .mask && m.alphaCutoff == 0.3 && m.doubleSided)
        #expect(m.emissiveStrength == 4 && m.unlit)
        #expect(m.clearcoatFactor == 0.8 && m.clearcoatTexture == TextureInfo(texture: 5))
        #expect(m.clearcoatRoughnessFactor == 0.15 && m.clearcoatRoughnessTexture == TextureInfo(texture: 6))
        #expect(m.clearcoatNormalTexture == TextureInfo(texture: 7))
        #expect(m.transmissionFactor == 0.9 && m.transmissionTexture == TextureInfo(texture: 8))
        #expect(m.ior == 1.33)
        #expect(m.thicknessFactor == 2.5 && m.thicknessTexture == TextureInfo(texture: 9))
        #expect(m.attenuationDistance == 7 && m.attenuationColor == SIMD3(0.9, 0.5, 0.1))
        #expect(m.sheenColorFactor == SIMD3(0.2, 0.3, 0.4) && m.sheenColorTexture == TextureInfo(texture: 10))
        #expect(m.sheenRoughnessFactor == 0.35 && m.sheenRoughnessTexture == TextureInfo(texture: 11))
        #expect(m.specularFactor == 0.45 && m.specularTexture == TextureInfo(texture: 12))
        #expect(m.specularColorFactor == SIMD3(0.8, 0.7, 0.6) && m.specularColorTexture == TextureInfo(texture: 13))

        // A texture with no usable image becomes nil; an empty material has the glTF defaults.
        #expect(asset.materials[1].baseColorTexture == nil)
        var defaults = PBRMaterial()
        defaults.name = nil
        #expect(asset.materials[2] == defaults)
        #expect(asset.materials[2].attenuationDistance == nil && asset.materials[2].ior == 1.5)
    }

    @Test func samplerMapping() throws {
        let cases: [([String: Any], SamplerDesc)] = [
            (["magFilter": 9728, "minFilter": 9728, "wrapS": 33071, "wrapT": 33648],
             SamplerDesc(magFilter: .nearest, minFilter: .nearest, mipmaps: false, wrapS: .clampToEdge, wrapT: .mirroredRepeat)),
            (["magFilter": 9729, "minFilter": 9987, "wrapS": 10497],
             SamplerDesc(magFilter: .linear, minFilter: .linear, mipmaps: true)),
            (["minFilter": 9984], SamplerDesc(magFilter: .linear, minFilter: .nearest, mipmaps: true)),
            (["minFilter": 9985], SamplerDesc(magFilter: .linear, minFilter: .linear, mipmaps: true)),
            (["minFilter": 9986], SamplerDesc(magFilter: .linear, minFilter: .nearest, mipmaps: true)),
            (["minFilter": 9729], SamplerDesc(magFilter: .linear, minFilter: .linear, mipmaps: false)),
            (["magFilter": 9728], SamplerDesc(magFilter: .nearest, minFilter: .linear, mipmaps: true)),
            ([:], SamplerDesc()),
        ]
        var b = GLTFBuilder()
        b.append("images", ["bufferView": b.view(Data([1, 2, 3, 4])), "mimeType": "image/png"])
        for (sampler, _) in cases {
            let s = b.append("samplers", sampler)
            b.append("textures", ["source": 0, "sampler": s])
        }
        b.append("textures", ["source": 0])
        let asset = try GLTFLoader.load(glb: b.glb())
        #expect(asset.textures.count == cases.count + 1)
        for (i, c) in cases.enumerated() { #expect(asset.textures[i].sampler == c.1, "sampler case \(i)") }
        #expect(asset.textures[cases.count].sampler == SamplerDesc())
    }

    @Test func webpTextureSource() throws {
        var b = GLTFBuilder()
        b.append("images", ["bufferView": b.view(Data([1, 2, 3, 4])), "mimeType": "image/webp"])
        b.append("textures", ["extensions": ["EXT_texture_webp": ["source": 0]]])
        let asset = try GLTFLoader.load(glb: b.glb())
        #expect(asset.textures == [TextureRef(image: 0)])
    }

    @Test func gltfWithDataURIs() throws {
        var b = GLTFBuilder()
        b.append("images", ["uri": "data:image/png;base64," + Data([9, 8, 7]).base64EncodedString()])
        b.append("images", ["uri": "data:;base64," + Data([6, 5]).base64EncodedString()])
        b.mesh([b.primitive(indices: [0, 1, 2])], name: "tri")
        let asset = try GLTFLoader.load(gltfJSON: b.gltf(), baseURL: nil)
        #expect(asset.primitiveCopy(0).positions == tri)
        #expect(asset.images[0].data == Data([9, 8, 7]) && asset.images[0].mimeType == "image/png")
        #expect(asset.images[1].data == Data([6, 5]) && asset.images[1].mimeType == nil)
        #expect(asset.name == "tri")
    }

    @Test func externalFilesAreResolvedAndPercentDecoded() throws {
        var b = GLTFBuilder()
        b.mesh([b.primitive()])
        var json = b.root
        json["buffers"] = [["byteLength": b.bin.count, "uri": "my%20data.bin"]]
        json["images"] = [["uri": "tex%20one.PNG"], ["uri": "photo.jpeg"]]
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("gltf-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try b.bin.write(to: dir.appendingPathComponent("my data.bin"))
        try Data([1, 1]).write(to: dir.appendingPathComponent("tex one.PNG"))
        try Data([2, 2]).write(to: dir.appendingPathComponent("photo.jpeg"))
        let file = dir.appendingPathComponent("scene.gltf")
        try JSONSerialization.data(withJSONObject: json).write(to: file)

        let asset = try GLTFLoader.load(contentsOf: file)
        #expect(asset.primitiveCopy(0).positions == tri)
        #expect(asset.images[0] == ImageSource(data: Data([1, 1]), mimeType: "image/png", name: nil))
        #expect(asset.images[1].mimeType == "image/jpeg")

        // Without a base URL, or with the files gone, the loader says which buffer is missing.
        #expect(throws: GLTFError.missingFile("my data.bin")) { try GLTFLoader.load(gltfJSON: JSONSerialization.data(withJSONObject: json), baseURL: dir.appendingPathComponent("nowhere")) }
        #expect(throws: GLTFError.missingFile("my%20data.bin")) { try GLTFLoader.load(gltfJSON: JSONSerialization.data(withJSONObject: json), baseURL: nil) }
    }

    @Test func aMissingImageDropsItsTexturesButLoads() throws {
        var b = GLTFBuilder()
        b.mesh([b.primitive(indices: [0, 1, 2])])
        var json = b.root
        json["buffers"] = [["byteLength": b.bin.count, "uri": "data:application/octet-stream;base64," + b.bin.base64EncodedString()]]
        json["images"] = [["uri": "gone.png"], ["uri": "data:image/png;base64," + Data([1]).base64EncodedString()]]
        json["textures"] = [["source": 0], ["source": 1]]
        json["materials"] = [["pbrMetallicRoughness": ["baseColorTexture": ["index": 0],
                                                       "metallicRoughnessTexture": ["index": 1]]]]
        let asset = try GLTFLoader.load(gltfJSON: JSONSerialization.data(withJSONObject: json),
                                        baseURL: FileManager.default.temporaryDirectory)
        #expect(asset.images[0].data.isEmpty && asset.images[1].data == Data([1]))
        #expect(asset.textures == [TextureRef(image: 1)])
        #expect(asset.materials[0].baseColorTexture == nil)
        #expect(asset.materials[0].metallicRoughnessTexture == TextureInfo(texture: 0))
    }

    @Test func glbIsRecognisedByMagicNotExtension() throws {
        var b = GLTFBuilder()
        b.mesh([b.primitive()])
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("model-\(UUID().uuidString).dat")
        try b.glb().write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(try GLTFLoader.load(contentsOf: url).primitives.count == 1)
        #expect(throws: GLTFError.missingFile("nonexistent.glb")) { try GLTFLoader.load(contentsOf: url.deletingLastPathComponent().appendingPathComponent("nonexistent.glb")) }
    }

    @Test func sceneSelectionAndNames() throws {
        var b = GLTFBuilder()
        b.mesh([b.primitive()], name: "mesh name")
        b.append("nodes", ["mesh": 0, "name": "node a"])
        b.append("nodes", ["mesh": 0, "name": "node b", "translation": [5, 0, 0]])
        b.append("scenes", ["name": "first", "nodes": [0]])
        b.append("scenes", ["name": "second", "nodes": [1]])
        b.root["scene"] = 1
        let asset = try GLTFLoader.load(glb: b.glb())
        #expect(asset.name == "second")
        #expect(asset.primitives.count == 1)
        #expect(close(asset.primitiveCopy(0).positions[0], SIMD3(5, 0, 0)))

        // No scene: the node's name, then the mesh's.
        b.root["scenes"] = nil
        b.root["scene"] = nil
        #expect(try GLTFLoader.load(glb: b.glb()).name == "node a")
        #expect(try GLTFLoader.load(glb: b.glb()).primitives.count == 2)
        b.root["nodes"] = nil
        #expect(try GLTFLoader.load(glb: b.glb()).name == "mesh name")
    }

    @Test func rootsAreNodesWithoutAParent() throws {
        var b = GLTFBuilder()
        b.mesh([b.primitive()])
        b.append("nodes", ["children": [1], "translation": [0, 0, 1]])
        b.append("nodes", ["mesh": 0])
        let asset = try GLTFLoader.load(glb: b.glb())
        #expect(asset.primitives.count == 1)
        #expect(close(asset.primitiveCopy(0).positions[0], SIMD3(0, 0, 1)))
    }

    @Test func requiredDracoThrows() {
        var b = GLTFBuilder()
        b.mesh([b.primitive()])
        b.root["extensionsRequired"] = ["KHR_draco_mesh_compression"]
        #expect(throws: GLTFError.unsupportedExtension("KHR_draco_mesh_compression")) { try GLTFLoader.load(glb: b.glb()) }
        b.root["extensionsRequired"] = ["EXT_meshopt_compression"]
        #expect(throws: GLTFError.unsupportedExtension("EXT_meshopt_compression")) { try GLTFLoader.load(glb: b.glb()) }
    }

    @Test func containerAndVersionErrors() {
        #expect(throws: GLTFError.notGLB) { try GLTFLoader.load(glb: Data("not a glb at all, just text".utf8)) }
        #expect(throws: GLTFError.notGLB) { try GLTFLoader.load(glb: Data()) }
        var b = GLTFBuilder()
        b.mesh([b.primitive()])
        let good = b.glb()
        #expect(throws: GLTFError.notGLB) { try GLTFLoader.load(glb: good.prefix(good.count - 20)) }
        var wrongMagic = good
        wrongMagic[0] = 0x58
        #expect(throws: GLTFError.notGLB) { try GLTFLoader.load(glb: wrongMagic) }
        b.root["asset"] = ["version": "1.0"]
        #expect(throws: GLTFError.unsupportedVersion("1.0")) { try GLTFLoader.load(glb: b.glb()) }
        #expect(GLTFError.notGLB.errorDescription?.isEmpty == false)
        #expect(GLTFError.invalid("x").errorDescription?.contains("x") == true)
    }

    @Test func outOfRangeDataThrowsInvalid() {
        // Accessor count larger than its bufferView.
        var b = GLTFBuilder()
        let v = b.view(GLTFBuilder.bytes(GLTFBuilder.trianglePositions))
        let pos = b.accessor(view: v, count: 4, type: "VEC3")
        b.mesh([["attributes": ["POSITION": pos]]])
        expectInvalid(b.glb())

        // Accessor offset past the end.
        b = GLTFBuilder()
        let v2 = b.view(GLTFBuilder.bytes(GLTFBuilder.trianglePositions))
        b.mesh([["attributes": ["POSITION": b.accessor(view: v2, byteOffset: 8, count: 3, type: "VEC3")]]])
        expectInvalid(b.glb())

        // bufferView past its buffer, accessor naming a missing bufferView, a missing accessor.
        b = GLTFBuilder()
        _ = b.view(Data(count: 8))
        b.root["bufferViews"] = [["buffer": 0, "byteOffset": 0, "byteLength": 1000]]
        b.mesh([["attributes": ["POSITION": b.accessor(view: 0, count: 3, type: "VEC3")]]])
        expectInvalid(b.glb())
        b = GLTFBuilder()
        b.mesh([["attributes": ["POSITION": b.accessor(view: 9, count: 3, type: "VEC3")]]])
        expectInvalid(b.glb())
        b = GLTFBuilder()
        b.mesh([["attributes": ["POSITION": 5]]])
        expectInvalid(b.glb())

        // An index past the last vertex, a node pointing at a missing mesh, a stride smaller than the element.
        b = GLTFBuilder()
        b.mesh([b.primitive(indices: [0, 1, 7])])
        expectInvalid(b.glb())
        b = GLTFBuilder()
        b.append("nodes", ["mesh": 3])
        expectInvalid(b.glb())
        b = GLTFBuilder()
        let sv = b.view(Data(count: 64), stride: 4)
        b.mesh([["attributes": ["POSITION": b.accessor(view: sv, count: 3, type: "VEC3")]]])
        expectInvalid(b.glb())

        // A sparse index past the accessor's count, malformed JSON.
        b = GLTFBuilder()
        let positions = b.accessor(
            view: nil, count: 3, type: "VEC3",
            extra: ["sparse": ["count": 1,
                               "indices": ["bufferView": b.view(GLTFBuilder.bytes([UInt8(9)])), "componentType": 5121],
                               "values": ["bufferView": b.view(GLTFBuilder.bytes([Float](arrayLiteral: 1, 2, 3)))]]])
        b.mesh([["attributes": ["POSITION": positions]]])
        expectInvalid(b.glb())
        #expect(throws: GLTFError.self) { try GLTFLoader.load(gltfJSON: Data("{ nope".utf8), baseURL: nil) }
    }

    @Test func cubeFixture() throws {
        let url = try #require(Bundle.module.url(forResource: "cube", withExtension: "glb", subdirectory: "Fixtures"))
        let asset = try GLTFLoader.load(contentsOf: url)
        #expect(asset.primitives.count == 1)
        let p = asset.primitiveCopy(0)
        #expect(p.positions.count == 24)
        #expect(p.indices.count == 36 && asset.faceCount == 12)
        #expect(try #require(p.normals).count == 24 && p.uv0?.count == 24)
        #expect(p.tangents == nil)
        #expect(try #require(p.normals).allSatisfy { abs(simd_length($0) - 1) < 1e-4 })
        #expect(p.indices.allSatisfy { $0 < 24 })

        let m = asset.materials[try #require(p.material)]
        #expect(m.baseColorFactor == SIMD4(1, 1, 1, 1))
        #expect(m.metallicFactor == 1 && m.roughnessFactor == 1)
        #expect(m.baseColorTexture != nil && m.metallicRoughnessTexture != nil)
        #expect(asset.images.count == 2)
        #expect(asset.images.allSatisfy { $0.mimeType == "image/jpeg" && $0.data.count > 100 })

        let bounds = asset.bounds
        #expect(close(bounds.size, SIMD3(1, 1, 1)))
        #expect(close(bounds.center, .zero))
        #expect(asset.name == "cube")
    }

    @Test func streamsAreSharedAndIndicesAbsolute() {
        var asset = Model3DAsset()
        asset.appendPrimitive(positions: tri, indices: [0, 1, 2])
        asset.appendPrimitive(positions: [SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(1, 1, 0), SIMD3(0, 1, 0)],
                              indices: [0, 1, 2, 0, 2, 3])
        #expect(asset.mesh.positions.count == 7)
        #expect(asset.primitives[1].firstVertex == 3)
        #expect(asset.mesh.indices.suffix(6).allSatisfy { $0 >= 3 })
        #expect(asset.primitiveCopy(1).indices == [0, 1, 2, 0, 2, 3])
    }
}

/// AIStudio's quad-pair marker (`extras.quadPairs` on a primitive, from the server's quad remesh).
extension GLTFLoaderTests {
    private static let squarePositions: [Float] = [0, 0, 0, 1, 0, 0, 1, 1, 0, 0, 1, 0]
    private static let squareNormals: [Float] = [0, 0, 1, 0, 0, 1, 0, 0, 1, 0, 0, 1]

    @Test func quadPairsMarkerRotatesTheSecondTriangle() throws {
        var b = GLTFBuilder()
        var p = b.primitive(positions: Self.squarePositions, normals: Self.squareNormals, indices: [0, 1, 2, 0, 2, 3])
        p["extras"] = ["quadPairs": true, "other": "kept out"]
        b.mesh([p])
        let asset = try GLTFLoader.load(glb: b.glb())
        #expect(asset.primitives[0].quadPairs)
        // (0,1,2) keeps its order (1 is off the diagonal 0–2); (0,2,3) becomes (2,3,0) so 3 is corner 1.
        #expect(asset.primitiveCopy(0).indices == [0, 1, 2, 2, 3, 0])
    }

    @Test func quadPairsNeedsTheMarkerAndRealPairs() throws {
        var b = GLTFBuilder()
        var odd = b.primitive(positions: Self.squarePositions, normals: Self.squareNormals, indices: [0, 1, 2, 0, 2, 3])
        odd["extras"] = "not an object"   // any JSON: never fails the load
        var notPairs = b.primitive(positions: Self.squarePositions, normals: Self.squareNormals,
                                   indices: [0, 1, 2, 0, 1, 2])
        notPairs["extras"] = ["quadPairs": true]
        b.mesh([odd, notPairs])
        let asset = try GLTFLoader.load(glb: b.glb())
        #expect(!asset.primitives[0].quadPairs && !asset.primitives[1].quadPairs)
        #expect(asset.primitiveCopy(0).indices == [0, 1, 2, 0, 2, 3])
        // Without normals the loader gives each triangle its own vertices: pairs still match by position.
        var flat = GLTFBuilder()
        var q = flat.primitive(positions: Self.squarePositions, normals: nil, indices: [0, 1, 2, 0, 2, 3])
        q["extras"] = ["quadPairs": true]
        flat.mesh([q])
        #expect(try GLTFLoader.load(glb: flat.glb()).primitives[0].quadPairs)
    }
}
