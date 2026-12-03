import Testing
import Foundation
import simd
@testable import Retopo

@Suite("Cage mirror")
struct CageMirrorTests {
    static let plane = Symmetry.Plane(axis: .x, offset: 0)

    @Test func partnersOnCube() {
        let m = Fixture.quadCube(4)
        let p = CageMirror.partners(m.positions, plane: Self.plane, tolerance: 1e-3)
        #expect(p.count == m.vertexCount)
        for v in 0..<m.vertexCount {
            #expect(p[v] >= 0)
            let q = m.position(v), r = m.position(Int(p[v]))
            #expect(abs(q.x + r.x) < 1e-5 && abs(q.y - r.y) < 1e-5 && abs(q.z - r.z) < 1e-5)
            #expect(p[Int(p[v])] == Int32(v))
            if abs(q.x) < 1e-5 { #expect(p[v] == Int32(v)) } else { #expect(p[v] != Int32(v)) }
        }
    }

    @Test func partnersMissingAndOffset() {
        var m = Fixture.quadCube(4)
        let p0 = CageMirror.partners(m.positions, plane: Symmetry.Plane(axis: .y, offset: 0.5), tolerance: 1e-3)
        // y = 0.5 is a vertex row: partner of y = -1 would be y = 2: none
        let v = Int(CageTestKit.vid(m, 0.5, -1, 0.5))
        #expect(p0[v] == -1)
        // a vertex nudged beyond tolerance loses its partner
        let a = Int(CageTestKit.vid(m, -1, 0.5, 0.5))
        m.positions[a * 3 + 1] += 0.01
        let p = CageMirror.partners(m.positions, plane: Self.plane, tolerance: 1e-3)
        #expect(p[a] == -1)
    }

    @Test func reflectAndMirrored() {
        let plane = Symmetry.Plane(axis: .z, offset: 1)
        #expect(CageMirror.reflect(SIMD3(1, 2, 3), plane) == SIMD3(1, 2, -1))
        let m = Fixture.quadCube(4)
        let part = CageMirror.partners(m.positions, plane: Self.plane, tolerance: 1e-3)
        let a = CageTestKit.vid(m, -1, 0.5, 0.5)
        let b = part[Int(a)]
        // one side only: the partner is added at the reflected position
        let r = CageMirror.mirrored(ids: [a], positions: [-1.3, 0.5, 0.7], partners: part, plane: Self.plane)
        #expect(r.ids == [a, b])
        #expect(r.positions == [-1.3, 0.5, 0.7, 1.3, 0.5, 0.7])
        // both sides in ids: nothing added
        let both = CageMirror.mirrored(ids: [a, b], positions: [-1.3, 0.5, 0.7, 1.4, 0.5, 0.7], partners: part, plane: Self.plane)
        #expect(both.ids == [a, b] && both.positions == [-1.3, 0.5, 0.7, 1.4, 0.5, 0.7])
        // a vertex on the plane stays on it
        let c = CageTestKit.vid(m, 0, 1, 0.5)
        let s = CageMirror.mirrored(ids: [c], positions: [0.3, 1, 0.5], partners: part, plane: Self.plane)
        #expect(s.ids == [c] && s.positions == [0, 1, 0.5])
        // no partner: unchanged
        let none = CageMirror.mirrored(ids: [3], positions: [1, 2, 3], partners: [-1, -1, -1, -1], plane: Self.plane)
        #expect(none.ids == [3] && none.positions == [1, 2, 3])
    }

    @Test func timing() {
        let m = Fixture.quadCube(58)
        let t0 = Date()
        let p = CageMirror.partners(m.positions, plane: Self.plane, tolerance: 1e-3)
        let ms = Date().timeIntervalSince(t0) * 1000
        var missing = 0
        for x in p where x < 0 { missing += 1 }
        print("[perf] CageMirror.partners on \(m.vertexCount) vertices: \(String(format: "%.1f", ms)) ms, unmatched \(missing)")
        #expect(missing == 0)
        #expect(ms < 2000)
    }
}
