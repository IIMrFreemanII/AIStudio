import Testing
import simd
@testable import Retopo

@Suite("Contour tube") struct ContourTubeTests {
    /// Rings cut by planes through an eye point (tilted differently per height) still line up: straight columns.
    @Test func columnsStayStraightOnACylinder() {
        // cylinder along y, radius 0.3, height 2, 48 around, 20 rows, triangulated
        var pos = [Float](); var tri = [Int32]()
        let na = 48, nr = 20
        for r in 0...nr { for a in 0..<na {
            let t = Float(a) / Float(na) * 2 * .pi
            pos += [0.3 * cos(t), Float(r) / Float(nr) * 2 - 1, 0.3 * sin(t)]
        } }
        for r in 0..<nr { for a in 0..<na {
            let i0 = Int32(r * na + a), i1 = Int32(r * na + (a + 1) % na), i2 = i0 + Int32(na), i3 = i1 + Int32(na)
            tri += [i0, i2, i1, i1, i2, i3]
        } }
        let eye = SIMD3<Float>(0.4, 0.3, 3)
        var s = CageSession(cage: PolyMesh())
        var first: [Float] = []
        for y in [Float(0.5), 0.25, 0, -0.25] {
            let d0 = simd_normalize(SIMD3(-1, y, 0) - eye), d1 = simd_normalize(SIMD3(1, y, 0) - eye)
            let loops = PlaneSection.section(positions: pos, triangles: tri, point: eye, normal: simd_normalize(simd_cross(d0, d1)))
            guard let i = PlaneSection.nearestLoop(loops, to: SIMD3(0, y, 0.3)) else { Issue.record("no loop"); return }
            var flat = [Float](); for p in loops[i] { flat += [p.x, p.y, p.z] }
            _ = s.addContour(flat, count: 8, surface: nil)
            let ang = s.contourRing.map { v -> Float in let p = s.cage.position(Int(v)); return atan2(p.z, p.x) * 180 / .pi }
            if first.isEmpty { first = ang; continue }
            for j in 0..<ang.count {
                var d = abs(ang[j] - first[j]); if d > 180 { d = 360 - d }
                #expect(d < 2, "ring at y \(y), vertex \(j): \(ang[j])° vs \(first[j])°")
            }
        }
    }
}
