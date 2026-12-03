import Testing
import Foundation
import simd
@testable import Retopo

@Suite("Cage edit")
struct CageEditTests {
    static func grid(_ n: Int) -> PolyMesh {
        var m = PolyMesh()
        for j in 0...n { for i in 0...n { m.positions += [Float(i), Float(j), 0] } }
        for j in 0..<n { for i in 0..<n {
            let a = Int32(j * (n + 1) + i)
            m.appendFace([a, a + 1, a + Int32(n) + 2, a + Int32(n) + 1])
        } }
        return m
    }

    @Test func statsOnQuadCube() {
        let s = CageEdit.stats(Fixture.quadCube(4))
        #expect(s.faces == 96 && s.quads == 96 && s.vertices == 98 && s.poles == 8)
        #expect(s.boundaryEdges == 0 && s.nonManifoldEdges == 0 && s.triangles == 0 && s.ngons == 0)
    }

    @Test func edgesOnCube() {
        let e = CageEdit.edges(Fixture.quadCube(4))
        #expect(e.pairs.count == 2 * 192 && e.boundary.count == 192)
        #expect(!e.boundary.contains(true) && !e.nonManifold.contains(true))
        for i in 0..<192 { #expect(e.pairs[2 * i] < e.pairs[2 * i + 1]) }
        let (val, bnd) = CageEdit.valence(Fixture.quadCube(4))
        #expect(val.filter { $0 == 3 }.count == 8 && !bnd.contains(true))
    }

    @Test func deleteOneFace() {
        var m = Fixture.quadCube(4)
        let map = CageEdit.deleteFaces(&m, [10])
        let s = CageEdit.stats(m)
        #expect(s.boundaryEdges == 4 && s.vertices == 98 && s.faces == 95)
        #expect(map.count == 98 && !map.contains(-1))
    }

    @Test func deleteVertex() {
        var m = Fixture.quadCube(4)
        // an interior (valence 4) vertex has 4 faces
        let v = Int32((0..<m.vertexCount).first { CageEdit.valence(m).valence[$0] == 4 }!)
        let map = CageEdit.deleteVertices(&m, [v])
        #expect(m.faceCount == 92)
        #expect(map[Int(v)] == -1 && m.vertexCount == 97)
        #expect(m.faceVerts.allSatisfy { $0 >= 0 && Int($0) < m.vertexCount })
    }

    @Test func mergeAdjacentVertices() {
        var m = Self.grid(3)   // 4x4 vertices
        // vertices 5 and 6 share an edge, in faces (1,1) and (1,0)... (row 1: faces 3,4,5; face 4 uses 5,6)
        let (merged, map) = CageEdit.merge(&m, [5, 6])
        #expect(merged == 5 && map[6] == -1 && m.vertexCount == 15)
        #expect(m.faceCount == 9)
        let s = CageEdit.stats(m)
        #expect(s.triangles == 2 && s.quads == 7)
        for f in 0..<m.faceCount {
            let vs = Array(m.faceVerts[Int(m.faceStart[f])..<Int(m.faceStart[f + 1])])
            #expect(Set(vs).count == vs.count)
        }
        #expect(m.position(Int(merged)) == SIMD3(1.5, 1, 0))
        var m2 = Self.grid(3)
        _ = CageEdit.merge(&m2, [5, 6], at: SIMD3(9, 9, 9))
        #expect(m2.position(5) == SIMD3(9, 9, 9))
    }

    @Test func mergeThenCompactIsConsistent() {
        var m = Self.grid(4)
        let before = m
        let (_, map) = CageEdit.merge(&m, [6, 7, 12, 13])
        let again = CageEdit.compact(&m)
        #expect(again == (0..<Int32(m.vertexCount)).map { $0 })
        #expect(m.faceVerts.allSatisfy { Int($0) < m.vertexCount && $0 >= 0 })
        #expect(map.count == before.vertexCount)
        #expect(m.positions.count == m.vertexCount * 3)
        // fewer than 2 ids: no change
        var m2 = before
        let r = CageEdit.merge(&m2, [3])
        #expect(m2 == before && r.merged == 3)
        #expect(CageEdit.merge(&m2, [-4, 999]).merged == -1)
    }

    @Test func moveAndSnap() {
        var m = Self.grid(2)
        CageEdit.move(&m, [4, 99, 0], to: [5, 5, 5, 1, 1, 1, 7, 7, 7])
        #expect(m.position(4) == SIMD3(5, 5, 5) && m.position(0) == SIMD3(7, 7, 7))

        let sphere = Fixture.sphere(rings: 120, segments: 240)
        let surface = SurfaceIndex(positions: sphere.positions, triangles: sphere.triangulated())
        var c = Fixture.quadCube(4)
        let ids: [Int32] = [0, 1, 2]
        let untouched = c.position(50)
        CageEdit.snap(&c, ids, to: surface)
        for v in ids { #expect(abs(length(c.position(Int(v))) - 1) < 1e-3) }
        #expect(c.position(50) == untouched)
        CageEdit.snap(&c, nil, to: surface)
        for v in 0..<c.vertexCount { #expect(abs(length(c.position(v)) - 1) < 1e-3) }
    }

    @Test func deterministic() {
        func run() -> PolyMesh {
            var m = Fixture.quadCube(6)
            CageEdit.deleteFaces(&m, [3, 40, 41])
            CageEdit.merge(&m, [10, 11, 20])
            CageEdit.deleteVertices(&m, [60])
            return m
        }
        #expect(run() == run())
    }

    @Test func timing() {
        let m = Fixture.quadCube(58)
        #expect(m.faceCount == 6 * 58 * 58)
        let t0 = Date()
        let s = CageEdit.stats(m)
        let t1 = Date()
        let e = CageEdit.edges(m)
        let t2 = Date()
        print(String(format: "[perf] cage stats %.1f ms, edges %.1f ms (%d faces, %d edges)",
                     t1.timeIntervalSince(t0) * 1000, t2.timeIntervalSince(t1) * 1000, s.faces, e.boundary.count))
        #expect(t2.timeIntervalSince(t0) * 1000 < 2000)
        #expect(s.poles == 8)
    }
}
