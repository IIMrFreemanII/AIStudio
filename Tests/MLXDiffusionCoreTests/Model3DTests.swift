import Foundation
import Testing
@testable import MLXDiffusionCore

private func le32(_ v: UInt32) -> Data { Data((0..<4).map { UInt8((v >> (8 * UInt32($0))) & 0xFF) }) }
private func le16(_ v: Int) -> Data { Data([UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)]) }

/// A hand-built one-entry ZIP: `method` in both headers, a local extra field of `localExtra` bytes.
private func handZip(name: String, bytes: Data, method: Int = 0, localExtra: Int = 0, crc: UInt32? = nil) -> Data {
    let n = Data(name.utf8)
    let c = crc ?? StoredZip.crc32(bytes)
    var out = Data()
    out += le32(0x04034b50) + le16(20) + le16(0) + le16(method) + le16(0) + le16(0x21)
    out += le32(c) + le32(UInt32(bytes.count)) + le32(UInt32(bytes.count)) + le16(n.count) + le16(localExtra)
    out += n + Data(repeating: 0, count: localExtra) + bytes
    let cd = out.count
    var central = Data()
    central += le32(0x02014b50) + le16(20) + le16(20) + le16(0) + le16(method) + le16(0) + le16(0x21)
    central += le32(c) + le32(UInt32(bytes.count)) + le32(UInt32(bytes.count))
    central += le16(n.count) + le16(0) + le16(0) + le16(0) + le16(0) + le32(0) + le32(0) + n
    out += central
    out += le32(0x06054b50) + le16(0) + le16(0) + le16(1) + le16(1) + le32(UInt32(central.count)) + le32(UInt32(cd)) + le16(0)
    return out
}

private func miniGLB(json: String = "{\"asset\":{\"version\":\"2.0\",\"generator\":\"x\"}}", bin: Data = Data([1, 2, 3, 4])) -> Data {
    var j = Data(json.utf8)
    while j.count % 4 != 0 { j.append(0x20) }
    var out = Data()
    out += le32(0x46546C67) + le32(2) + le32(UInt32(12 + 8 + j.count + 8 + bin.count))
    out += le32(UInt32(j.count)) + le32(0x4E4F534A) + j
    out += le32(UInt32(bin.count)) + le32(0x004E4942) + bin
    return out
}

private func le32Read(_ d: Data, _ o: Int) -> UInt32 {
    UInt32(d[o]) | UInt32(d[o + 1]) << 8 | UInt32(d[o + 2]) << 16 | UInt32(d[o + 3]) << 24
}

@Suite struct Model3DTests {
    @Test func storedZipRoundTrip() throws {
        let url = tempURL("zip")
        defer { try? FileManager.default.removeItem(at: url) }
        let entries: [(name: String, data: Data)] = [("a.txt", Data("hello".utf8)), ("empty.bin", Data()), ("b/c.bin", Data(repeating: 7, count: 1000))]
        try StoredZip.write(entries, to: url)
        let back = try StoredZip.read(url)
        #expect(back.map(\.name) == entries.map(\.name))
        #expect(back.map(\.data) == entries.map(\.data))
    }

    @Test func zipReaderUsesLocalExtraLength() throws {
        let zip = handZip(name: "x.bin", bytes: Data([9, 8, 7]), localExtra: 20)
        let back = try StoredZip.read(zip)
        #expect(back.count == 1)
        #expect(back[0].data == Data([9, 8, 7]))
    }

    @Test func zipReaderRejectsBadArchives() {
        #expect(throws: Model3DError.self) { try StoredZip.read(handZip(name: "x", bytes: Data([1]), method: 8)) }
        #expect(throws: Model3DError.self) { try StoredZip.read(handZip(name: "../evil", bytes: Data([1]))) }
        #expect(throws: Model3DError.self) { try StoredZip.read(handZip(name: "x", bytes: Data([1]), crc: 1234)) }
        #expect(throws: Model3DError.self) { try StoredZip.read(Data([1, 2, 3])) }
        do { _ = try StoredZip.read(handZip(name: "x", bytes: Data([1]), method: 8)) } catch {
            #expect(error as? Model3DError == .badZip("x is compressed"))
        }
    }

    @Test func glbAddingExtras() throws {
        let bin = Data([1, 2, 3, 4])
        let glb = miniGLB(bin: bin)
        let out = try GLBFile.addingExtras(["aistudio.graph": "{\"a\":1}", "aistudio.model3d": "{\"faces\":12}"], to: glb)
        let json = try GLBFile.json(of: out)
        let asset = json["asset"] as? [String: Any]
        let extras = asset?["extras"] as? [String: Any]
        #expect(extras?["aistudio.graph"] as? String == "{\"a\":1}")
        #expect(extras?["aistudio.model3d"] as? String == "{\"faces\":12}")
        #expect(asset?["version"] as? String == "2.0")
        #expect(asset?["generator"] as? String == "x")
        // Chunks.
        #expect(Int(le32Read(out, 8)) == out.count)
        var p = 12
        var lastBin = Data()
        while p < out.count {
            let len = Int(le32Read(out, p))
            #expect(len % 4 == 0)
            if le32Read(out, p + 4) == 0x004E4942 { lastBin = Data(out[(p + 8)..<(p + 8 + len)]) }
            p += 8 + len
        }
        #expect(p == out.count)
        #expect(lastBin == bin)
        // Twice: keeps the first key, updates a repeated one.
        let twice = try GLBFile.addingExtras(["aistudio.graph": "new", "aistudio.node": "n"], to: out)
        let e2 = ((try GLBFile.json(of: twice))["asset"] as? [String: Any])?["extras"] as? [String: Any]
        #expect(e2?["aistudio.model3d"] as? String == "{\"faces\":12}")
        #expect(e2?["aistudio.graph"] as? String == "new")
        #expect(e2?["aistudio.node"] as? String == "n")
        // extras(of:)
        let url = tempURL("glb")
        let other = tempURL("txt")
        defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: other) }
        try out.write(to: url)
        try Data("nope".utf8).write(to: other)
        #expect(GLBFile.extras(of: url)["aistudio.graph"] == "{\"a\":1}")
        #expect(GLBFile.extras(of: other) == [:])
    }

    @Test func model3DLoad() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let glbData = try GLBFile.addingExtras([GLBFile.infoKey: "{\"faces\":12}"], to: miniGLB())
        let glb = dir.appendingPathComponent("chair.glb")
        try glbData.write(to: glb)
        let alone = try Model3D.load(glb: glb)
        #expect(alone.usdz == nil)
        #expect(alone.info.faces == 12)
        let usdz = dir.appendingPathComponent("chair.usdz")
        try Data([0]).write(to: usdz)
        #expect(try Model3D.load(glb: glb).usdz == usdz)
        let bad = dir.appendingPathComponent("bad.glb")
        try Data("not a glb at all, really".utf8).write(to: bad)
        #expect(throws: Model3DError.notGLB("bad.glb")) { try Model3D.load(glb: bad) }
    }

    @Test func bundleUnpack() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let info = "{\"faces\":40000,\"vertices\":23457,\"textured\":true,\"size\":[1.2,2.0,1.1],\"textureSize\":2048,\"unknownKey\":\"x\"}"
        let zip = dir.appendingPathComponent("b.zip")
        try StoredZip.write([("model.glb", miniGLB()), ("model.usdz", Data([1, 2])), ("input.png", Data([3])),
                             ("info.json", Data(info.utf8))], to: zip)
        let out = dir.appendingPathComponent("out")
        let m = try Model3DBundle.unpack(zip, into: out)
        #expect(m.glb == out.appendingPathComponent("model.glb"))
        #expect(FileManager.default.fileExists(atPath: m.glb.path))
        #expect(m.usdz != nil && m.picture != nil)
        #expect(m.info == Model3DInfo(faces: 40000, vertices: 23457, textured: true, size: [1.2, 2.0, 1.1], textureSize: 2048))

        let noGLB = dir.appendingPathComponent("n.zip")
        try StoredZip.write([("info.json", Data(info.utf8))], to: noGLB)
        #expect(throws: Model3DError.missing("model.glb")) { try Model3DBundle.unpack(noGLB, into: dir.appendingPathComponent("o2")) }

        let badInfo = dir.appendingPathComponent("i.zip")
        try StoredZip.write([("model.glb", miniGLB()), ("info.json", Data("{oops".utf8))], to: badInfo)
        let m3 = try Model3DBundle.unpack(badInfo, into: dir.appendingPathComponent("o3"))
        #expect(m3.info == Model3DInfo())
        #expect(m3.usdz == nil)
    }
}
