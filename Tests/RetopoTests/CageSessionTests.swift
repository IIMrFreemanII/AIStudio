import Testing
import Foundation
import simd
@testable import Retopo

@Suite("Cage session")
struct CageSessionTests {
    static func noRepeats(_ m: PolyMesh) -> Bool {
        for f in 0..<m.faceCount {
            let vs = Array(m.faceVerts[Int(m.faceStart[f])..<Int(m.faceStart[f + 1])])
            if Set(vs).count != vs.count { return false }
        }
        return true
    }

    @Test func selectionToggleAndExtend() {
        var s = CageSession(cage: Fixture.quadCube(2))
        s.selectVertex(3, extend: false)
        #expect(s.selectedVertexIDs == [3])
        s.selectVertex(5, extend: false)
        #expect(s.selectedVertexIDs == [5])
        s.selectVertex(3, extend: true)
        #expect(s.selectedVertexIDs == [3, 5])
        s.selectVertex(3, extend: true)
        #expect(s.selectedVertexIDs == [5])
        s.selectVertices([1, 2, 5], extend: true)
        #expect(s.selectedVertexIDs == [1, 2])
        s.selectVertices([7], extend: false)
        #expect(s.selectedVertexIDs == [7])
        s.selectFace(2, extend: false)
        s.selectFace(4, extend: true)
        #expect(s.selectedFaceIDs == [2, 4])
        s.clearSelection()
        #expect(s.selectedVertexIDs.isEmpty && s.selectedFaceIDs.isEmpty)
    }

    @Test func undoRedoRestorePositions() {
        var s = CageSession(cage: Fixture.quadCube(2))
        let before = s.cage.positions
        s.checkpoint()
        s.setPositions([0], [9, 9, 9])
        let after = s.cage.positions
        #expect(after != before && s.edits == 1)
        s.undo()
        #expect(s.cage.positions == before)
        s.redo()
        #expect(s.cage.positions == after)
        s.undo()
        s.checkpoint()   // a new edit clears redo
        #expect(s.redoStack.isEmpty)
        s.redo()
        #expect(s.cage.positions == before)
    }

    @Test func undoLimit() {
        var s = CageSession(cage: Fixture.quadCube(1))
        for _ in 0..<(CageSession.undoLimit + 10) { s.checkpoint() }
        #expect(s.undoStack.count == CageSession.undoLimit)
        #expect(CageSession.undoLimit == 50)
    }

    @Test func discardCheckpoint() {
        var s = CageSession(cage: Fixture.quadCube(1))
        s.checkpoint()
        s.discardCheckpoint()
        #expect(s.undoStack.isEmpty && s.edits == 0)
        s.markSaved()
        #expect(s.edits == 0)
    }

    @Test func deleteSelectionBothModes() {
        var s = CageSession(cage: Fixture.quadCube(2))   // 24 quads
        #expect(s.cage.faceCount == 24)
        s.selectFace(0, extend: false)
        s.mode = .faces
        s.deleteSelection()
        #expect(s.cage.faceCount == 23)
        #expect(s.selectedFaces.count == 23 && s.selectedVertices.count == s.cage.vertexCount)
        #expect(s.selectedFaceIDs.isEmpty)
        s.mode = .vertices
        s.selectVertex(0, extend: false)
        let faces = s.cage.faceCount
        s.deleteSelection()
        #expect(s.cage.faceCount < faces)
        #expect(s.selectedVertices.count == s.cage.vertexCount)
        s.clearSelection()
        let c = s.cage
        s.deleteSelection()   // no selection: no-op
        #expect(s.cage == c)
        s.undo()
        #expect(s.cage.faceCount == faces)
    }

    @Test func mergeSelection() {
        var s = CageSession(cage: Fixture.quadCube(3))
        let (pairs, _, _) = CageEdit.edges(s.cage)
        s.selectVertices([pairs[0], pairs[1]], extend: false)
        let faces = s.cage.faceCount, verts = s.cage.vertexCount
        s.mergeSelection(surface: nil)
        // Collapsing an edge turns the two quads that share it into triangles: vertices drop, faces stay.
        #expect(s.cage.vertexCount == verts - 1 && s.stats.triangles == 2)
        #expect(Self.noRepeats(s.cage))
        #expect(s.selectedVertexIDs.count == 1)
        s.undo()
        #expect(s.cage.faceCount == faces)

        let sphere = Fixture.sphere(rings: 120, segments: 240)
        let surface = SurfaceIndex(positions: sphere.positions, triangles: sphere.triangulated())
        var t = CageSession(cage: Fixture.sphere(rings: 8, segments: 12))
        let (tp, _, _) = CageEdit.edges(t.cage)
        t.selectVertices([tp[0], tp[1]], extend: false)
        t.mergeSelection(surface: surface)
        let v = Int(t.selectedVertexIDs[0])
        #expect(abs(simd_length(t.cage.position(v)) - 1) < 0.01)
    }

    @Test func overlayKinds() {
        var s = CageSession(cage: Fixture.quadCube(1))
        var vk = CageOverlay.vertices(s)
        #expect(vk.filter { $0 == CageOverlay.VertexKind.pole.rawValue }.count == 8)
        s.mode = .faces
        s.selectFace(0, extend: false)
        let (pos, kinds) = CageOverlay.edges(s)
        #expect(pos.count == kinds.count * 6)
        #expect(kinds.count == 12)
        #expect(kinds.filter { $0 == CageOverlay.EdgeKind.selected.rawValue }.count == 4)
        s.selectVertex(0, extend: false)
        vk = CageOverlay.vertices(s)
        #expect(vk[0] == CageOverlay.VertexKind.selected.rawValue)
        s.deleteSelection()   // faces mode: deletes the selected face
        let (_, k2) = CageOverlay.edges(s)
        #expect(k2.filter { $0 == CageOverlay.EdgeKind.boundary.rawValue }.count == 4)
    }

    @Test func overlayTiming() {
        let s = CageSession(cage: Fixture.quadCube(58))   // about 20k quads
        let t0 = Date()
        let e = CageOverlay.edges(s)
        let v = CageOverlay.vertices(s)
        let ms = Date().timeIntervalSince(t0) * 1000
        print("[perf] CageOverlay edges+vertices on \(s.cage.faceCount) quads: \(String(format: "%.1f", ms)) ms")
        #expect(e.kinds.count > 0 && v.count == s.cage.vertexCount)
        #expect(ms < 2000)
    }

    // MARK: symmetry, loops, slide, relax

    static let plane = Symmetry.Plane(axis: .x, offset: 0)

    static func symmetricCube() -> CageSession {
        var s = CageSession(cage: Fixture.quadCube(4))
        s.setSymmetry(plane, tolerance: 1e-3)
        return s
    }

    @Test func symmetryPartnersFollowTopology() {
        var s = Self.symmetricCube()
        #expect(s.partners.count == s.cage.vertexCount && !s.partners.contains(-1))
        s.setSymmetry(nil, tolerance: 1e-3)
        #expect(s.partners.isEmpty)
        s.symmetry = Self.plane
        #expect(s.partners.count == s.cage.vertexCount)
        s.selectVertex(0, extend: false)
        s.deleteSelection()
        #expect(s.partners.count == s.cage.vertexCount)
        s.undo()
        #expect(s.partners.count == s.cage.vertexCount && s.cage.vertexCount == 98)
    }

    @Test func symmetricSetPositions() {
        var s = Self.symmetricCube()
        let a = CageTestKit.vid(s.cage, -1, 0.5, 0.5)
        let b = s.partners[Int(a)]
        s.setPositions([a], [-1.3, 0.5, 0.7])
        #expect(s.cage.position(Int(a)) == SIMD3(-1.3, 0.5, 0.7))
        #expect(s.cage.position(Int(b)) == SIMD3(1.3, 0.5, 0.7))
        let c = CageTestKit.vid(s.cage, 0, 1, 0.5)
        s.setPositions([c], [0.4, 1.2, 0.5])
        #expect(s.cage.position(Int(c)) == SIMD3(0, 1.2, 0.5))
    }

    @Test func symmetricSelection() {
        var s = Self.symmetricCube()
        let a = CageTestKit.vid(s.cage, -1, 0.5, 0.5), b = s.partners[Int(a)]
        s.selectVertex(a, extend: false)
        #expect(Set(s.selectedVertexIDs) == Set([a, b]))
        let c = CageTestKit.vid(s.cage, 0, 1, 0.5)
        s.selectVertex(c, extend: true)
        #expect(s.selectedVertexIDs.count == 3)
        s.selectVertex(a, extend: true)   // toggles both off
        #expect(s.selectedVertexIDs == [c])
        s.selectVertex(a, extend: true)
        s.deselectVertex(a)
        #expect(s.selectedVertexIDs == [c])
        s.selectFace(5, extend: false)
        let faces = s.selectedFaceIDs
        #expect(faces.count == 2 && faces.contains(5))
        s.selectFace(5, extend: true)
        #expect(s.selectedFaceIDs.isEmpty)

        var plain = CageSession(cage: Fixture.quadCube(4))
        plain.selectVertex(a, extend: false)
        plain.selectVertex(b, extend: true)
        plain.deselectVertex(b)
        #expect(plain.selectedVertexIDs == [a])
    }

    @Test func symmetricMerge() {
        var s = Self.symmetricCube()
        let a = CageTestKit.vid(s.cage, -1, 0.5, -0.5), b = CageTestKit.vid(s.cage, -1, 0.5, 0)
        s.selectVertex(a, extend: false)
        s.selectVertex(b, extend: true)
        #expect(s.selectedVertexIDs.count == 4)
        let verts = s.cage.vertexCount
        s.mergeSelection(surface: nil)
        #expect(s.cage.vertexCount == verts - 2)
        #expect(s.selectedVertexIDs.count == 2)
        #expect(s.stats.triangles == 4)
        let ids = s.selectedVertexIDs
        let p0 = s.cage.position(Int(ids[0])), p1 = s.cage.position(Int(ids[1]))
        #expect(abs(p0.x + p1.x) < 1e-5 && abs(p0.y - p1.y) < 1e-5 && abs(p0.z - p1.z) < 1e-5)
        #expect(!s.partners.contains(-1))
        s.undo()
        #expect(s.cage.vertexCount == verts)
        // one side with a single vertex: skipped
        s.selectVertices([a, CageTestKit.vid(s.cage, -1, 0.5, 0.5)], extend: false)
        s.selectVertices([s.partners[Int(a)]], extend: true)
        s.mergeSelection(surface: nil)
        #expect(s.cage.vertexCount == verts - 1)
    }

    @Test func selectLoopAndRing() {
        var s = CageSession(cage: Fixture.quadCube(4))
        let a2 = CageTestKit.vid(s.cage, -0.5, -1, 0), b2 = CageTestKit.vid(s.cage, -0.5, -1, 0.5)
        s.selectLoop(a2, b2, extend: false)
        #expect(s.loop?.vertices.count == 16 && s.loop?.closed == true)
        #expect(s.selectedVertexIDs.count == 16 && s.mode == .vertices)
        s.selectLoop(a2, b2, extend: true)    // all selected already: toggles off
        #expect(s.selectedVertexIDs.isEmpty)
        s.selectLoop(a2, b2, extend: false)
        s.selectVertex(0, extend: true)
        #expect(s.loop == nil)
        // the ring through an x edge lives in the slab x in -0.5...0
        let rx = CageTestKit.vid(s.cage, -0.5, 0.5, -1), ry = CageTestKit.vid(s.cage, 0, 0.5, -1)
        s.selectRing(rx, ry, extend: false)
        #expect(s.mode == .faces && s.selectedFaceIDs.count == 16 && s.loop == nil)

        var m = Self.symmetricCube()
        m.selectLoop(a2, b2, extend: false)
        #expect(m.selectedVertexIDs.count == 32 && m.loop?.vertices.count == 16)
        m.selectRing(rx, ry, extend: false)
        #expect(m.selectedFaceIDs.count == 32)
        m.selectRing(a2, b2, extend: false)   // its own mirror: 16 faces
        #expect(m.selectedFaceIDs.count == 16)
    }

    @Test func insertLoopSymmetric() {
        // a ring around the x axis in the slab x in -0.5...0: its mirror is a different ring
        var s = Self.symmetricCube()
        let a = CageTestKit.vid(s.cage, -0.5, 0.5, -1), b = CageTestKit.vid(s.cage, 0, 0.5, -1)
        let l = s.insertLoop(a, b, surface: nil)
        #expect(l?.vertices.count == 16 && s.loop == l)
        #expect(s.cage.faceCount == 96 + 32 && CageTestKit.allQuads(s.cage))
        #expect(CageTestKit.edgeFaceCounts(s.cage) == (2, 2))
        #expect(s.selectedVertexIDs.count == 32 && !s.partners.contains(-1))
        #expect(s.undoStack.count == 1)
        s.undo()
        #expect(s.cage.faceCount == 96)

        // a ring that is its own mirror (the slab around the z axis): one cut
        var t = Self.symmetricCube()
        let c = CageTestKit.vid(t.cage, -1, 0.5, -0.5), d = CageTestKit.vid(t.cage, -1, 0.5, 0)
        t.insertLoop(c, d, surface: nil)
        #expect(t.cage.faceCount == 96 + 16)
        #expect(t.selectedVertexIDs.count == 16)
    }

    @Test func ringStopAtPolesInSession() {
        var s = CageSession(cage: Fixture.quadCube(4))
        let a = CageTestKit.vid(s.cage, -1, 0, -1), b = CageTestKit.vid(s.cage, -0.5, 0, -1)   // end slab: corner poles
        s.selectRing(a, b, extend: false)
        let stopped = s.selectedFaceIDs.count
        s.selectRing(a, b, extend: false, stopAtPoles: false)
        #expect(stopped < s.selectedFaceIDs.count && s.selectedFaceIDs.count == 16)
        let faces = s.cage.faceCount
        s.insertLoop(a, b, surface: nil)
        #expect(s.cage.faceCount == faces + stopped - 0 || s.cage.faceCount > faces)
        #expect(CageTestKit.edgeFaceCounts(s.cage) == (2, 2))
        s.undo()
        s.insertLoop(a, b, stopAtPoles: false, surface: nil)
        #expect(s.cage.faceCount == faces + 16)
    }

    @Test func insertLoopSnapsToSurface() {
        // a cube loop cut, snapped onto a sphere of radius 1.2: new vertices end up on it
        let sphere = Fixture.sphere(rings: 160, segments: 320, radius: 1.2)
        let surface = SurfaceIndex(positions: sphere.positions, triangles: sphere.triangulated())
        var s = CageSession(cage: Fixture.quadCube(4))
        let a = CageTestKit.vid(s.cage, -0.5, 0, -1), b = CageTestKit.vid(s.cage, 0, 0, -1)
        let before = s.cage.vertexCount
        let l = s.insertLoop(a, b, surface: surface)!
        #expect(s.cage.vertexCount == before + 16)
        for v in l.vertices { #expect(abs(simd_length(s.cage.position(Int(v))) - 1.2) < 0.01) }
    }

    @Test func slideBeginSlideEnd() {
        var s = CageSession(cage: Fixture.quadCube(4))
        let a = CageTestKit.vid(s.cage, -0.5, 0, -1), b = CageTestKit.vid(s.cage, 0, 0, -1)
        s.selectLoop(a, b, extend: false)
        let base = s.cage.positions
        s.beginSlide()
        #expect(s.undoStack.count == 1)
        s.slide(0.5, surface: nil)
        #expect(s.cage.positions != base)
        s.slide(0, surface: nil)
        #expect(s.cage.positions == base)
        s.endSlide()
        #expect(s.undoStack.isEmpty && s.edits == 0)   // nothing moved: checkpoint discarded
        s.beginSlide()
        s.slide(-0.5, surface: nil)
        s.endSlide()
        #expect(s.undoStack.count == 1 && s.edits == 1 && s.loop != nil)
        let moved = s.cage.positions
        s.undo()
        #expect(s.cage.positions == base && moved != base)

        // symmetric: a vertical loop at x = -1 on the grid, its partner loop follows
        var g = CageSession(cage: CageTestKit.openGrid())
        g.setSymmetry(Self.plane, tolerance: 1e-3)
        g.selectLoop(2 * 1 + 7 * 3 + 0, 2 + 7 * 4, extend: false)   // (-1, 0) -> (-1, 1)
        #expect(g.loop?.vertices.count == 7 && g.selectedVertexIDs.count == 14)
        g.beginSlide()
        g.slide(0.5, surface: nil)
        g.endSlide()
        for v in g.loop!.vertices where g.cage.position(Int(v)).x != -1 {
            let p = g.cage.position(Int(v)), q = g.cage.position(Int(g.partners[Int(v)]))
            #expect(abs(p.x + q.x) < 1e-5 && abs(p.y - q.y) < 1e-5)
            #expect(abs(abs(p.x) - 0.5) < 1e-5 || abs(abs(p.x) - 1.5) < 1e-5)
        }
        #expect(g.undoStack.count == 1)
    }

    @Test func dissolveLoopSession() {
        var s = CageSession(cage: Fixture.quadCube(4))
        let a = CageTestKit.vid(s.cage, -0.5, 0, -1), b = CageTestKit.vid(s.cage, 0, 0, -1)
        s.insertLoop(a, b, surface: nil)
        #expect(s.cage.faceCount == 112)
        s.dissolveLoop()
        #expect(s.cage.faceCount == 96 && CageTestKit.allQuads(s.cage) && s.cage.vertexCount == 98)
        #expect(s.loop == nil && s.selectedVertexIDs.isEmpty)
        s.undo()
        #expect(s.cage.faceCount == 112)
        s.dissolveLoop()   // no loop selected after undo: no-op
        #expect(s.cage.faceCount == 112)

        var t = Self.symmetricCube()
        let c = CageTestKit.vid(t.cage, -0.5, 0.5, -1), d = CageTestKit.vid(t.cage, 0, 0.5, -1)
        t.insertLoop(c, d, surface: nil)
        #expect(t.cage.faceCount == 128)
        t.dissolveLoop()
        #expect(t.cage.faceCount == 96 && CageTestKit.allQuads(t.cage) && t.cage.vertexCount == 98)
        #expect(t.undoStack.count == 2)   // the cut and the dissolve
    }

    @Test func relaxSession() {
        var s = CageSession(cage: CageRelaxTests.jittered())
        let before = CageRelaxTests.laplacianError(s.cage)
        let ids = (0..<s.cage.vertexCount).map { Int32($0) }
        for _ in 0..<10 { s.relax(ids, weights: [Float](repeating: 1, count: ids.count), strength: 0.5, surface: nil) }
        #expect(CageRelaxTests.laplacianError(s.cage) < before)
        #expect(s.undoStack.isEmpty)
        var m = Self.symmetricCube()
        let a = CageTestKit.vid(m.cage, -1, 0.5, 0.5)
        m.setPositions([a], [-1, 0.6, 0.5])
        m.relax([a], weights: [1], strength: 1, surface: nil)
        let b = m.partners[Int(a)]
        let p = m.cage.position(Int(a)), q = m.cage.position(Int(b))
        #expect(abs(p.x + q.x) < 1e-5 && abs(p.y - q.y) < 1e-5 && abs(p.z - q.z) < 1e-5)
    }

    @Test func overlayHidden() {
        let s = CageSession(cage: Fixture.quadCube(2))
        let vk = CageOverlay.vertices(s)
        #expect(!vk.contains(CageOverlay.VertexKind.normal.rawValue))
        #expect(vk.filter { $0 == CageOverlay.VertexKind.hidden.rawValue }.count == vk.count - 8)
        #expect(CageOverlay.VertexKind.hidden.rawValue == 3)
    }

    @Test func sessionTiming() {
        var s = CageSession(cage: Fixture.quadCube(58))
        let t0 = Date()
        s.setSymmetry(Self.plane, tolerance: 1e-3)
        let t1 = Date()
        let a = CageTestKit.vid(s.cage, 0, 0, -1), b = CageTestKit.vid(s.cage, 2.0 / 58, 0, -1)
        s.insertLoop(a, b, surface: nil)
        let t2 = Date()
        s.dissolveLoop()
        let t3 = Date()
        print("[perf] session on \(Fixture.quadCube(58).faceCount) quads: setSymmetry \(String(format: "%.1f", t1.timeIntervalSince(t0) * 1000)) ms, insertLoop \(String(format: "%.1f", t2.timeIntervalSince(t1) * 1000)) ms, dissolveLoop \(String(format: "%.1f", t3.timeIntervalSince(t2) * 1000)) ms")
        #expect(t3.timeIntervalSince(t0) * 1000 < 5000)
    }

    // MARK: quad draw

    static let up = SIMD3<Float>(0, 0, 1)

    static func drawQuad(_ s: inout CageSession, _ pts: [(Float, Float)]) -> Int32? {
        var f: Int32?
        for p in pts { f = s.drawPoint(SIMD3(p.0, p.1, 0), normal: up) }
        return f
    }

    static func unitQuadSession() -> CageSession {
        var s = CageSession(cage: PolyMesh())
        _ = drawQuad(&s, [(0, 0), (1, 0), (1, 1), (0, 1)])
        return s
    }

    @Test func drawQuadFromFourPoints() {
        var s = CageSession(cage: PolyMesh())
        #expect(s.drawPoint(SIMD3(0, 0, 0), normal: Self.up) == nil)
        #expect(s.drawPoint(SIMD3(1, 0, 0), normal: Self.up) == nil)
        #expect(s.drawPoint(SIMD3(1, 1, 0), normal: Self.up) == nil)
        #expect(s.drawPicks.count == 3 && s.drawLoose.count == 3)
        #expect(s.drawPoint(SIMD3(0, 1, 0), normal: Self.up) == 0)
        #expect(s.stats.quads == 1 && s.stats.vertices == 4)
        #expect(s.drawPicks.isEmpty && s.drawLoose.isEmpty)
        #expect(s.undoStack.count == 1)
        #expect(s.selectedVertices.count == 4 && s.selectedFaces.count == 1)
    }

    @Test func drawTriangleWithCommit() {
        var s = CageSession(cage: PolyMesh())
        _ = Self.drawQuad(&s, [(0, 0), (1, 0), (0, 1)])
        #expect(s.drawCommit(normal: Self.up) == 0)
        #expect(s.stats.triangles == 1 && s.stats.quads == 0)
        #expect(s.drawPicks.isEmpty)
        // fewer than 3 picks cannot commit
        _ = Self.drawQuad(&s, [(5, 5), (6, 5)])
        #expect(s.drawCommit(normal: Self.up) == nil)
        #expect(s.drawPicks.count == 2)
    }

    @Test func drawCancelRestores() {
        var s = Self.unitQuadSession()
        let cage = s.cage
        let depth = s.undoStack.count, edits = s.edits
        _ = Self.drawQuad(&s, [(5, 5), (6, 5)])
        #expect(s.cage.vertexCount == 6 && s.undoStack.count == depth + 1)
        s.drawCancel()
        #expect(s.cage == cage)
        #expect(s.undoStack.count == depth && s.edits == edits)
        #expect(s.redoStack.isEmpty && s.drawPicks.isEmpty && s.drawLoose.isEmpty)
        #expect(s.selectedVertices.count == 4)
    }

    @Test func clickingFirstPickCommitsTriangle() {
        var s = CageSession(cage: PolyMesh())
        _ = Self.drawQuad(&s, [(0, 0), (1, 0), (0, 1)])
        let first = s.drawPicks[0]
        // a vertex picked twice (not the first) is ignored
        #expect(s.drawPick(s.drawPicks[1], normal: Self.up) == nil)
        #expect(s.drawPicks.count == 3)
        #expect(s.drawPick(first, normal: Self.up) == 0)
        #expect(s.stats.triangles == 1 && s.drawPicks.isEmpty)
    }

    @Test func mixedPicksAttachToFace() {
        var s = Self.unitQuadSession()   // vertices 0..3 at (0,0) (1,0) (1,1) (0,1)
        #expect(s.drawPick(1, normal: Self.up) == nil)
        #expect(s.drawPick(2, normal: Self.up) == nil)
        #expect(s.drawPoint(SIMD3(2, 1, 0), normal: Self.up) == nil)
        #expect(s.drawPoint(SIMD3(2, 0, 0), normal: Self.up) == 1)
        #expect(s.stats.quads == 2 && s.stats.nonManifoldEdges == 0 && s.stats.boundaryEdges == 6)
        #expect(CageDrawTests.directedUnique(s.cage))
        #expect(s.undoStack.count == 2)
        s.undo()
        #expect(s.stats.quads == 1)
    }

    @Test func rejectedCommitKeepsPicks() {
        var s = Self.unitQuadSession()
        _ = s.drawPick(0, normal: Self.up)
        _ = s.drawPick(1, normal: Self.up)
        _ = s.drawPoint(SIMD3(1, -1, 0), normal: Self.up)
        // edge 0-1 has one face, and the new face would put 0->1 against... both orders needed with 1->0 and 0->1? first
        // make the edge full, then a third face on it is rejected
        var t = Self.unitQuadSession()
        _ = t.beginExtrude(0, 1)
        t.moveExtrude(SIMD3(0, -1, 0), SIMD3(1, -1, 0))
        t.endExtrude(welds: [])
        _ = t.drawPick(0, normal: Self.up)
        _ = t.drawPick(1, normal: Self.up)
        _ = t.drawPoint(SIMD3(1, 5, 0), normal: Self.up)
        let before = t.cage
        #expect(t.drawCommit(normal: Self.up) == nil)
        #expect(t.drawPicks.count == 3 && t.cage == before)
    }

    @Test func extrudeBeginMoveEnd() {
        var s = Self.unitQuadSession()
        let depth = s.undoStack.count
        guard let (na, nb) = s.beginExtrude(0, 1) else { Issue.record("no extrude"); return }
        #expect(s.stats.quads == 2 && s.undoStack.count == depth + 1)
        #expect(s.cage.position(Int(na)) == s.cage.position(0) && s.cage.position(Int(nb)) == s.cage.position(1))
        s.moveExtrude(SIMD3(0, -1, 0), SIMD3(1, -1, 0))
        s.moveExtrude(SIMD3(0, -2, 0), SIMD3(1, -2, 0))
        #expect(s.undoStack.count == depth + 1)   // no extra checkpoints
        s.endExtrude(welds: [])
        #expect(s.stats.quads == 2 && s.stats.nonManifoldEdges == 0 && s.stats.boundaryEdges == 6)
        #expect(s.cage.position(Int(na)) == SIMD3(0, -2, 0))
        #expect(CageDrawTests.directedUnique(s.cage))
        s.undo()
        #expect(s.stats.quads == 1)
        // interior edge: no extrude
        var t = Self.unitQuadSession()
        #expect(t.beginExtrude(0, 2) == nil)
    }

    @Test func extrudeWithoutMovementReverts() {
        var s = Self.unitQuadSession()
        let cage = s.cage
        let depth = s.undoStack.count, edits = s.edits
        _ = s.beginExtrude(1, 2)
        s.endExtrude(welds: [])
        #expect(s.cage == cage && s.undoStack.count == depth && s.edits == edits)
    }

    @Test func extrudeWeldsIntoExistingVertices() {
        var s = Self.unitQuadSession()
        _ = Self.drawQuad(&s, [(3, 0), (4, 0), (4, 1), (3, 1)])   // vertices 4..7
        #expect(s.stats.quads == 2 && s.stats.vertices == 8)
        let depth = s.undoStack.count
        guard let (na, nb) = s.beginExtrude(1, 2) else { Issue.record("no extrude"); return }
        s.moveExtrude(SIMD3(3, 0, 0), SIMD3(3, 1, 0))
        s.endExtrude(welds: [(na, 4), (nb, 7)])
        #expect(s.stats.quads == 3 && s.stats.vertices == 8)
        #expect(s.stats.nonManifoldEdges == 0 && s.stats.boundaryEdges == 8)
        #expect(CageDrawTests.directedUnique(s.cage) && Self.noRepeats(s.cage))
        #expect(s.undoStack.count == depth + 1)
        s.undo()
        #expect(s.stats.quads == 2 && s.stats.vertices == 8)
    }

    @Test func weldIsOneUndoStep() {
        var s = Self.unitQuadSession()
        _ = Self.drawQuad(&s, [(1, 0), (2, 0), (2, 1), (1, 1)])   // vertices 4..7, 4 and 7 coincide with 1 and 2
        let before = s.cage
        let depth = s.undoStack.count
        s.weld(4, into: 1)
        #expect(s.cage.vertexCount == 7 && s.undoStack.count == depth + 1)
        s.weld(1, into: 1)   // no-op
        #expect(s.undoStack.count == depth + 1)
        s.undo()
        #expect(s.cage == before)
        s.redo()
        #expect(s.cage.vertexCount == 7)
    }

    @Test func otherOperationEndsBuildKeepingPoints() {
        var s = CageSession(cage: PolyMesh())
        _ = Self.drawQuad(&s, [(0, 0), (1, 0)])
        s.selectVertex(0, extend: false)
        #expect(s.drawPicks.isEmpty && s.drawLoose.isEmpty)
        #expect(s.cage.vertexCount == 2 && s.selectedVertexIDs == [0])
        // a new build starts fresh
        _ = s.drawPoint(SIMD3(2, 2, 0), normal: Self.up)
        #expect(s.drawPicks.count == 1 && s.cage.vertexCount == 3)
        // dragging a pick keeps the build
        s.setPositions([2], [3, 3, 0])
        #expect(s.drawPicks.count == 1 && s.cage.position(2) == SIMD3(3, 3, 0))
    }

    @Test func drawPerformance() {
        var s = CageSession(cage: PolyMesh())
        let t0 = Date()
        for k in 0..<250 {
            let x = Float(k) * 2
            _ = s.drawPoint(SIMD3(x, 0, 0), normal: Self.up)
            _ = s.drawPoint(SIMD3(x + 1, 0, 0), normal: Self.up)
            _ = s.drawPoint(SIMD3(x + 1, 1, 0), normal: Self.up)
            _ = s.drawPoint(SIMD3(x, 1, 0), normal: Self.up)
        }
        let ms = Date().timeIntervalSince(t0) * 1000
        print("[perf] 1000 drawPoint calls building 250 quads: \(String(format: "%.1f", ms)) ms")
        #expect(s.stats.quads == 250 && s.stats.vertices == 1000)
        #expect(ms < 5000)
    }
}

@Suite("Cage session strokes")
struct CageSessionStrokeTests {
    static let line: [Float] = [0, 0, 0, 4, 0, 0]
    static let up: [Float] = [0, 0, 1, 0, 0, 1]

    static func circleLoop(z: Float, n: Int = 24) -> [Float] { PatchFillTests.circle(n, z: z) }

    @Test func stripThenUndoRestores() {
        var s = CageSession(cage: PatchFillTests.grid(2, removed: []))
        let before = s.cage
        let faces = s.strokeStrip([0, -5, 0, 4, -5, 0], normals: Self.up, width: 1, startEdge: nil, weldRadius: 0.1, surface: nil)
        #expect(faces == 4)
        #expect(s.cage.faceCount == before.faceCount + 4)
        #expect(s.edits == 1 && s.undoStack.count == 1)
        s.undo()
        #expect(s.cage == before)
    }

    @Test func stripWithNothingMadeLeavesNoUndoEntry() {
        var s = CageSession(cage: PatchFillTests.grid(2, removed: []))
        let before = s.cage
        let faces = s.strokeStrip([0, 0, 0, 0, 0, 0], normals: Self.up, width: 1, startEdge: nil, weldRadius: 0.1, surface: nil)
        #expect(faces == 0)
        #expect(s.cage == before)
        #expect(s.undoStack.isEmpty && s.edits == 0)
    }

    @Test func stripEndWeldsOntoNearbyVertex() {
        // one quad at x = 4...5 whose left side is where the strip ends
        var m = PolyMesh(positions: [4, -0.5, 0.01, 5, -0.5, 0.01, 5, 0.5, 0.01, 4, 0.5, 0.01])
        m.appendFace([0, 1, 2, 3])
        var s = CageSession(cage: m)
        let faces = s.strokeStrip(Self.line, normals: Self.up, width: 1, startEdge: nil, weldRadius: 0.1, surface: nil)
        #expect(faces == 4)
        #expect(s.cage.faceCount == 5)
        #expect(s.cage.vertexCount == 4 + 10 - 2)
        #expect(CageDrawTests.directedUnique(s.cage))
        // the weld kept the existing vertex positions
        #expect(abs(s.cage.positions[2] - 0.01) < 1e-6)
        s.undo()
        #expect(s.cage == m)
    }

    @Test func contoursBridgeToTheLastRing() {
        var s = CageSession(cage: PolyMesh())
        #expect(s.addContour(Self.circleLoop(z: 0), count: 8, surface: nil) == 0)
        #expect(s.contourRing.count == 8)
        #expect(s.addContour(Self.circleLoop(z: 1), count: 8, surface: nil) == 8)
        #expect(s.addContour(Self.circleLoop(z: 2), count: 8, surface: nil) == 8)
        #expect(s.cage.faceCount == 16)
        #expect(s.cage.vertexCount == 24)
        #expect(CageDrawTests.directedUnique(s.cage))
        #expect(s.undoStack.count == 3)
        s.endContours()
        #expect(s.cage.faceCount == 16 && s.contourRing.isEmpty)
        #expect(s.addContour([0, 0, 0], count: 8, surface: nil) == 0)
    }

    @Test func contourRingsLineUp() {
        // The second loop starts elsewhere and runs the other way: its ring is aligned to the first, so each column
        // of the tube is straight (vertex i of both rings at the same angle).
        var s = CageSession(cage: PolyMesh())
        let a = Self.circleLoop(z: 0, n: 48)
        var b = [Float]()
        let n = 48
        for j in 0..<n {
            let i = (17 - j + n) % n
            b.append(a[i * 3]); b.append(a[i * 3 + 1]); b.append(1)
        }
        _ = s.addContour(a, count: 8, surface: nil)
        let r0 = s.contourRing
        #expect(s.addContour(b, count: 8, surface: nil) == 8)
        let r1 = s.contourRing
        for i in 0..<8 {
            let p = s.cage.position(Int(r0[i])), q = s.cage.position(Int(r1[i]))
            #expect(simd_distance(SIMD2(p.x, p.y), SIMD2(q.x, q.y)) < 1e-3)
        }
    }

    @Test func endContoursRemovesALoneRing() {
        var s = CageSession(cage: PatchFillTests.grid(2, removed: []))
        let before = s.cage
        _ = s.addContour(Self.circleLoop(z: 0), count: 8, surface: nil)
        #expect(s.cage.vertexCount == before.vertexCount + 8)
        #expect(s.undoStack.count == 1)
        s.endContours()
        #expect(s.cage == before)
        #expect(s.undoStack.isEmpty && s.edits == 0 && s.contourRing.isEmpty)
    }

    /// Two tubes (rings at z = 0, 1 and z = 3, 4), 8 vertices per ring, ring k = ids 8k..<8k+8.
    static func twoTubes() -> PolyMesh {
        var pos = [Float]()
        for z: Float in [0, 1, 3, 4] { pos += PatchFillTests.circle(8, z: z) }
        var m = PolyMesh(positions: pos)
        func ring(_ k: Int) -> [Int32] { (0..<8).map { Int32(k * 8 + $0) } }
        _ = CageStrokes.bridge(&m, ring(0), ring(1), closed: true, segments: 1, surface: nil)
        _ = CageStrokes.bridge(&m, ring(2), ring(3), closed: true, segments: 1, surface: nil)
        return m
    }

    @Test func bridgeSelectionJoinsTwoBorderLoops() {
        var s = CageSession(cage: Self.twoTubes())
        let before = s.cage
        #expect(s.bridgeSelection(segments: 1, surface: nil) == nil)   // nothing selected
        #expect(s.undoStack.isEmpty)
        s.selectBorder(8, 9, extend: false)
        #expect(s.selectedVertexIDs.count == 8)
        s.selectBorder(16, 17, extend: true)
        #expect(s.selectedVertexIDs.count == 16)
        let r = s.bridgeSelection(segments: 1, surface: nil)
        #expect(r?.quads == 8)
        #expect(s.cage.faceCount == before.faceCount + 8)
        #expect(CageDrawTests.directedUnique(s.cage))
        #expect(s.undoStack.count == 1)
        s.undo()
        #expect(s.cage == before)
        // an interior edge selects nothing
        s.selectBorder(0, 8, extend: false)
        #expect(s.selectedVertexIDs.isEmpty)
    }

    @Test func fillHoleFillsAndUndoRestores() {
        let hole = PatchFillTests.grid(4, removed: [5, 6, 9, 10])
        var s = CageSession(cage: hole)
        let r = s.fillHole(6, 7, surface: nil)
        #expect(r?.faces == 4)
        #expect(s.cage.faceCount == hole.faceCount + 4)
        #expect(s.edits == 1)
        s.undo()
        #expect(s.cage == hole)
    }

    @Test func fillHoleOnInteriorOrOuterBorderIsNil() {
        var s = CageSession(cage: PatchFillTests.grid(4, removed: []))
        let before = s.cage
        #expect(s.fillHole(6, 7, surface: nil) == nil)    // interior edge
        #expect(s.fillHole(0, 1, surface: nil) == nil)    // outer border
        #expect(s.cage == before)
        #expect(s.undoStack.isEmpty && s.edits == 0)
    }
}
