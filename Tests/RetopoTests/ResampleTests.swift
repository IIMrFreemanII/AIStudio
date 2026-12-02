import Foundation
import simd
import Testing
@testable import Retopo

@Suite("Isotropic resampling")
struct ResampleTests {
    static func cleaned(_ m: PolyMesh) -> TriMesh { MeshCleanup.clean(m).mesh }

    static func sphereOpts(_ L: Float) -> ResampleOptions {
        var o = ResampleOptions(); o.targetEdgeLength = L; return o
    }

    @Test func sphereBecomesEven() {
        let input = Self.cleaned(Fixture.sphere(rings: 24, segments: 32))
        let (m, r) = Resampler.isotropic(input, options: Self.sphereOpts(0.08))
        #expect(m.validate() == nil)
        #expect(EdgeTable(m.toPolyMesh()).boundaryEdges == 0)
        #expect(r.edgeLengthCV < 0.25)
        #expect(r.minAngleP1 > 25)
        #expect(r.regularShare > 60)
        var worst: Float = 0
        for v in 0..<m.vertexCount { worst = max(worst, abs(length(m.position(Int32(v))) - 1)) }
        #expect(worst < 0.01)
        #expect(m.liveTriangleCount == m.triangleSlots && !m.vertexCorner.contains(-1))
        print("[info] sphere L=0.08: \(m.vertexCount) verts, CV \(r.edgeLengthCV), minAngleP1 \(r.minAngleP1), regular \(r.regularShare)%, splits \(r.splits), collapses \(r.collapses), flips \(r.flips)")
    }

    @Test func targetVerticesIsRespected() {
        let input = Self.cleaned(Fixture.sphere(rings: 24, segments: 32))
        var o = ResampleOptions(); o.targetVertices = 3000
        let (m, _) = Resampler.isotropic(input, options: o)
        #expect(m.vertexCount >= 2250 && m.vertexCount <= 3750)
        #expect(m.validate() == nil)
    }

    @Test func openCylinderKeepsItsRims() {
        let input = Self.cleaned(Fixture.openCylinder(rows: 12, segments: 96))
        #expect(MeshCleanup.countBoundaryLoops(input) == 2)
        let (m, _) = Resampler.isotropic(input, options: Self.sphereOpts(0.07))
        #expect(m.validate() == nil)
        #expect(MeshCleanup.countBoundaryLoops(m) == 2)
        var rim = 0
        for v in 0..<m.vertexCount where m.isBoundaryVertex(Int32(v)) {
            let p = m.position(Int32(v))
            rim += 1
            #expect(abs(abs(p.y) - 1) < 1e-3)
            #expect(abs(sqrt(p.x * p.x + p.z * p.z) - 1) < 1e-3)
        }
        #expect(rim > 0)
    }

    @Test func cubeCornersSurviveWithFeatures() {
        let input = Self.cleaned(Fixture.triCube(6))
        var o = ResampleOptions(); o.targetEdgeLength = 0.25; o.sharpAngle = 30
        let (m, _) = Resampler.isotropic(input, options: o)
        #expect(m.validate() == nil)
        for sx in [Float(-1), 1] { for sy in [Float(-1), 1] { for sz in [Float(-1), 1] {
            let corner = SIMD3<Float>(sx, sy, sz)
            var best = Float.infinity
            for v in 0..<m.vertexCount { best = min(best, length(m.position(Int32(v)) - corner)) }
            #expect(best < 1e-3)
        } } }
        // feature lines stay on the cube's edges: every vertex lies on a face (some coordinate at ±1)
        for v in 0..<m.vertexCount {
            let p = m.position(Int32(v))
            #expect(max(abs(p.x), abs(p.y), abs(p.z)) > 1 - 1e-3)
        }
        var plain = ResampleOptions(); plain.targetEdgeLength = 0.25
        let (m2, _) = Resampler.isotropic(input, options: plain)
        #expect(m2.validate() == nil)
    }

    @Test func meshAlreadyAtTargetBarelySplits() {
        // the lat-long sphere has very uneven edges, so first make it even, then resample that at its own mean length
        let raw = Self.cleaned(Fixture.sphere(rings: 24, segments: 32))
        let (input, _) = Resampler.isotropic(raw, options: Self.sphereOpts(0.08))
        let q = Resampler.quality(input)
        var o = ResampleOptions(); o.targetEdgeLength = q.edgeLengthMean; o.iterations = 1
        let (m, r) = Resampler.isotropic(input, options: o)
        let edges = input.liveTriangleCount * 3 / 2
        print("[info] already even: \(r.splits) splits of \(edges) edges, \(r.collapses) collapses")
        #expect(m.validate() == nil)
        #expect(r.splits * 10 < edges)
    }

    @Test func timingOnFortyThousandTriangles() {
        let input = Self.cleaned(Fixture.sphere(rings: 120, segments: 170))
        var o = ResampleOptions(); o.targetVertices = 20_000
        let t0 = Date()
        let (m, _) = Resampler.isotropic(input, options: o)
        let s = Date().timeIntervalSince(t0)
        print(String(format: "[perf] resample %dk tris → %dk verts: %.2f s", input.liveTriangleCount / 1000, m.vertexCount / 1000, s))
        #expect(m.validate() == nil)
        #expect(s < 90)   // Debug, and loose: other timing tests (unwrap, bake) run alongside
    }
}
