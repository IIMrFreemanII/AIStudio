import Foundation
import Render3D
import Retopo
import Testing
import simd
@testable import RetopoIO

/// A lock-protected list the job's progress callback appends to from any thread.
private final class StageBox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [RetopoStage] = []
    func add(_ s: RetopoStage) { lock.lock(); items.append(s); lock.unlock() }
    var stages: [RetopoStage] { lock.lock(); defer { lock.unlock() }; return items }
}

@Suite struct RetopoSettingsHardSurfaceTests {
    @Test func hardSurfaceDecodesAndRoundTrips() throws {
        let old = try JSONDecoder().decode(RetopoSettings.self, from: Data(#"{"targetQuads":800}"#.utf8))
        #expect(old.hardSurface == false && old.targetQuads == 800)
        var s = RetopoSettings(); s.hardSurface = true
        let back = try JSONDecoder().decode(RetopoSettings.self, from: JSONEncoder().encode(s))
        #expect(back.hardSurface)
    }
}

@Suite struct RetopoJobTests {
    /// A UV sphere of radius 1 as a textured GLB in a fresh temp folder.
    static func sphereGLB() throws -> URL {
        let rings = 40, segs = 80
        var m = BakedModel()
        for r in 0...rings {
            let v = Float(r) / Float(rings), phi = v * .pi
            for s in 0...segs {
                let u = Float(s) / Float(segs), theta = u * 2 * .pi
                let n = SIMD3<Float>(sin(phi) * cos(theta), cos(phi), sin(phi) * sin(theta))
                m.positions += [n.x, n.y, n.z]
                m.normals += [n.x, n.y, n.z]
                m.uvs += [u, v]
                // Any unit tangent perpendicular to the normal: along the circle of latitude.
                var t = SIMD3<Float>(-sin(theta), 0, cos(theta))
                if simd_length(t) < 1e-6 { t = SIMD3(1, 0, 0) }
                m.tangents += [t.x, t.y, t.z, 1]
            }
        }
        let row = Int32(segs + 1)
        for r in 0..<rings {
            for s in 0..<segs {
                let a = Int32(r) * row + Int32(s), b = a + row
                if r > 0 { m.triangles += [a, b, a + 1] }
                if r < rings - 1 { m.triangles += [a + 1, b, b + 1] }
            }
        }
        var px = [UInt8]()
        for y in 0..<64 { for x in 0..<64 { px += (x < 32) == (y < 32) ? [220, 60, 40, 255] : [40, 90, 220, 255] } }
        m.baseColor = TextureImage(width: 64, height: 64, channels: 4, pixels: px)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("retopoio-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("sphere.glb")
        try GLBWriter.write(m, to: url, name: "sphere")
        return url
    }

    /// asset.extras of a GLB, from its JSON chunk.
    static func assetExtras(_ glb: Data) throws -> [String: Any] {
        let len = Int(glb.subdata(in: 12..<16).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.littleEndian)
        let json = try JSONSerialization.jsonObject(with: glb.subdata(in: 20..<(20 + len))) as? [String: Any]
        return ((json?["asset"] as? [String: Any])?["extras"] as? [String: Any]) ?? [:]
    }

    @Test func runsTheWholeJob() throws {
        let url = try Self.sphereGLB()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let box = StageBox()
        let r = try RetopoJob.run(source: url, settings: RetopoSettings(targetQuads: 600, textureSize: 256),
                                  progress: { box.add($0) })
        print(String(format: "[perf] retopo job: %.2f s (%d quads, remesh %.2f s, unwrap %.2f s, bake %.2f s)",
                     r.seconds, r.quads, r.remesh.seconds, r.unwrap.seconds, r.bake.seconds))
        #expect((450...800).contains(r.quads), "quads: \(r.quads)")
        #expect(r.seconds < 60)
        #expect(box.stages == RetopoStage.allCases.filter { $0 != .findingLoops })   // loops only when asked

        let asset = try GLTFLoader.load(glb: r.glb)
        #expect(asset.primitives.count == 1)
        #expect(asset.primitives.first?.quadPairs == true)
        let extras = try Self.assetExtras(r.glb)
        let text = try #require(extras[RetopoJob.infoKey] as? String)
        let info = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        #expect(info["quads"] as? Int == r.quads)
        #expect(info["faces"] as? Int == r.triangles)
        #expect(info["vertices"] as? Int == r.vertices)
        #expect(info["textured"] as? Bool == true)
        #expect((info["size"] as? [Double])?.count == 3)
    }

    /// Hard surface end to end: crease guides in the remesh, split normals in the bake; the GLB still loads as quads.
    @Test func runsWithHardSurface() throws {
        let url = try Self.sphereGLB()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        var s = RetopoSettings(targetQuads: 600, textureSize: 256)
        s.hardSurface = true
        let r = try RetopoJob.run(source: url, settings: s)
        #expect((450...800).contains(r.quads), "quads: \(r.quads)")
        #expect(r.remesh.creases != nil)
        let asset = try GLTFLoader.load(glb: r.glb)
        #expect(asset.primitives.first?.quadPairs == true)
    }

    /// Triangle output: plain triangles (no quad-pair flag), info says 0 quads; hard surface with support loops still
    /// runs end to end and loads.
    @Test func runsWithTrianglesAndSupportLoops() throws {
        let url = try Self.sphereGLB()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        var s = RetopoSettings(targetQuads: 600, textureSize: 256)
        s.hardSurface = true; s.supportLoops = true; s.triangles = true
        let r = try RetopoJob.run(source: url, settings: s)
        let asset = try GLTFLoader.load(glb: r.glb)
        #expect(asset.primitives.first?.quadPairs == false)
        #expect(r.triangles == 2 * r.quads)
        let extras = try Self.assetExtras(r.glb)
        let text = try #require(extras[RetopoJob.infoKey] as? String)
        let info = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        #expect(info["quads"] as? Int == 0)
    }

    @Test func cancelledJobThrows() throws {
        let url = try Self.sphereGLB()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        #expect(throws: CancellationError.self) {
            try RetopoJob.run(source: url, settings: RetopoSettings(targetQuads: 600, textureSize: 256),
                              isCancelled: { true })
        }
    }
}
