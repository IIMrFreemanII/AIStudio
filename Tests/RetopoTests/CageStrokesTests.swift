import Testing
import Foundation
import simd
@testable import Retopo

@Suite("Cage strokes")
struct CageStrokesTests {
    static func newell(_ m: PolyMesh, _ f: Int) -> SIMD3<Float> {
        let s = Int(m.faceStart[f]), e = Int(m.faceStart[f + 1])
        var n = SIMD3<Float>.zero
        for i in s..<e {
            let p = m.position(Int(m.faceVerts[i])), q = m.position(Int(m.faceVerts[i + 1 < e ? i + 1 : s]))
            n += SIMD3((p.y - q.y) * (p.z + q.z), (p.z - q.z) * (p.x + q.x), (p.x - q.x) * (p.y + q.y))
        }
        return n
    }

    static func centroid(_ m: PolyMesh, _ f: Int) -> SIMD3<Float> {
        let s = Int(m.faceStart[f]), e = Int(m.faceStart[f + 1])
        var c = SIMD3<Float>.zero
        for i in s..<e { c += m.position(Int(m.faceVerts[i])) }
        return c / Float(e - s)
    }

    /// Every undirected edge is used by at most two faces.
    static func edgesAtMostTwice(_ m: PolyMesh) -> Bool {
        var keys = [UInt64]()
        for f in 0..<m.faceCount {
            let s = Int(m.faceStart[f]), e = Int(m.faceStart[f + 1])
            for i in s..<e { keys.append(CageLoops.ukey(m.faceVerts[i], m.faceVerts[i + 1 < e ? i + 1 : s])) }
        }
        keys.sort()
        var run = 1
        for i in 1..<max(1, keys.count) {
            run = keys[i] == keys[i - 1] ? run + 1 : 1
            if run > 2 { return false }
        }
        return true
    }

    // MARK: resampling

    @Test func resampleCountsAndEnds() {
        let line: [Float] = [0, 0, 0, 1, 0, 0, 4, 0, 0]
        let r = CageStrokes.resample(line, spacing: 1)
        #expect(r.count == 15)
        #expect(Array(r[0..<3]) == [0, 0, 0])
        #expect(Array(r[12..<15]) == [4, 0, 0])
        for i in 0..<5 { #expect(abs(r[i * 3] - Float(i)) < 1e-5) }
        #expect(CageStrokes.resample(line, spacing: 3).count == 6)   // round(1.33) + 1 = 2 points
        #expect(CageStrokes.resample(line, spacing: 100).count == 6)
        #expect(CageStrokes.resample([], spacing: 1).isEmpty)
        #expect(CageStrokes.resample([1, 2, 3], spacing: 1) == [1, 2, 3])
        #expect(CageStrokes.resample([1, 2, 3, 1, 2, 3], spacing: 1) == [1, 2, 3])
    }

    @Test func resampleClosedCount() {
        let sq: [Float] = [0, 0, 0, 2, 0, 0, 2, 2, 0, 0, 2, 0]
        let r = CageStrokes.resampleClosed(sq, count: 8)
        #expect(r.count == 24)
        #expect(Array(r[0..<3]) == [0, 0, 0])
        #expect(abs(r[3] - 1) < 1e-5 && abs(r[4]) < 1e-5)   // second point: 1 along the first side
        #expect(CageStrokes.resampleClosed(sq, count: 1).count == 9)   // clamped to 3
    }

    // MARK: strip

    @Test func stripAlongX() {
        var m = PolyMesh()
        let r = CageStrokes.strip(&m, stroke: [0, 0, 0, 4, 0, 0], normals: [0, 0, 1, 0, 0, 1], width: 1, startEdge: nil)
        #expect(r.faces == 4)
        #expect(m.faceCount == 4 && m.vertexCount == 10)
        #expect(r.left.count == 5 && r.right.count == 5)
        for f in 0..<4 {
            let n = Self.newell(m, f)
            #expect(n.z > 0 && abs(n.x) < 1e-5 && abs(n.y) < 1e-5)
        }
        #expect(abs(m.position(Int(r.left[0])).y - 0.5) < 1e-5)
        #expect(abs(m.position(Int(r.right[0])).y + 0.5) < 1e-5)
    }

    @Test func stripTooShortLeavesMeshAlone() {
        var m = PolyMesh()
        let r = CageStrokes.strip(&m, stroke: [0, 0, 0, 0, 0, 0], normals: [0, 0, 1, 0, 0, 1], width: 1, startEdge: nil)
        #expect(r.faces == 0 && m.vertexCount == 0)
    }

    @Test func stripFromBorderEdgeSharesIt() {
        var m = PatchFillTests.grid(3, removed: [])
        let nv = m.vertexCount, nf = m.faceCount
        let r = CageStrokes.strip(&m, stroke: [0.2, 3, 0, 0.5, 6, 0], normals: [0, 0, 1, 0, 0, 1], width: 5, startEdge: (12, 13))
        #expect(r.faces == 3)
        #expect(Set([r.left[0], r.right[0]]) == [12, 13])
        #expect(r.left[0] == 12)
        #expect(m.vertexCount == nv + 6 && m.faceCount == nf + 3)
        #expect(CageDrawTests.directedUnique(m))
        #expect(abs(m.position(Int(r.left[1])).y - 4) < 1e-4)
    }

    // MARK: boundary walks

    @Test func boundaryLoopOfHole() {
        let m = PatchFillTests.grid(3, removed: [4])
        let l = CageStrokes.boundaryLoop(m, 5, 6)
        #expect(l?.closed == true)
        #expect(l?.verts.count == 4)
        #expect(Set(l?.verts ?? []) == [5, 6, 9, 10])
        // face direction: the face below has 5→6 along its top edge reversed, so the loop never runs against faces
        let keys = QuadExtract.directedKeys(m)
        let verts = l!.verts
        for i in 0..<4 {
            #expect(keys.contains(CageLoops.dkey(verts[i], verts[(i + 1) % 4])))
        }
        // interior edge between two faces
        #expect(CageStrokes.boundaryLoop(m, 1, 5) == nil)
        // the outer border is another loop
        let outer = CageStrokes.boundaryLoop(m, 0, 1)
        #expect(outer?.closed == true && outer?.verts.count == 12)
    }

    @Test func borderChainsPartialAndFull() {
        let m = PatchFillTests.grid(3, removed: [])
        var sel = [Bool](repeating: false, count: m.vertexCount)
        for v in [0, 1, 2] { sel[v] = true }
        let chains = CageStrokes.borderChains(m, selected: sel)
        #expect(chains.count == 1)
        #expect(chains[0].closed == false)
        #expect(chains[0].verts == [0, 1, 2])
        let full = CageStrokes.borderChains(m, selected: PatchFillTests.border(3))
        #expect(full.count == 1 && full[0].closed && full[0].verts.count == 12)
        sel = [Bool](repeating: false, count: m.vertexCount)
        for v in [0, 1, 2, 13, 14, 15] { sel[v] = true }
        let two = CageStrokes.borderChains(m, selected: sel)
        #expect(two.count == 2 && two[0].verts.min() == 0 && two[1].verts.min() == 13)
    }

    // MARK: bridge

    @Test func bridgeEqualClosedRings() {
        let n = 8
        // b: rotated by 3 and reversed
        var pb = [Float]()
        for j in 0..<n {
            let i = ((3 - j) % n + n) % n
            let a = 2 * Float.pi * Float(i) / Float(n)
            pb += [cos(a), sin(a), 1]
        }
        var m = PolyMesh(positions: PatchFillTests.circle(n, z: 0) + pb)
        let r = CageStrokes.bridge(&m, (0..<8).map { Int32($0) }, (8..<16).map { Int32($0) }, closed: true, segments: 1, surface: nil)
        #expect(r.quads == 8 && r.triangles == 0 && r.rejected == 0)
        #expect(m.faceCount == 8)
        for f in 0..<8 {
            let c = Self.centroid(m, f)
            #expect(simd_dot(Self.newell(m, f), SIMD3(c.x, c.y, 0)) > 0)
        }
        #expect(Self.edgesAtMostTwice(m))
        #expect(CageDrawTests.directedUnique(m))
    }

    @Test func bridgeUnequalClosedRings() {
        var m = PolyMesh(positions: PatchFillTests.circle(8, z: 0) + PatchFillTests.circle(12, z: 1))
        let r = CageStrokes.bridge(&m, (0..<8).map { Int32($0) }, (8..<20).map { Int32($0) }, closed: true, segments: 1, surface: nil)
        #expect(r.rejected == 0)
        #expect(r.quads > 0 && r.triangles > 0)
        #expect(r.quads + r.triangles == m.faceCount)
        let st = PatchFillTests.edgeStats(m)
        #expect(st.duplicates == 0)
        #expect(st.boundary.count == 20)
    }

    @Test func bridgeOpenChainsWithSegments() {
        var pos = [Float]()
        for i in 0..<5 { pos += [Float(i), 0, 0] }
        for i in 0..<5 { pos += [Float(i), 1, 0] }
        var m = PolyMesh(positions: pos)
        let r = CageStrokes.bridge(&m, [0, 1, 2, 3, 4], [5, 6, 7, 8, 9], closed: false, segments: 3, surface: nil)
        #expect(r.quads == 12 && r.rejected == 0)
        #expect(m.vertexCount == 20)
        #expect(CageDrawTests.directedUnique(m))
        // a reversed b gives the same result
        var m2 = PolyMesh(positions: pos)
        let r2 = CageStrokes.bridge(&m2, [0, 1, 2, 3, 4], [9, 8, 7, 6, 5], closed: false, segments: 1, surface: nil)
        #expect(r2.quads == 4)
        for f in 0..<4 { #expect(Self.newell(m2, f).z != 0 && abs(Self.newell(m2, f).z - Self.newell(m2, 0).z) < 1e-5) }
    }

    @Test func bridgeRejectsSharedVertices() {
        var m = PatchFillTests.grid(2, removed: [])
        let before = m
        let r = CageStrokes.bridge(&m, [0, 1, 2], [2, 5, 8], closed: false, segments: 1, surface: nil)
        #expect(r == BridgeResult())
        #expect(m == before)
    }

    @Test func bridgeBetweenGridBorders() {
        var a = PatchFillTests.grid(2, removed: [])
        let b = PatchFillTests.grid(2, removed: [])
        let nvA = Int32(a.vertexCount)
        for i in 0..<b.vertexCount { a.positions += [b.positions[i * 3], b.positions[i * 3 + 1] + 3, 0] }
        for f in 0..<b.faceCount {
            a.appendFace(b.faceVerts[Int(b.faceStart[f])..<Int(b.faceStart[f + 1])].map { $0 + nvA })
        }
        let faces0 = a.faceCount
        // A's top border (y = 2) and B's bottom border (y = 3), each in its own face direction
        let top = CageStrokes.borderChains(a, selected: (0..<a.vertexCount).map { $0 == 6 || $0 == 7 || $0 == 8 })
        let bottom = CageStrokes.borderChains(a, selected: (0..<a.vertexCount).map { $0 == 9 || $0 == 10 || $0 == 11 })
        #expect(top.count == 1 && bottom.count == 1)
        let r = CageStrokes.bridge(&a, top[0].verts, bottom[0].verts, closed: false, segments: 1, surface: nil)
        #expect(r.quads == 2 && r.rejected == 0)
        #expect(a.faceCount == faces0 + 2)
        #expect(CageDrawTests.directedUnique(a))
    }

    // MARK: timing

    @Test func bridgeTiming() {
        var m = PolyMesh(positions: PatchFillTests.circle(256, z: 0) + PatchFillTests.circle(256, z: 1))
        let a = (0..<256).map { Int32($0) }, b = (256..<512).map { Int32($0) }
        let t0 = ContinuousClock.now
        let r = CageStrokes.bridge(&m, a, b, closed: true, segments: 1, surface: nil)
        let ms = PatchFillTests.millis(ContinuousClock.now - t0)
        print("bridge 256 + 256 closed rings: \(ms) ms, quads \(r.quads)")
        #expect(r.quads == 256)
        #expect(ms < 1000)
    }
}
