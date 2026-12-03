import Testing
import Foundation
import simd
@testable import Retopo

@Suite("Cage draw")
struct CageDrawTests {
    /// No directed edge is used twice (the cage is consistently wound).
    static func directedUnique(_ m: PolyMesh) -> Bool {
        var keys = [UInt64]()
        for f in 0..<m.faceCount {
            let s = Int(m.faceStart[f]), e = Int(m.faceStart[f + 1])
            for i in s..<e { keys.append(CageLoops.dkey(m.faceVerts[i], m.faceVerts[i + 1 < e ? i + 1 : s])) }
        }
        keys.sort()
        for i in 1..<max(1, keys.count) where keys[i] == keys[i - 1] { return false }
        return true
    }

    static func newellZ(_ m: PolyMesh, _ f: Int) -> Float {
        let s = Int(m.faceStart[f]), e = Int(m.faceStart[f + 1])
        var z: Float = 0
        for i in s..<e {
            let p = m.position(Int(m.faceVerts[i])), q = m.position(Int(m.faceVerts[i + 1 < e ? i + 1 : s]))
            z += (p.x - q.x) * (p.y + q.y)
        }
        return z
    }

    /// Unit square strip: vertices (x, 0), (x, 1) for x in 0...2 -> ids 0..5 as bottom/top pairs, no faces.
    static func points(_ xy: [(Float, Float)]) -> PolyMesh {
        var m = PolyMesh()
        for p in xy { CageDraw.addVertex(&m, SIMD3(p.0, p.1, 0)) }
        return m
    }

    @Test func quadWindsToNormal() {
        var m = Self.points([(0, 0), (1, 0), (1, 1), (0, 1)])
        let up = SIMD3<Float>(0, 0, 1)
        #expect(CageDraw.addFace(&m, [0, 1, 2, 3], normal: up) == 0)
        #expect(Self.newellZ(m, 0) > 0)
        var m2 = Self.points([(0, 0), (1, 0), (1, 1), (0, 1)])
        #expect(CageDraw.addFace(&m2, [3, 2, 1, 0], normal: up) == 0)   // clockwise as given: reversed
        #expect(Self.newellZ(m2, 0) > 0)
        var m3 = Self.points([(0, 0), (1, 0), (1, 1), (0, 1)])
        CageDraw.addFace(&m3, [0, 1, 2, 3], normal: -up)
        #expect(Self.newellZ(m3, 0) < 0)
    }

    @Test func secondQuadWindsAgainstFirst() {
        var m = Self.points([(0, 0), (1, 0), (1, 1), (0, 1), (2, 0), (2, 1)])
        CageDraw.addFace(&m, [0, 1, 2, 3], normal: SIMD3(0, 0, 1))
        // (1, 2, 5, 4) runs 1->2 like the first face: it must be reversed
        #expect(CageDraw.addFace(&m, [1, 2, 5, 4], normal: nil) == 1)
        #expect(Self.directedUnique(m))
        #expect(Self.newellZ(m, 1) > 0)
        let s = CageEdit.stats(m)
        #expect(s.quads == 2 && s.nonManifoldEdges == 0 && s.boundaryEdges == 6)
        // neighbours win over a normal that disagrees
        var m2 = Self.points([(0, 0), (1, 0), (1, 1), (0, 1), (2, 0), (2, 1)])
        CageDraw.addFace(&m2, [0, 1, 2, 3], normal: SIMD3(0, 0, 1))
        #expect(CageDraw.addFace(&m2, [2, 1, 4, 5], normal: SIMD3(0, 0, -1)) == 1)
        #expect(Self.directedUnique(m2))
    }

    @Test func thirdFaceOnEdgeRejected() {
        var m = Self.points([(0, 0), (1, 0), (1, 1), (0, 1), (2, 0), (2, 1), (1.5, 3), (0.5, 3)])
        CageDraw.addFace(&m, [0, 1, 2, 3], normal: nil)
        CageDraw.addFace(&m, [1, 2, 5, 4], normal: nil)
        let before = m
        #expect(CageDraw.addFace(&m, [1, 2, 6, 7], normal: nil) == nil)
        #expect(m == before)
    }

    @Test func badIdsRejected() {
        var m = Self.points([(0, 0), (1, 0), (1, 1), (0, 1)])
        let before = m
        #expect(CageDraw.addFace(&m, [0, 1, 1, 2], normal: nil) == nil)
        #expect(CageDraw.addFace(&m, [0, 1, 9], normal: nil) == nil)
        #expect(CageDraw.addFace(&m, [0, -1, 2], normal: nil) == nil)
        #expect(CageDraw.addFace(&m, [0, 1], normal: nil) == nil)
        #expect(m == before)
        #expect(CageDraw.addFace(&m, [0, 1, 2], normal: nil) == 0)   // a triangle is fine
    }

    @Test func boundaryEdgeQuery() {
        var m = Self.points([(0, 0), (1, 0), (1, 1), (0, 1), (2, 0), (2, 1)])
        CageDraw.addFace(&m, [0, 1, 2, 3], normal: nil)
        #expect(CageDraw.isBoundaryEdge(m, 0, 1) && CageDraw.isBoundaryEdge(m, 1, 0))
        #expect(CageDraw.isBoundaryEdge(m, 1, 2))
        CageDraw.addFace(&m, [1, 2, 5, 4], normal: nil)
        #expect(!CageDraw.isBoundaryEdge(m, 1, 2))
        #expect(!CageDraw.isBoundaryEdge(m, 0, 2))   // not an edge
        #expect(CageDraw.isBoundaryEdge(m, 4, 5))
    }

    @Test func extrudeContinuesSurface() {
        var m = Self.points([(0, 0), (1, 0), (1, 1), (0, 1)])
        CageDraw.addFace(&m, [0, 1, 2, 3], normal: SIMD3(0, 0, 1))
        let r = CageDraw.extrude(&m, 0, 1, pa: SIMD3(0, -1, 0), pb: SIMD3(1, -1, 0))
        #expect(r != nil)
        #expect(r?.face == 1 && r?.na == 4 && r?.nb == 5)
        #expect(Self.directedUnique(m))
        #expect(Self.newellZ(m, 1) > 0)
        let s = CageEdit.stats(m)
        #expect(s.quads == 2 && s.nonManifoldEdges == 0 && s.boundaryEdges == 6)
        // the other direction too
        var m2 = Self.points([(0, 0), (1, 0), (1, 1), (0, 1)])
        CageDraw.addFace(&m2, [0, 1, 2, 3], normal: SIMD3(0, 0, 1))
        #expect(CageDraw.extrude(&m2, 1, 0, pa: SIMD3(1, -1, 0), pb: SIMD3(0, -1, 0)) != nil)
        #expect(Self.directedUnique(m2) && Self.newellZ(m2, 1) > 0)
        // an interior or missing edge cannot be extruded
        #expect(CageDraw.extrude(&m, 0, 1, pa: .zero, pb: .zero) == nil)
        #expect(CageDraw.extrude(&m, 0, 2, pa: .zero, pb: .zero) == nil)
    }

    @Test func weldClosesGap() {
        // two quads side by side, not sharing vertices; weld the touching edges together
        var m = Self.points([(0, 0), (1, 0), (1, 1), (0, 1), (1, 0), (2, 0), (2, 1), (1, 1)])
        CageDraw.addFace(&m, [0, 1, 2, 3], normal: SIMD3(0, 0, 1))
        CageDraw.addFace(&m, [4, 5, 6, 7], normal: SIMD3(0, 0, 1))
        let r1 = CageDraw.weld(&m, 4, into: 1)
        #expect(r1.merged == 1 && r1.map[4] == 1 && m.vertexCount == 7)
        let r2 = CageDraw.weld(&m, r1.map[7], into: r1.map[2])
        #expect(m.vertexCount == 6 && m.faceCount == 2)
        #expect(r2.merged == r1.map[2])
        #expect(CageSessionTests.noRepeats(m))
        let s = CageEdit.stats(m)
        #expect(s.nonManifoldEdges == 0 && s.boundaryEdges == 6)
        // v == w or invalid: nothing changes
        let before = m
        let r3 = CageDraw.weld(&m, 2, into: 2)
        #expect(m == before && r3.map == [0, 1, 2, 3, 4, 5])
        CageDraw.weld(&m, 2, into: 99)
        #expect(m == before)
    }
}
