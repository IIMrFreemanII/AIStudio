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
}
