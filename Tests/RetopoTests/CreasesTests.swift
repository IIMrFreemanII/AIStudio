import Testing
import Foundation
import simd
@testable import Retopo

@Suite("Creases")
struct CreasesTests {
    static let cubeCorners: [SIMD3<Float>] = (0..<8).map { SIMD3(($0 & 1) == 0 ? -1 : 1, ($0 & 2) == 0 ? -1 : 1, ($0 & 4) == 0 ? -1 : 1) }

    static func distToSegment(_ p: SIMD3<Float>, _ a: SIMD3<Float>, _ b: SIMD3<Float>) -> Float {
        let ab = b - a
        let t = min(max(dot(p - a, ab) / dot(ab, ab), 0), 1)
        return distance(p, a + t * ab)
    }
    static func distToCubeEdges(_ p: SIMD3<Float>) -> Float {
        var best = Float.greatestFiniteMagnitude
        for i in 0..<8 { for bit in [1, 2, 4] where i & bit == 0 {
            best = min(best, distToSegment(p, cubeCorners[i], cubeCorners[i | bit]))
        } }
        return best
    }

    @Test func cube() {
        let (g, r) = Creases.find(TriMesh(Fixture.triCube(8)))
        #expect(g.count == 12)
        #expect(r.curves == 12 && r.closedCurves == 0 && r.corners == 8)
        #expect(abs(r.length - 24) < 24 * 0.02)
        for c in 0..<g.count {
            let pts = g.curve(c)
            for p in [pts.first!, pts.last!] {
                #expect(Self.cubeCorners.contains { distance($0, p) < 1e-4 })
            }
        }
    }

    @Test func sphereHasNone() {
        let (g, r) = Creases.find(TriMesh(Fixture.sphere(rings: 30, segments: 60)))
        #expect(g.count == 0 && r.sharpEdges == 0)
    }

    @Test func slabAndGroups() {
        var m = Fixture.triCube(8)
        for i in 0..<(m.positions.count / 3) { m.positions[i * 3 + 1] *= 0.2 }
        let tri = TriMesh(m)
        #expect(Creases.find(tri).curves.count == 12)
        var o = CreaseOptions(); o.minLength = 1   // short vertical edges are 0.4 long, the long ones 2
        let (g, r) = Creases.find(tri, options: o)
        #expect(g.count == 12 && r.keptEdges == r.sharpEdges)   // one connected group: all stay
        o.minLength = 100
        #expect(Creases.find(tri, options: o).curves.count == 0)
    }

    @Test func jagged() {
        var m = Fixture.triCube(16)
        func h(_ i: Int, _ k: Int) -> Float { let s = sin(Float(i * 3 + k) * 12.9898) * 43758.5453; return (s - s.rounded(.down)) * 2 - 1 }
        for i in 0..<(m.positions.count / 3) { for k in 0..<3 { m.positions[i * 3 + k] += 0.01 * h(i, k) } }
        var o = CreaseOptions(); o.smoothPasses = 3
        let (g, _) = Creases.find(TriMesh(m), options: o)
        #expect(g.count == 12)
        var sum: Float = 0
        for i in 0..<g.pointCount { sum += Self.distToCubeEdges(g.point(i)) }
        #expect(sum / Float(g.pointCount) < 0.005 * 2)
    }

    @Test func resample() {
        var o = CreaseOptions(); o.spacing = 0.5
        let (g, _) = Creases.find(TriMesh(Fixture.triCube(8)), options: o)
        #expect(g.count == 12)
        for c in 0..<g.count { #expect(g.range(c).count == 5) }
    }

    @Test func deterministic() {
        let t = TriMesh(Fixture.triCube(8))
        #expect(Creases.find(t).curves == Creases.find(t).curves)
    }

    @Test func timing() {
        let t = TriMesh(Fixture.sphere(rings: 200, segments: 400))
        let t0 = Date()
        _ = Creases.find(t)
        let ms = Date().timeIntervalSince(t0) * 1000
        print("[perf] creases \(t.liveTriangleCount) tris: \(Int(ms)) ms")
        #expect(ms < 2000)
    }
}
