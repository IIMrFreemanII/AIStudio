import CoreGraphics
import Foundation
import ImageIO
import Render3D
import Retopo
import Testing
@testable import RetopoBench

@Suite struct RetopoBenchTests {
    /// A closed quad cube [-1,1]^3 with n x n quads per side (6 n n faces), shared vertices.
    static func cube(_ n: Int) -> PolyMesh {
        var m = PolyMesh()
        var ids = [SIMD3<Int>: Int32]()
        func vid(_ i: Int, _ j: Int, _ k: Int) -> Int32 {
            if let v = ids[SIMD3(i, j, k)] { return v }
            let v = Int32(m.positions.count / 3)
            ids[SIMD3(i, j, k)] = v
            for c in [i, j, k] { m.positions.append(Float(c) / Float(n) * 2 - 1) }
            return v
        }
        // each face: fixed axis a at 0 or n, u/v over the other two axes
        for a in 0..<3 {
            for side in [0, n] {
                let b = (a + 1) % 3, c = (a + 2) % 3
                for u in 0..<n {
                    for v in 0..<n {
                        func p(_ du: Int, _ dv: Int) -> Int32 {
                            var idx = [0, 0, 0]; idx[a] = side; idx[b] = u + du; idx[c] = v + dv
                            return vid(idx[0], idx[1], idx[2])
                        }
                        var q = [p(0, 0), p(1, 0), p(1, 1), p(0, 1)]
                        if side == 0 { q.reverse() }
                        m.appendFace(q)
                    }
                }
            }
        }
        return m
    }

    static func makeBench() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("retopo-bench-\(UUID().uuidString)")
        let fm = FileManager.default
        for sub in ["models", "results/alpha", "results/beta"] {
            try fm.createDirectory(at: dir.appendingPathComponent(sub), withIntermediateDirectories: true)
        }
        try OBJ.write(cube(6), to: dir.appendingPathComponent("models/cube.obj"))
        try OBJ.write(cube(6), to: dir.appendingPathComponent("results/alpha/cube-100.obj"))
        try OBJ.write(cube(2), to: dir.appendingPathComponent("results/beta/cube-100.obj"))
        try Data(#"{"cube-100": 1.5}"#.utf8).write(to: dir.appendingPathComponent("results/alpha/times.json"))
        try Data(#"{"targets":[100]}"#.utf8).write(to: dir.appendingPathComponent("bench.json"))
        return dir
    }

    @Test func runScoresAndWritesReport() throws {
        let dir = try Self.makeBench()
        defer { try? FileManager.default.removeItem(at: dir) }
        let t0 = Date()
        var lines = [String]()
        let rows = try Bench.run(dir: dir, sheets: false, log: { lines.append($0) })
        print(String(format: "[perf] retopo-bench test run: %.3f s", Date().timeIntervalSince(t0)))
        #expect(rows.count == 2)
        let alpha = try #require(rows.first { $0.method == "alpha" })
        let beta = try #require(rows.first { $0.method == "beta" })
        #expect(alpha.score.meanError < 0.01)
        #expect(alpha.score.seconds == 1.5)
        #expect(beta.score.seconds == nil)
        #expect(lines.contains { $0.hasPrefix("cube alpha 100:") })
        #expect(lines.contains { $0.hasPrefix("[perf] bench: 2 results") })
        let data = try Data(contentsOf: dir.appendingPathComponent("report/scores.json"))
        #expect(try JSONDecoder().decode([BenchRow].self, from: data) == rows)
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("report/scores.md").path))
    }

    @Test func configDefaultsAndMethodDiscovery() throws {
        let dir = try Self.makeBench()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("results/work"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("results/.hidden"), withIntermediateDirectories: true)
        #expect(BenchConfig.load(dir).resolvedMethods(in: dir) == ["alpha", "beta"])
        #expect(BenchConfig.load(dir.appendingPathComponent("nowhere")) == BenchConfig())
    }

    @Test func markdownTablesAndWins() throws {
        let dir = try Self.makeBench()
        defer { try? FileManager.default.removeItem(at: dir) }
        let rows = try Bench.run(dir: dir, sheets: false, log: { _ in })
        let md = Bench.markdown(rows)
        #expect(md.contains("# Retopology benchmark"))
        #expect(md.contains("## 100 quads"))
        #expect(md.contains("| alpha |") && md.contains("| beta |"))
        let alphaLine = try #require(md.split(separator: "\n").first { $0.hasPrefix("| alpha |") })
        #expect(alphaLine.hasSuffix("| 1 | 0 |"))   // wins, failed
        let betaLine = try #require(md.split(separator: "\n").first { $0.hasPrefix("| beta |") })
        #expect(betaLine.hasSuffix("| 0 | 0 |"))
        // A model only alpha finished counts as failed for beta.
        var extra = rows.first { $0.method == "alpha" }!
        extra.model = "cone"
        let md2 = Bench.markdown(rows + [extra])
        let beta2 = try #require(md2.split(separator: "\n").first { $0.hasPrefix("| beta |") })
        #expect(beta2.hasSuffix("| 1 |"))
    }

    /// A square of two triangles; `split` gives each triangle its own four-corner copies (six vertices).
    static func glb(split: Bool) -> Data {
        var bin = Data()
        func f(_ v: [Float]) { for x in v { withUnsafeBytes(of: x.bitPattern.littleEndian) { bin.append(contentsOf: $0) } } }
        let idx: [UInt16]
        if split {
            f([0, 0, 0, 1, 0, 0, 1, 1, 0, 0, 0, 0, 1, 1, 0, 0, 1, 0])
            idx = [0, 1, 2, 3, 4, 5]
        } else {
            f([0, 0, 0, 1, 0, 0, 1, 1, 0, 0, 1, 0])
            idx = [0, 1, 2, 0, 2, 3]
        }
        let posBytes = bin.count
        for i in idx { withUnsafeBytes(of: i.littleEndian) { bin.append(contentsOf: $0) } }
        while bin.count % 4 != 0 { bin.append(0) }
        let root: [String: Any] = [
            "asset": ["version": "2.0"],
            "buffers": [["byteLength": bin.count]],
            "bufferViews": [["buffer": 0, "byteOffset": 0, "byteLength": posBytes],
                            ["buffer": 0, "byteOffset": posBytes, "byteLength": idx.count * 2]],
            "accessors": [["bufferView": 0, "componentType": 5126, "count": posBytes / 12, "type": "VEC3",
                           "min": [0, 0, 0], "max": [1, 1, 0]],
                          ["bufferView": 1, "componentType": 5123, "count": idx.count, "type": "SCALAR"]],
            "meshes": [["primitives": [["attributes": ["POSITION": 0], "indices": 1]]]],
            "nodes": [["mesh": 0]],
            "scenes": [["nodes": [0]]], "scene": 0,
        ]
        var js = try! JSONSerialization.data(withJSONObject: root)
        while js.count % 4 != 0 { js.append(0x20) }
        func le(_ v: Int) -> Data { Data((0..<4).map { UInt8((v >> (8 * $0)) & 0xFF) }) }
        var out = le(0x46546C67) + le(2) + le(12 + 8 + js.count + 8 + bin.count)
        out += le(js.count) + le(0x4E4F534A) + js + le(bin.count) + le(0x004E4942) + bin
        return out
    }

    @Test func glbSourceLoadsAndWelds() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("retopo-glb-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = dir.appendingPathComponent("a.glb"), b = dir.appendingPathComponent("b.glb")
        try Self.glb(split: false).write(to: a)
        try Self.glb(split: true).write(to: b)
        let ma = try BenchSource.load(a), mb = try BenchSource.load(b)
        #expect(ma.vertexCount == 4 && ma.faceCount == 2)
        #expect(mb.vertexCount == 4 && mb.faceCount == 2)
    }

    @Test func sheetsRenderWireframes() throws {
        guard (try? RenderDevice()) != nil else { print("no Metal device, skipping sheet test"); return }
        let dir = try Self.makeBench()
        defer { try? FileManager.default.removeItem(at: dir) }
        let rows = try Bench.run(dir: dir, sheets: false, log: { _ in })
        let t0 = Date()
        try BenchSheets.render(dir: dir, rows: rows)
        print(String(format: "[perf] sheet render: %.3f s", Date().timeIntervalSince(t0)))
        let png = dir.appendingPathComponent("report/sheets/cube.png")
        let src = try #require(CGImageSourceCreateWithURL(png as CFURL, nil))
        let img = try #require(CGImageSourceCreateImageAtIndex(src, 0, nil))
        let size = BenchSheets.sheetSize(rows: 1, columns: 3)
        #expect(img.width == size.width && img.height == size.height)
        // the source cell centre region (top-left origin) must hold dark wire pixels
        let ctx = try #require(CGContext(data: nil, width: img.width, height: img.height, bitsPerComponent: 8, bytesPerRow: img.width * 4,
                                         space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: img.width, height: img.height))
        let px = ctx.data!.assumingMemoryBound(to: UInt8.self)
        var dark = 0
        let cx = BenchSheets.labelWidth + BenchSheets.cell / 2, cy = BenchSheets.headerHeight + BenchSheets.cell / 2
        for y in (cy - 100)..<(cy + 100) { for x in (cx - 100)..<(cx + 100) where px[(y * img.width + x) * 4] < 200 { dark += 1 } }
        #expect(dark > 50)
    }
}
