import Foundation
import Testing
@testable import MLXDiffusionCore

@Suite struct Model3DOBJTests {
    /// 1x1 PNG.
    private static let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==")!

    /// A square of two triangles (0,1,2) and (0,2,3), with UVs, one material with the PNG as base colour and normal map.
    private static func glb(quadPairs: Bool) throws -> Data {
        var bin = Data()
        func f(_ v: [Float]) { for x in v { withUnsafeBytes(of: x.bitPattern.littleEndian) { bin.append(contentsOf: $0) } } }
        f([0, 0, 0, 1, 0, 0, 1, 1, 0, 0, 1, 0])          // positions, 48 bytes
        f([0, 0, 1, 0, 1, 1, 0, 1])                       // uvs, 32 bytes at 48
        for i: UInt16 in [0, 1, 2, 0, 2, 3] { withUnsafeBytes(of: i.littleEndian) { bin.append(contentsOf: $0) } } // 12 at 80
        bin.append(png)                                   // image at 92
        while bin.count % 4 != 0 { bin.append(0) }
        var prim: [String: Any] = ["attributes": ["POSITION": 0, "TEXCOORD_0": 1], "indices": 2, "material": 0]
        if quadPairs { prim["extras"] = ["quadPairs": true] }
        let root: [String: Any] = [
            "asset": ["version": "2.0"],
            "buffers": [["byteLength": bin.count]],
            "bufferViews": [["buffer": 0, "byteOffset": 0, "byteLength": 48], ["buffer": 0, "byteOffset": 48, "byteLength": 32],
                            ["buffer": 0, "byteOffset": 80, "byteLength": 12], ["buffer": 0, "byteOffset": 92, "byteLength": png.count]],
            "accessors": [["bufferView": 0, "componentType": 5126, "count": 4, "type": "VEC3"],
                          ["bufferView": 1, "componentType": 5126, "count": 4, "type": "VEC2"],
                          ["bufferView": 2, "componentType": 5123, "count": 6, "type": "SCALAR"]],
            "meshes": [["primitives": [prim]]],
            "images": [["bufferView": 3, "mimeType": "image/png"]],
            "textures": [["source": 0]],
            "materials": [["pbrMetallicRoughness": ["baseColorTexture": ["index": 0], "baseColorFactor": [1, 0.5, 0.25, 1]],
                           "normalTexture": ["index": 0]]],
        ]
        var js = try JSONSerialization.data(withJSONObject: root)
        while js.count % 4 != 0 { js.append(0x20) }
        func le(_ v: Int) -> Data { Data((0..<4).map { UInt8((v >> (8 * $0)) & 0xFF) }) }
        var out = le(0x46546C67) + le(2) + le(12 + 8 + js.count + 8 + bin.count)
        out += le(js.count) + le(0x4E4F534A) + js + le(bin.count) + le(0x004E4942) + bin
        return out
    }

    private static func export(quadPairs: Bool) throws -> (Model3DOBJ.Summary, String, String, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("obj-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let glb = dir.appendingPathComponent("in.glb")
        try Self.glb(quadPairs: quadPairs).write(to: glb)
        let obj = dir.appendingPathComponent("out/square.obj")
        let s = try Model3DOBJ.write(glb: glb, to: obj)
        return (s, try String(contentsOf: obj, encoding: .utf8),
                try String(contentsOf: obj.deletingLastPathComponent().appendingPathComponent("square.mtl"), encoding: .utf8), dir)
    }

    /// A name with spaces keeps them on the OBJ only: the MTL and textures get underscores (mtllib is a list).
    @Test func sideFilesHaveNoSpaces() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("obj-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let glb = dir.appendingPathComponent("in.glb")
        try Self.glb(quadPairs: true).write(to: glb)
        let obj = dir.appendingPathComponent("Treasure chest v3.obj")
        let s = try Model3DOBJ.write(glb: glb, to: obj)
        let text = try String(contentsOf: obj, encoding: .utf8)
        #expect(text.contains("mtllib Treasure_chest_v3.mtl\n"))
        let mtl = try String(contentsOf: dir.appendingPathComponent("Treasure_chest_v3.mtl"), encoding: .utf8)
        #expect(mtl.contains("map_Kd Treasure_chest_v3_basecolor.png"))
        #expect(s.files.dropFirst().allSatisfy { !$0.lastPathComponent.contains(" ") })
    }

    @Test func quadPairsBecomeOneQuad() throws {
        let (s, obj, mtl, dir) = try Self.export(quadPairs: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let faces = obj.split(separator: "\n").filter { $0.hasPrefix("f ") }
        #expect(faces.count == 1)
        #expect(faces.first?.split(separator: " ").count == 5)
        #expect(faces.first == "f 1/1 2/2 3/3 4/4")
        #expect(s.quads == 1 && s.triangles == 0)
        #expect(obj.contains("vt 0.0 1.0\n"))   // v = 1 - 0
        #expect(obj.contains("vt 0.0 0.0\n"))   // v = 1 - 1
        #expect(obj.contains("mtllib square.mtl"))
        #expect(mtl.contains("map_Kd square_basecolor.png") && mtl.contains("norm square_normal.png")
                && mtl.contains("map_Bump square_normal.png"))
        #expect(mtl.contains("Kd 1.0 0.5 0.25"))
        let names = Set(s.files.map(\.lastPathComponent))
        #expect(names == ["square.obj", "square.mtl", "square_basecolor.png", "square_normal.png"])
        #expect(s.files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
    }

    @Test func plainTrianglesStayTriangles() throws {
        let (s, obj, _, dir) = try Self.export(quadPairs: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let faces = obj.split(separator: "\n").filter { $0.hasPrefix("f ") }
        #expect(faces.count == 2)
        #expect(faces.allSatisfy { $0.split(separator: " ").count == 4 })
        #expect(s.quads == 0 && s.triangles == 2)
    }

    @Test func rejectsNonGLB() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("obj-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let bad = dir.appendingPathComponent("x.glb")
        try Data("hello".utf8).write(to: bad)
        #expect(throws: Model3DError.self) { try Model3DOBJ.write(glb: bad, to: dir.appendingPathComponent("x.obj")) }
    }
}
