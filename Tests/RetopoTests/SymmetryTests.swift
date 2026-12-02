import Foundation
import Testing
import simd
@testable import Retopo

@Suite struct SymmetryTests {
    /// A sphere bent so it is mirror-symmetric only about x = 0.2: egg-shaped along y, leaning forward (+z) on top.
    static func leaningEgg() -> PolyMesh {
        var p = Fixture.sphere(rings: 40, segments: 64)
        for v in 0..<p.vertexCount {
            let y = p.positions[v * 3 + 1]
            if y > 0 { p.positions[v * 3 + 1] = y * 1.5 }
            p.positions[v * 3 + 2] += 0.4 * max(y, 0) * max(y, 0)
            p.positions[v * 3] += 0.2
        }
        return p
    }

    @Test func detectsThePlane() {
        let m = TriMesh(Self.leaningEgg())
        let index = SurfaceIndex(positions: m.positions, triangles: m.tris)
        let (plane, errors) = Symmetry.detect(m, index: index)
        print("[info] symmetry errors x/y/z: \(errors.map { String(format: "%.4f", $0) })")
        #expect(plane?.axis == .x)
        #expect(abs((plane?.offset ?? 0) - 0.2) < 0.01)
        #expect(errors[0] < 0.002 && errors[1] > 0.01 && errors[2] > 0.01)
    }

    @Test func cutKeepsOneSide() {
        let m = TriMesh(Fixture.sphere(rings: 30, segments: 48))
        let half = Symmetry.cut(m, plane: .init(axis: .x, offset: 0.1), snap: 1e-4)
        var minX = Float.infinity
        for v in 0..<half.vertexCount { minX = min(minX, half.positions[v * 3]) }
        #expect(minX >= 0.1 - 1e-6)
        // every border vertex lies on the plane
        var border = 0
        for c in 0..<half.tris.count where half.opposite[c] < 0 {
            let v = Int(half.tris[Int(TriMesh.next(Int32(c)))])
            #expect(abs(half.positions[v * 3] - 0.1) < 1e-6)
            border += 1
        }
        #expect(border > 20)
    }

    @Test func remeshIsSymmetric() {
        var o = RemeshOptions()
        o.targetFaces = 800
        o.autoSymmetry = true
        o.field.useGPU = false
        let t0 = Date()
        let (m, r) = QuadRemesher.remesh(Self.leaningEgg(), options: o)
        print(String(format: "[perf] symmetric remesh: %d faces, seam %d, %.2f s", m.faceCount, r.seamVertices, Date().timeIntervalSince(t0)))
        #expect(r.symmetry == .x)
        #expect(r.seamVertices > 10)
        #expect(abs(m.faceCount - 800) < 160)
        // every vertex has a mirror image among the vertices
        let pts = m.positions
        var mirrored = pts
        var i = 0
        while i < mirrored.count { mirrored[i] = 2 * r.symmetryOffset - mirrored[i]; i += 3 }
        var worst: Float = 0
        for v in 0..<m.vertexCount {
            let q = SIMD3<Float>(mirrored[v * 3], mirrored[v * 3 + 1], mirrored[v * 3 + 2])
            var best = Float.infinity
            for u in 0..<m.vertexCount {
                best = min(best, simd_distance_squared(q, SIMD3(pts[u * 3], pts[u * 3 + 1], pts[u * 3 + 2])))
            }
            worst = max(worst, best.squareRoot())
        }
        print("[info] worst mirror mismatch \(worst) (quad size \(r.scale))")
        #expect(worst < 0.01 * r.scale)
        // closed: no open edges
        var und = [UInt64: Int]()
        for f in 0..<m.faceCount {
            let s = Int(m.faceStart[f]), e = Int(m.faceStart[f + 1])
            for k in s..<e {
                let a = m.faceVerts[k], b = m.faceVerts[k + 1 == e ? s : k + 1]
                und[UInt64(UInt32(min(a, b))) << 32 | UInt64(UInt32(max(a, b))), default: 0] += 1
            }
        }
        #expect(und.values.allSatisfy { $0 == 2 })
    }
}
