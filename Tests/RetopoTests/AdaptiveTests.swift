import Foundation
import Testing
import simd
@testable import Retopo

@Suite struct AdaptiveTests {
    /// Mean edge length of the faces whose centre satisfies `inside`, and of the others.
    static func edgeLengths(_ m: PolyMesh, inside: (SIMD3<Float>) -> Bool) -> (inside: Float, outside: Float) {
        var si = 0.0, ni = 0, so = 0.0, no = 0
        for f in 0..<m.faceCount {
            let s = Int(m.faceStart[f]), e = Int(m.faceStart[f + 1])
            var c = SIMD3<Float>()
            for k in s..<e { c += m.position(Int(m.faceVerts[k])) }
            c /= Float(e - s)
            var len = 0.0
            for k in s..<e { len += Double(distance(m.position(Int(m.faceVerts[k])), m.position(Int(m.faceVerts[k + 1 == e ? s : k + 1])))) }
            len /= Double(e - s)
            if inside(c) { si += len; ni += 1 } else { so += len; no += 1 }
        }
        return (Float(si / Double(max(ni, 1))), Float(so / Double(max(no, 1))))
    }

    @Test func resampleFollowsSizes() {
        let tm = TriMesh(Fixture.sphere(rings: 40, segments: 64))
        var o = ResampleOptions()
        o.targetEdgeLength = 0.08
        o.sizes = (0..<tm.vertexCount).map { tm.positions[$0 * 3 + 1] > 0 ? 0.5 : 1 }   // top half: half-length edges
        let t0 = Date()
        let (m, _, sizes) = Resampler.isotropicSized(tm, options: o)
        print(String(format: "[perf] sized resample: %d vertices, %.3f s", m.vertexCount, Date().timeIntervalSince(t0)))
        #expect(sizes.count == m.vertexCount)
        let e = Self.edgeLengths(m.toPolyMesh()) { $0.y > 0.15 }
        let below = Self.edgeLengths(m.toPolyMesh()) { $0.y < -0.15 }
        print("[info] edges top \(e.inside), bottom \(below.inside)")
        #expect(e.inside / below.inside > 0.4 && e.inside / below.inside < 0.65)
    }

    /// A painted stamp: quads there come out about half as long, the count stays near the target.
    @Test func paintedDetail() {
        let sphere = Fixture.sphere(rings: 48, segments: 72)
        var o = RemeshOptions()
        o.targetFaces = 2000
        o.field.useGPU = false
        let c = normalize(SIMD3<Float>(0.3, 0.6, 0.74))
        o.density.paint.append(c, radius: 0.7, factor: 4)
        let t0 = Date()
        let (m, r) = QuadRemesher.remesh(sphere, options: o)
        print(String(format: "[perf] painted remesh: %d faces, %.2f s, sizes %.2f…%.2f, painted %d",
                     m.faceCount, Date().timeIntervalSince(t0), r.density?.minSize ?? 0, r.density?.maxSize ?? 0,
                     r.density?.paintedVertices ?? 0))
        let e = Self.edgeLengths(m) { distance($0, c) < 0.35 }
        let far = Self.edgeLengths(m) { distance($0, c) > 1.2 }
        print("[info] edges near the stamp \(e.inside), far \(far.inside)")
        #expect(abs(m.faceCount - 2000) < 300)
        #expect(e.inside / far.inside < 0.7)
        // still all quads and closed
        var und = [UInt64: Int]()
        for f in 0..<m.faceCount {
            #expect(m.faceSize(f) == 4)
            let s = Int(m.faceStart[f]), en = Int(m.faceStart[f + 1])
            for k in s..<en {
                let a = m.faceVerts[k], b = m.faceVerts[k + 1 == en ? s : k + 1]
                und[UInt64(UInt32(min(a, b))) << 32 | UInt64(UInt32(max(a, b))), default: 0] += 1
            }
        }
        #expect(und.values.allSatisfy { $0 == 2 })
    }
}
