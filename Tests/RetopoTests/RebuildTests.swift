import Foundation
import Testing
import simd
@testable import Retopo

@Suite("Surface rebuild")
struct RebuildTests {
    static func clean(_ p: PolyMesh) -> (TriMesh, CleanupReport) { MeshCleanup.clean(p) }

    static func opts(_ res: Int) -> RebuildOptions { var o = RebuildOptions(); o.resolution = res; return o }

    static func capHoleSphere() -> PolyMesh {
        let s = Fixture.sphere(rings: 40, segments: 60)
        var out = PolyMesh(positions: s.positions)
        for f in 0..<s.faceCount {
            let vs = (Int(s.faceStart[f])..<Int(s.faceStart[f + 1])).map { s.faceVerts[$0] }
            let cy = vs.map { s.position(Int($0)).y }.reduce(0, +) / Float(vs.count)
            if cy > 0.8 { continue }
            out.appendFace(vs)
        }
        return out
    }

    @Test func closedSphere() {
        let (m, _) = Self.clean(Fixture.sphere(rings: 40, segments: 60))
        let (out, r) = SurfaceRebuild.rebuild(m, options: Self.opts(64))
        #expect(r.genusAfter == 0 && r.boundaryLoopsAfter == 0 && r.componentsAfter == 1)
        #expect(out.validate() == nil)
        #expect(SurfaceRebuild.genus(out) == 0)
        var worst: Float = 0, bad = 0
        for v in 0..<out.vertexCount {
            let e = abs(simd_length(out.position(Int32(v))) - 1)
            worst = max(worst, e)
            if e >= 0.02 { bad += 1 }
        }
        print("[info] sphere radius worst \(worst), \(bad) of \(out.vertexCount) over 0.02, voxel \(r.voxelSize)")
        #expect(bad == 0)
        print("[info] sphere rebuild: \(r.outputTriangles) tris, snapped \(r.snapped), reverted \(r.snapReverted), \(r.seconds) s")
    }

    @Test func capHoleIsSealed() {
        let (m, cr) = Self.clean(Self.capHoleSphere())
        let (out, r) = SurfaceRebuild.rebuild(m, options: Self.opts(64))
        #expect(r.boundaryLoopsBefore == 1)
        #expect(r.boundaryLoopsAfter == 0 && r.genusAfter == 0)
        #expect(out.validate() == nil)
        #expect(SurfaceRebuild.needed(m, cleanup: cr))
    }

    @Test func torusKeepsItsHandle() {
        let (m, cr) = Self.clean(Fixture.torus(R: 1, r: 0.3))
        #expect(SurfaceRebuild.genus(m) == 1)
        #expect(!SurfaceRebuild.needed(m, cleanup: cr))
        let (out, r) = SurfaceRebuild.rebuild(m, options: Self.opts(96))
        #expect(r.genusAfter == 1 && r.boundaryLoopsAfter == 0 && r.componentsAfter == 1)
        #expect(out.validate() == nil)
    }

    @Test func overlappingSpheresMerge() {
        let s = Fixture.sphere(rings: 24, segments: 32)
        var pos = [Float](), tris = [Int32]()
        for dx: Float in [-0.5, 0.5] {
            let base = Int32(pos.count / 3)
            for v in 0..<s.vertexCount { let p = s.position(v); pos += [p.x + dx, p.y, p.z] }
            tris += s.faceVerts.map { $0 + base }
        }
        let (m, _) = Self.clean(PolyMesh(positions: pos, triangles: tris))
        let (out, r) = SurfaceRebuild.rebuild(m, options: Self.opts(64))
        #expect(r.componentsAfter == 1 && r.genusAfter == 0 && r.boundaryLoopsAfter == 0)
        #expect(out.validate() == nil)
    }

    @Test func insideOutSphere() {
        let s = Fixture.sphere(rings: 24, segments: 32)
        var tris = s.faceVerts
        for t in 0..<(tris.count / 3) { tris.swapAt(t * 3 + 1, t * 3 + 2) }
        let (m, cr) = Self.clean(PolyMesh(positions: s.positions, triangles: tris))
        #expect(cr.outwardFlippedComponents == 1)
        let (out, r) = SurfaceRebuild.rebuild(m, options: Self.opts(48))
        #expect(out.liveTriangleCount > 0 && r.boundaryLoopsAfter == 0)
        #expect(out.validate() == nil)
    }

    @Test func neededOnCleanSphere() {
        let (m, cr) = Self.clean(Fixture.sphere(rings: 40, segments: 60))
        #expect(!SurfaceRebuild.needed(m, cleanup: cr))
    }

    @Test func closeFillsGap() {
        let a = Fixture.box(lo: SIMD3(-0.51, -0.5, -0.5), hi: SIMD3(-0.01, 0.5, 0.5))
        let b = Fixture.box(lo: SIMD3(0.01, -0.5, -0.5), hi: SIMD3(0.51, 0.5, 0.5))
        let (m, _) = Self.clean(Fixture.merged([a, b]))
        var o = Self.opts(64)
        let (_, closed) = SurfaceRebuild.rebuild(m, options: o)
        #expect(closed.componentsAfter == 1)
        o.closeRadius = 0; o.openRadius = 0
        let (_, apart) = SurfaceRebuild.rebuild(m, options: o)
        #expect(apart.componentsAfter == 2)
    }

    @Test func openTrimsSpike() {
        let sphere = Fixture.sphere(rings: 40, segments: 60)
        let spike = Fixture.box(lo: SIMD3(-0.025, 0.9, -0.025), hi: SIMD3(0.025, 1.5, 0.025))
        let (m, _) = Self.clean(Fixture.merged([sphere, spike]))
        func top(_ out: TriMesh) -> Float {
            var t: Float = -.infinity
            for v in 0..<out.vertexCount { t = max(t, out.position(Int32(v)).y) }
            return t
        }
        var o = Self.opts(96)
        o.openRadius = 1.5
        let (trimmed, _) = SurfaceRebuild.rebuild(m, options: o)
        o.openRadius = 0
        let (kept, _) = SurfaceRebuild.rebuild(m, options: o)
        print("[info] spike top: open 1.5 -> \(top(trimmed)), open 0 -> \(top(kept))")
        #expect(top(trimmed) < 1.15)
        #expect(top(kept) > 1.4)
    }

    @Test func timing() {
        let (m, _) = Self.clean(Fixture.sphere(rings: 160, segments: 125))
        let (out, r) = SurfaceRebuild.rebuild(m)
        print(String(format: "[perf] rebuild 40k tris @128 close 3 open 1: %.2f s (coarse %d, fine %d)", r.seconds, r.coarsePoints, r.finePoints))
        #expect(out.validate() == nil && r.genusAfter == 0 && r.boundaryLoopsAfter == 0)
        #expect(r.seconds < 150)   // Debug under the parallel load of the other suites
    }
}
