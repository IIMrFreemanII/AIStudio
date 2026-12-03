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
}
