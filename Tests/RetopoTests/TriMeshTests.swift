import Foundation
import simd
import Testing
@testable import Retopo

@Suite("TriMesh and cleanup")
struct TriMeshTests {
    static func mesh(_ pos: [Float], _ tris: [Int32]) -> PolyMesh { PolyMesh(positions: pos, triangles: tris) }

    /// Steps swinging from the vertex's corner until back at the start (closed) or hitting the boundary.
    static func fanSteps(_ m: TriMesh, _ v: Int32, unswing: Bool = false) -> Int {
        let start = m.vertexCorner[Int(v)]
        var c = start, n = 1
        while n < m.tris.count + 2 {
            let nx = unswing ? m.unswing(c) : m.swing(c)
            if nx < 0 || nx == start { return n }
            c = nx; n += 1
        }
        return n
    }

    @Test func cleanCubeStaysUntouched() {
        let (m, r) = MeshCleanup.clean(Fixture.triCube(4))
        #expect(m.liveTriangleCount == 192)
        #expect(m.vertexCount == 98)
        #expect(r.outputTriangles == 192 && r.outputVertices == 98)
        #expect(r.weldedVertices == 0 && r.degenerateTriangles == 0 && r.duplicateTriangles == 0)
        #expect(r.nonManifoldEdges == 0 && r.flippedTriangles == 0 && r.splitVertices == 0)
        #expect(r.components == 1 && r.removedComponents == 0 && r.boundaryLoops == 0)
        #expect(m.validate() == nil)
    }

    @Test func swingAroundCubeCornerReturnsAfterValence() {
        let (m, _) = MeshCleanup.clean(Fixture.triCube(4))
        var checked = 0
        for v in 0..<m.vertexCount {
            let p = m.position(Int32(v))
            guard abs(p.x) == 1, abs(p.y) == 1, abs(p.z) == 1 else { continue }
            let val = m.valence(Int32(v))
            #expect(Self.fanSteps(m, Int32(v)) == val)
            #expect(Self.fanSteps(m, Int32(v), unswing: true) == val)
            checked += 1
        }
        #expect(checked == 8)
    }

    @Test func swingAndUnswingOnClosedSphere() {
        let m = TriMesh(Fixture.sphere(rings: 12, segments: 16))
        #expect(m.validate() == nil)
        for v in 0..<m.vertexCount {
            let val = m.valence(Int32(v))
            #expect(val >= 3)
            #expect(Self.fanSteps(m, Int32(v)) == val)
            #expect(Self.fanSteps(m, Int32(v), unswing: true) == val)
            #expect(!m.isBoundaryVertex(Int32(v)))
        }
        for c in 0..<m.tris.count {
            let s = m.swing(Int32(c))
            #expect(s >= 0 && m.tris[Int(s)] == m.tris[c])
            #expect(m.unswing(s) == Int32(c))
        }
    }

    @Test func boundaryVertexCornerStartsAtBoundary() {
        let m = TriMesh(Fixture.openCylinder(rows: 3, segments: 8))
        #expect(m.validate() == nil)
        var boundary = 0
        for v in 0..<m.vertexCount where m.isBoundaryVertex(Int32(v)) {
            boundary += 1
            let c = m.vertexCorner[v]
            #expect(m.opposite[Int(TriMesh.prev(c))] == -1)
            // swinging covers the whole fan: triangles at the vertex = valence - 1
            #expect(Self.fanSteps(m, Int32(v)) == m.valence(Int32(v)) - 1)
        }
        #expect(boundary == 16)
    }

    @Test func weldsSplitCube() {
        let (m, r) = MeshCleanup.clean(Fixture.splitCube(3))
        #expect(r.weldedVertices > 0)
        #expect(m.vertexCount == 56)   // 4^3 - 2^3
        #expect(r.boundaryLoops == 0 && r.components == 1)
        #expect(m.validate() == nil)
    }

    @Test func duplicateAndDegenerateTriangles() {
        let s = Fixture.sphere(rings: 8, segments: 10)
        var tris = s.triangulated()
        let n = tris.count
        tris += Array(tris[(n / 2)..<(n / 2 + 3)])
        let (m, r) = MeshCleanup.clean(Self.mesh(s.positions, tris))
        #expect(r.duplicateTriangles == 1)
        #expect(m.liveTriangleCount == n / 3)
        #expect(m.validate() == nil)

        // zero-area triangle on three collinear vertices inside the sphere's box
        var pos = s.positions
        let base = Int32(pos.count / 3)
        pos += [0, 0, 0, 0.1, 0, 0, 0.2, 0, 0]
        let (m2, r2) = MeshCleanup.clean(Self.mesh(pos, s.triangulated() + [base, base + 1, base + 2]))
        #expect(r2.degenerateTriangles == 1)
        #expect(m2.liveTriangleCount == n / 3)
        #expect(m2.vertexCount == s.vertexCount)
    }

    @Test func flippedTriangleIsReoriented() {
        let s = Fixture.sphere(rings: 8, segments: 10)
        var tris = s.triangulated()
        let t = 17
        tris.swapAt(t * 3 + 1, t * 3 + 2)
        let (m, r) = MeshCleanup.clean(Self.mesh(s.positions, tris))
        #expect(r.flippedTriangles == 1)
        #expect(m.validate() == nil)
        for c in 0..<m.tris.count {
            let o = m.opposite[c]
            #expect(o >= 0)
            let c32 = Int32(c)
            #expect(m.tris[Int(TriMesh.next(c32))] == m.tris[Int(TriMesh.prev(o))])
        }
        for t in 0..<m.triangleSlots {
            let a = m.position(m.tris[t * 3]), b = m.position(m.tris[t * 3 + 1]), c = m.position(m.tris[t * 3 + 2])
            let centroid = (a + b + c) / 3
            let normal = cross(b - a, c - a)
            #expect((centroid * normal).sum() > 0)
        }
    }

    @Test func nonManifoldFinIsSeparated() {
        // a=(0,0,0) b=(1,0,0) c=(0,1,0) d=(0,-1,0) e=(0,0,1); two triangles on edge ab plus a fin
        let pos: [Float] = [0, 0, 0, 1, 0, 0, 0, 1, 0, 0, -1, 0, 0, 0, 1]
        let (m, r) = MeshCleanup.clean(Self.mesh(pos, [0, 1, 2, 1, 0, 3, 0, 1, 4]))
        #expect(r.nonManifoldEdges == 1)
        #expect(m.validate() == nil)
        #expect(m.liveTriangleCount == 3)
        #expect(EdgeTable(m.toPolyMesh()).nonManifoldEdges == 0)
    }

    @Test func bowtieSplitsTheSharedVertex() {
        let pos: [Float] = [0, 0, 0, 1, 0, 0, 0, 1, 0, -1, 0, 0, 0, -1, 0]
        let (m, r) = MeshCleanup.clean(Self.mesh(pos, [0, 1, 2, 0, 3, 4]))
        #expect(r.splitVertices == 1)
        #expect(r.boundaryLoops == 2)
        #expect(r.components == 2 && r.removedComponents == 0)
        #expect(m.vertexCount == 6)
        #expect(m.validate() == nil)
    }

    @Test func floatersAreRemoved() {
        let s = Fixture.sphere(rings: 8, segments: 10)
        var pos = s.positions
        let base = Int32(pos.count / 3)
        pos += [50, 50, 50, 50.05, 50, 50, 50, 50.05, 50]
        let tris = s.triangulated() + [base, base + 1, base + 2]
        let (m, r) = MeshCleanup.clean(Self.mesh(pos, tris))
        #expect(r.components == 2 && r.removedComponents == 1 && r.removedTriangles == 1)
        #expect(m.vertexCount == s.vertexCount)
        var opts = CleanupOptions()
        opts.minComponentArea = 0
        let (m2, r2) = MeshCleanup.clean(Self.mesh(pos, tris), options: opts)
        #expect(r2.removedComponents == 0)
        #expect(m2.liveTriangleCount == tris.count / 3)
    }

    @Test func openCylinderHasTwoBoundaryLoops() {
        let (m, r) = MeshCleanup.clean(Fixture.openCylinder(rows: 4, segments: 12))
        #expect(r.boundaryLoops == 2 && r.components == 1)
        #expect(r.flippedTriangles == 0 && r.splitVertices == 0)
        #expect(m.validate() == nil)
    }

    @Test func compactedDropsRemovedTrianglesAndUnusedVertices() {
        // a quad as two triangles; removing the second leaves vertex 3 unused
        var m = TriMesh(positions: [0, 0, 0, 1, 0, 0, 1, 1, 0, 0, 1, 0], tris: [0, 1, 2, 0, 2, 3])
        #expect(m.opposite.filter { $0 >= 0 }.count == 2)
        m.tris[3] = -1; m.tris[4] = -1; m.tris[5] = -1
        m.buildAdjacency()
        #expect(m.liveTriangleCount == 1 && m.triangleSlots == 2)
        #expect(m.vertexCorner[3] == -1 && m.valence(3) == 0)
        #expect(m.validate() == nil)
        let c = m.compacted()
        #expect(c.triangleSlots == 1 && c.vertexCount == 3)
        #expect(c.tris == [0, 1, 2])
        #expect(c.validate() == nil)
        #expect(c.toPolyMesh().faceCount == 1)
    }

    @Test func cleanupPerformance() {
        let s = Fixture.sphere(rings: 300, segments: 340)
        let (m, r) = MeshCleanup.clean(s)
        print("[perf] cleanup 200k tris: \(String(format: "%.3f", r.seconds)) s")
        #expect(r.inputTriangles > 190_000)
        #expect(m.validate() == nil)
        #expect(r.boundaryLoops == 0 && r.splitVertices == 0 && r.flippedTriangles == 0)
        #expect(r.seconds < 30)
    }

    /// A fin on the pole edge (0, 1) whose edge (1, x) is also a sphere edge: after the fan split the pole edge and
    /// (1, x) can still carry three triangles by id, so the fin goes.
    @Test func finJoinedThroughAnotherEdgeIsRemoved() {
        let segments = 12
        var m = Fixture.sphere(rings: 8, segments: segments)
        let x = Int32(1 + segments)   // ring 2, segment 0: a neighbour of vertex 1, not of the pole
        m.appendFace([0, 1, x])
        let (out, r) = MeshCleanup.clean(m, options: { var o = CleanupOptions(); o.minComponentArea = 0; return o }())
        #expect(out.validate() == nil)
        #expect(EdgeTable(out.toPolyMesh()).nonManifoldEdges == 0)
        #expect(r.nonManifoldEdges >= 1)
        #expect(r.removedNonManifoldTriangles + r.splitVertices >= 1)
    }
}
