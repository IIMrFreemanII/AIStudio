import Testing
import Foundation
import simd
@testable import Retopo

enum CageTestKit {
    /// 6 x 6 quads in the plane z = 0, x and y in -3...3; vertex id = j * 7 + i at (i - 3, j - 3).
    static func openGrid() -> PolyMesh {
        var m = PolyMesh()
        for j in 0...6 { for i in 0...6 { m.positions.append(contentsOf: [Float(i - 3), Float(j - 3), 0]) } }
        for j in 0..<6 { for i in 0..<6 {
            let a = Int32(j * 7 + i)
            m.appendFace([a, a + 1, a + 8, a + 7])
        } }
        return m
    }

    static func vid(_ m: PolyMesh, _ x: Float, _ y: Float, _ z: Float) -> Int32 {
        for v in 0..<m.vertexCount {
            let p = m.position(v)
            if abs(p.x - x) < 1e-4 && abs(p.y - y) < 1e-4 && abs(p.z - z) < 1e-4 { return Int32(v) }
        }
        return -1
    }

    static func allQuads(_ m: PolyMesh) -> Bool {
        for f in 0..<m.faceCount where m.faceSize(f) != 4 { return false }
        return true
    }

    /// (min, max) number of faces on an edge.
    static func edgeFaceCounts(_ m: PolyMesh) -> (Int, Int) {
        var keys = [UInt64]()
        for f in 0..<m.faceCount {
            let s = Int(m.faceStart[f]), n = m.faceSize(f)
            for k in 0..<n {
                let a = m.faceVerts[s + k], b = m.faceVerts[s + (k + 1) % n]
                keys.append(UInt64(UInt32(min(a, b))) << 32 | UInt64(UInt32(max(a, b))))
            }
        }
        keys.sort()
        var lo = Int.max, hi = 0, i = 0
        while i < keys.count {
            var j = i
            while j < keys.count && keys[j] == keys[i] { j += 1 }
            lo = min(lo, j - i); hi = max(hi, j - i)
            i = j
        }
        return (lo, hi)
    }

    static func noRepeats(_ m: PolyMesh) -> Bool {
        for f in 0..<m.faceCount {
            let vs = Array(m.faceVerts[Int(m.faceStart[f])..<Int(m.faceStart[f + 1])])
            if Set(vs).count != vs.count { return false }
        }
        return true
    }

    /// Sum of face areas' signed normal alignment: all faces keep their outward winding on a convex mesh.
    static func outward(_ m: PolyMesh) -> Bool {
        for f in 0..<m.faceCount {
            let s = Int(m.faceStart[f])
            let a = m.position(Int(m.faceVerts[s])), b = m.position(Int(m.faceVerts[s + 1])), c = m.position(Int(m.faceVerts[s + 2]))
            let n = simd_cross(b - a, c - a)
            var ctr = SIMD3<Float>.zero
            for i in s..<Int(m.faceStart[f + 1]) { ctr += m.position(Int(m.faceVerts[i])) }
            ctr /= Float(m.faceSize(f))
            if simd_dot(n, ctr) <= 0 { return false }
        }
        return true
    }
}

@Suite("Cage loops")
struct CageLoopsTests {
    @Test func loopAroundCubeMiddle() {
        let m = Fixture.quadCube(4)
        let a = CageTestKit.vid(m, -0.5, 0, -1), b = CageTestKit.vid(m, 0, 0, -1)
        let l = CageLoops.edgeLoop(m, a, b)
        #expect(l != nil)
        #expect(l?.closed == true)
        #expect(l?.vertices.count == 16)
        for v in l?.vertices ?? [] { #expect(abs(m.position(Int(v)).y) < 1e-5) }
        #expect(CageLoops.edgeLoop(m, 0, Int32(m.vertexCount - 1)) == nil)
    }

    @Test func loopOnOpenGridEndsAtBoundary() {
        let m = CageTestKit.openGrid()
        let l = CageLoops.edgeLoop(m, 24, 25)
        #expect(l?.closed == false)
        #expect(l?.vertices.count == 7)
        #expect(Set(l?.vertices ?? []) == Set((0..<7).map { Int32(21 + $0) }))
        #expect(l?.vertices.first == 21 || l?.vertices.first == 27)
    }

    @Test func loopStopsAtPole() {
        let m = Fixture.quadCube(4)
        let a = CageTestKit.vid(m, -1, -1, -1), b = CageTestKit.vid(m, -0.5, -1, -1)
        let l = CageLoops.edgeLoop(m, a, b)
        #expect(l?.closed == false)
        #expect(l?.vertices.count == 5)
        let ends = Set([l?.vertices.first ?? -1, l?.vertices.last ?? -1])
        #expect(ends == Set([a, CageTestKit.vid(m, 1, -1, -1)]))
    }

    @Test func ringOnCube() {
        let m = Fixture.quadCube(4)
        let a = CageTestKit.vid(m, -0.5, 0, -1), b = CageTestKit.vid(m, 0, 0, -1)
        let r = CageLoops.edgeRing(m, a, b)
        #expect(r?.closed == true)
        #expect(r?.faces.count == 16)
        #expect(r?.edges.count == 32)
        // a stays on one side: every a has the same y sign relation to its b-neighbour edge direction (all edges parallel to x)
        for k in 0..<16 {
            let pa = m.position(Int(r!.edges[2 * k])), pb = m.position(Int(r!.edges[2 * k + 1]))
            #expect(abs(pb.x - pa.x - 0.5) < 1e-5 && abs(pb.y - pa.y) < 1e-5 && abs(pb.z - pa.z) < 1e-5)
        }
    }

    @Test func insertLoopOnCubeRing() {
        var m = Fixture.quadCube(4)
        let a = CageTestKit.vid(m, -0.5, 0, -1), b = CageTestKit.vid(m, 0, 0, -1)
        let ring = CageLoops.edgeRing(m, a, b)!
        let loop = CageLoops.insertLoop(&m, ring: ring)
        #expect(m.faceCount == 96 + 16)
        #expect(CageTestKit.allQuads(m))
        let (lo, hi) = CageTestKit.edgeFaceCounts(m)
        #expect(lo == 2 && hi == 2)
        #expect(loop?.closed == true && loop?.vertices.count == 16)
        #expect(m.vertexCount == 98 + 16)
        #expect(CageTestKit.outward(m) && CageTestKit.noRepeats(m))
        for v in loop?.vertices ?? [] { #expect(abs(m.position(Int(v)).x - (-0.25)) < 1e-5) }
        // t moves the new vertices from a toward b
        var m2 = Fixture.quadCube(4)
        let l2 = CageLoops.insertLoop(&m2, ring: ring, t: 0.25)!
        #expect(abs(m2.position(Int(l2.vertices[0])).x - (-0.5 + 0.125)) < 1e-5 || abs(m2.position(Int(l2.vertices[0])).x - (0 - 0.125)) < 1e-5)
    }

    @Test func insertLoopOnOpenGrid() {
        var m = CageTestKit.openGrid()
        let ring = CageLoops.edgeRing(m, 24, 25)!
        #expect(!ring.closed && ring.faces.count == 6 && ring.edges.count == 14)
        let loop = CageLoops.insertLoop(&m, ring: ring)!
        #expect(!loop.closed && loop.vertices.count == 7)
        #expect(m.faceCount == 36 + 6)
        #expect(CageTestKit.allQuads(m))
        let (lo, hi) = CageTestKit.edgeFaceCounts(m)
        #expect(lo == 1 && hi == 2)
        let stats = CageEdit.stats(m)
        #expect(stats.boundaryEdges == 24 + 2)
        #expect(stats.poles == 0)
    }

    @Test func ringEndingAtTriangleGivesQuad() {
        var m = CageTestKit.openGrid()
        _ = CageEdit.merge(&m, [24, 25])
        #expect(CageEdit.stats(m).triangles == 2)
        let top0 = CageTestKit.vid(m, 0, 1, 0), top1 = CageTestKit.vid(m, 1, 1, 0)
        let ring = CageLoops.edgeRing(m, top0, top1)!
        #expect(!ring.closed)
        let loop = CageLoops.insertLoop(&m, ring: ring)!
        #expect(!loop.closed)
        // the upper triangle takes the new vertex in its outline and becomes a quad; no T-junction
        let st = CageEdit.stats(m)
        #expect(st.triangles == 1 && st.ngons == 0 && st.nonManifoldEdges == 0)
        #expect(CageTestKit.edgeFaceCounts(m).1 == 2 && CageTestKit.noRepeats(m))
    }

    @Test func ringEndingAtPentagonGivesHexagon() {
        var m = PolyMesh(positions: [0, 0, 0, 1, 0, 0, 2, 0, 0, 0, 1, 0, 1, 1, 0, 2, 1, 0, 3, 0, 0, 3.5, 0.5, 0, 3, 1, 0], faceStart: [0],
                         faceVerts: [])
        m.appendFace([0, 1, 4, 3]); m.appendFace([1, 2, 5, 4]); m.appendFace([2, 6, 7, 8, 5])
        let ring = CageLoops.edgeRing(m, 0, 3, stopAtPoles: false)!
        #expect(!ring.closed && ring.faces.count == 2 && ring.edges.count == 6)
        let loop = CageLoops.insertLoop(&m, ring: ring)!
        #expect(loop.vertices.count == 3 && m.faceCount == 5)
        var hexagons = 0
        for f in 0..<m.faceCount where m.faceSize(f) == 6 { hexagons += 1 }
        #expect(hexagons == 1)
        #expect(CageEdit.stats(m).nonManifoldEdges == 0 && CageTestKit.edgeFaceCounts(m).1 == 2)
        // the outline had 9 edges; the new vertex on the boundary edge (0, 3) splits one
        #expect(CageEdit.stats(m).boundaryEdges == 10)
    }

    @Test func slideMovesHalfway() {
        let m = Fixture.quadCube(4)
        let a = CageTestKit.vid(m, -0.5, 0, -1), b = CageTestKit.vid(m, 0, 0, -1)
        let loop = CageLoops.edgeLoop(m, a, b)!
        let base = m.positions
        let half = CageLoops.slide(m, loop: loop, amount: 0.5, base: base)
        #expect(half.ids.count == 16)
        var signs = Set<Float>()
        for (i, v) in half.ids.enumerated() {
            let p = SIMD3<Float>(half.positions[i * 3], half.positions[i * 3 + 1], half.positions[i * 3 + 2])
            #expect(abs(abs(p.y) - 0.25) < 1e-5)
            signs.insert(p.y.sign == .minus ? -1 : 1)
            #expect(simd_length(p - m.position(Int(v))) < 0.2501 + 1e-4 && simd_length(p - m.position(Int(v))) > 0.2499)
        }
        #expect(signs.count == 1)
        let other = CageLoops.slide(m, loop: loop, amount: -0.5, base: base)
        #expect(other.positions[1] == -half.positions[1])
        let zero = CageLoops.slide(m, loop: loop, amount: 0, base: base)
        for (i, v) in zero.ids.enumerated() {
            #expect(zero.positions[i * 3] == base[Int(v) * 3] && zero.positions[i * 3 + 1] == base[Int(v) * 3 + 1] && zero.positions[i * 3 + 2] == base[Int(v) * 3 + 2])
        }
        // open loop on the grid: the two boundary ends stay
        let g = CageTestKit.openGrid()
        let gl = CageLoops.edgeLoop(g, 24, 25)!
        let gs = CageLoops.slide(g, loop: gl, amount: 1, base: g.positions)
        #expect(gs.ids.count == 5)
        for (i, v) in gs.ids.enumerated() {
            let p = g.position(Int(v))
            #expect(abs(gs.positions[i * 3] - p.x) < 1e-5 && abs(abs(gs.positions[i * 3 + 1] - p.y) - 1) < 1e-5)
        }
    }

    @Test func dissolveRestoresOriginal() {
        var m = Fixture.quadCube(4)
        let original = m
        let ring = CageLoops.edgeRing(m, CageTestKit.vid(m, -0.5, 0, -1), CageTestKit.vid(m, 0, 0, -1))!
        let loop = CageLoops.insertLoop(&m, ring: ring)!
        let map = CageLoops.dissolve(&m, loop: loop)
        #expect(m.faceCount == original.faceCount && CageTestKit.allQuads(m))
        #expect(m.vertexCount == original.vertexCount)
        #expect(map.count == 98 + 16)
        for v in loop.vertices { #expect(map[Int(v)] == -1) }
        #expect(CageTestKit.edgeFaceCounts(m) == (2, 2) && CageTestKit.noRepeats(m))

        var g = CageTestKit.openGrid()
        let gr = CageLoops.edgeRing(g, 24, 25)!
        let gl = CageLoops.insertLoop(&g, ring: gr)!
        CageLoops.dissolve(&g, loop: gl)
        #expect(g.faceCount == 36 && CageTestKit.allQuads(g) && g.vertexCount == 49)

        // an existing interior loop of the grid dissolves into quads too
        var h = CageTestKit.openGrid()
        let hl = CageLoops.edgeLoop(h, 24, 25)!
        CageLoops.dissolve(&h, loop: hl)
        #expect(h.faceCount == 30 && CageTestKit.allQuads(h))
    }

    @Test func ringStopsAtPoles() {
        // slab at the cube's end: its ring crosses the cube edges, whose corner vertices are poles
        var m = Fixture.quadCube(6)
        let t: Float = -2.0 / 3.0
        let a = CageTestKit.vid(m, -1, 0, -1), b = CageTestKit.vid(m, t, 0, -1)
        let full = CageLoops.edgeRing(m, a, b, stopAtPoles: false)!
        #expect(full.closed && full.faces.count == 24)
        let ring = CageLoops.edgeRing(m, a, b)!
        #expect(!ring.closed && ring.faces.count == 6 && ring.edges.count == 14)
        #expect(ring.faces.count < full.faces.count)
        let before = m.faceCount
        let loop = CageLoops.insertLoop(&m, ring: ring)!
        #expect(!loop.closed && loop.vertices.count == 7)
        #expect(m.faceCount == before + 6)
        var pentagons = 0
        for f in 0..<m.faceCount where m.faceSize(f) == 5 { pentagons += 1 }
        #expect(pentagons == 2)
        #expect(CageTestKit.edgeFaceCounts(m) == (2, 2))
        let st = CageEdit.stats(m)
        #expect(st.nonManifoldEdges == 0 && st.boundaryEdges == 0 && CageTestKit.noRepeats(m))
        // directed edges are unique: no edge used twice the same way
        var dk = [UInt64]()
        for f in 0..<m.faceCount {
            let s0 = Int(m.faceStart[f]), n = m.faceSize(f)
            for k in 0..<n { dk.append(UInt64(UInt32(m.faceVerts[s0 + k])) << 32 | UInt64(UInt32(m.faceVerts[s0 + (k + 1) % n]))) }
        }
        dk.sort()
        for i in 1..<dk.count { #expect(dk[i] != dk[i - 1]) }
        // clicking an edge that touches a pole still cuts outward from it
        let c = CageTestKit.vid(m, -1, 1, -1)
        _ = c
        let m2 = Fixture.quadCube(6)
        let corner = CageTestKit.vid(m2, -1, 1, -1), next = CageTestKit.vid(m2, t, 1, -1)
        let r2 = CageLoops.edgeRing(m2, corner, next)!
        #expect(r2.faces.count >= 1)
    }

    @Test func ringStopTiming() {
        let m = Fixture.quadCube(58)
        let a = CageTestKit.vid(m, -1, 0, -1), b = CageTestKit.vid(m, -1 + 2.0 / 58, 0, -1)
        let t0 = Date()
        let r = CageLoops.edgeRing(m, a, b, stopAtPoles: true)
        let t1 = Date()
        let r2 = CageLoops.edgeRing(m, CageTestKit.vid(m, 0, 0, -1), CageTestKit.vid(m, 2.0 / 58, 0, -1))
        let t2 = Date()
        print("[perf] edgeRing stopAtPoles on \(m.faceCount) quads: end slab \(String(format: "%.1f", t1.timeIntervalSince(t0) * 1000)) ms (\(r?.faces.count ?? 0) faces), middle \(String(format: "%.1f", t2.timeIntervalSince(t1) * 1000)) ms (\(r2?.faces.count ?? 0) faces)")
        #expect(r?.closed == false && r2?.closed == true)
        #expect(t2.timeIntervalSince(t0) * 1000 < 2000)
    }

    @Test func timing() {
        var m = Fixture.quadCube(58)
        let a = CageTestKit.vid(m, 0, 0, -1), b = CageTestKit.vid(m, 2.0 / 58, 0, -1)
        let t0 = Date()
        let ring = CageLoops.edgeRing(m, a, b)
        let t1 = Date()
        let loop = CageLoops.insertLoop(&m, ring: ring!)
        let t2 = Date()
        let l = CageLoops.edgeLoop(m, a, loop!.vertices[0])
        let t3 = Date()
        print("[perf] edgeRing on \(Fixture.quadCube(58).faceCount) quads: \(String(format: "%.1f", t1.timeIntervalSince(t0) * 1000)) ms, insertLoop (\(loop?.vertices.count ?? 0) verts): \(String(format: "%.1f", t2.timeIntervalSince(t1) * 1000)) ms, edgeLoop: \(String(format: "%.1f", t3.timeIntervalSince(t2) * 1000)) ms")
        #expect(ring?.closed == true && loop?.closed == true && l != nil)
        #expect(t2.timeIntervalSince(t0) * 1000 < 2000)
    }
}
