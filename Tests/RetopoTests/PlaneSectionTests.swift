import Testing
import simd
@testable import Retopo

@Suite("Plane section")
struct PlaneSectionTests {
    /// Unit cube [o, o + 1]^3 as 12 triangles with 8 shared vertices, appended to `positions` / `tris`.
    static func addCube(_ positions: inout [Float], _ tris: inout [Int32], offset o: SIMD3<Float>) {
        let base = Int32(positions.count / 3)
        for i in 0..<8 {
            positions += [o.x + Float(i & 1), o.y + Float((i >> 1) & 1), o.z + Float((i >> 2) & 1)]
        }
        let quads: [[Int32]] = [[0, 1, 3, 2], [4, 6, 7, 5], [0, 4, 5, 1], [2, 3, 7, 6], [0, 2, 6, 4], [1, 5, 7, 3]]
        for q in quads {
            tris += [base + q[0], base + q[1], base + q[2], base + q[0], base + q[2], base + q[3]]
        }
    }

    @Test func cubeGivesOneClosedLoop() {
        var pos = [Float](), tris = [Int32]()
        Self.addCube(&pos, &tris, offset: .zero)
        let loops = PlaneSection.section(positions: pos, triangles: tris, point: SIMD3(0, 0, 0.5), normal: SIMD3(0, 0, 1))
        #expect(loops.count == 1)
        #expect((loops.first?.count ?? 0) >= 4)
        for p in loops.first ?? [] { #expect(abs(p.z - 0.5) < 1e-4) }
    }

    @Test func nearestLoopPicksTheCloserOne() {
        var pos = [Float](), tris = [Int32]()
        Self.addCube(&pos, &tris, offset: .zero)
        Self.addCube(&pos, &tris, offset: SIMD3(5, 0, 0))
        let loops = PlaneSection.section(positions: pos, triangles: tris, point: SIMD3(0, 0, 0.5), normal: SIMD3(0, 0, 1))
        #expect(loops.count == 2)
        #expect(PlaneSection.nearestLoop(loops, to: SIMD3(0.4, 0.5, 0.5)).map { loops[$0].allSatisfy { $0.x < 2 } } == true)
        #expect(PlaneSection.nearestLoop(loops, to: SIMD3(5.6, 0.5, 0.5)).map { loops[$0].allSatisfy { $0.x > 3 } } == true)
        #expect(PlaneSection.nearestLoop([], to: .zero) == nil)
        #expect(PlaneSection.nearestLoop([[SIMD3(0, 0, 0), SIMD3(1, 0, 0)]], to: .zero) == nil)
    }

    @Test func weldMergesSeamVertices() {
        // two triangles with duplicated vertices at the same positions
        let pos: [Float] = [0, 0, 0, 1, 0, 0, 0, 1, 0, 1, 0, 0, 0, 1, 0, 1, 1, 0]
        let w = PlaneSection.weld(positions: pos, triangles: [0, 1, 2, 3, 5, 4])
        #expect(w == [0, 1, 2, 1, 5, 2])
    }
}
