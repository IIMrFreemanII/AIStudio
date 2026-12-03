import Foundation
import simd

/// What a click selects in the cage editor.
public enum CageSelectMode: String, Sendable, Codable, CaseIterable { case vertices, faces }

/// An editing session on a quad cage: the cage, the selection (as masks), and the undo history. Plain value data with
/// pure mutations; the app owns one per open retopology. Snapshots are whole cages (a few hundred KB at 10k quads), kept
/// up to `undoLimit`. With `symmetry` set, moves, selection, merge, loop cut and the other edits act on both sides.
public struct CageSession: Sendable, Equatable {
    public private(set) var cage: PolyMesh
    public var mode: CageSelectMode = .vertices
    /// One flag per vertex / face of the cage.
    public private(set) var selectedVertices: [Bool]
    public private(set) var selectedFaces: [Bool]
    public private(set) var undoStack: [PolyMesh] = []
    public private(set) var redoStack: [PolyMesh] = []
    /// Changes since the start or the last `markSaved()`.
    public private(set) var edits = 0
    public static let undoLimit = 50

    /// Mirror plane; setting it recomputes `partners` (as does every topology change while it is set).
    public var symmetry: Symmetry.Plane? { didSet { rebuildPartners() } }
    /// Distance within which a reflected vertex finds its partner; the app sets it from the model size via `setSymmetry`.
    public var symmetryTolerance: Float = 1e-3
    /// Mirror partner of every vertex (-1 none, itself on the plane); empty without symmetry.
    public private(set) var partners: [Int32] = []
    /// The selected edge loop, used by slide and dissolve. Any other selection change clears it.
    public private(set) var loop: CageLoop?
    private var slideBase: [Float]?

    // Quad Draw state
    /// The vertices picked for the face being built, in order (existing ones and new points).
    public private(set) var drawPicks: [Int32] = []
    /// Points created by the current build that no face uses yet (removed if the build is cancelled).
    public private(set) var drawLoose: [Int32] = []
    private var drawBase: PolyMesh?          // the cage before the current build (nil: no build checkpoint)
    private var drawDepth = 0                // undoStack.count right after the build's checkpoint
    private var extrudeA: Int32 = -1, extrudeB: Int32 = -1   // the strip's new vertices (-1: none)
    private var extrudeBase: [Float] = []    // their starting positions, 6 floats

    // Contour state
    /// The last contour ring, which the next contour bridges to (empty: no contour chain).
    public private(set) var contourRing: [Int32] = []
    private var contourBase: PolyMesh?       // the cage before a lone first ring (nil once it was bridged)

    public init(cage: PolyMesh) {
        self.cage = cage
        selectedVertices = [Bool](repeating: false, count: cage.vertexCount)
        selectedFaces = [Bool](repeating: false, count: cage.faceCount)
    }

    public var selectedVertexIDs: [Int32] { Self.ids(selectedVertices) }
    public var selectedFaceIDs: [Int32] { Self.ids(selectedFaces) }
    public var stats: CageStats { CageEdit.stats(cage) }

    private static func ids(_ mask: [Bool]) -> [Int32] {
        var out = [Int32]()
        for i in 0..<mask.count where mask[i] { out.append(Int32(i)) }
        return out
    }

    private mutating func rebuildPartners() {
        if let plane = symmetry {
            partners = CageMirror.partners(cage.positions, plane: plane, tolerance: symmetryTolerance)
        } else {
            partners = []
        }
    }

    /// Sets (or clears, with nil) the mirror plane and the partner tolerance, rebuilding the partners once.
    public mutating func setSymmetry(_ plane: Symmetry.Plane?, tolerance: Float) {
        symmetry = nil
        symmetryTolerance = tolerance
        symmetry = plane
    }

    /// After any change of vertex or face count: new masks, no loop, partners rebuilt.
    private mutating func topologyChanged() {
        selectedVertices = [Bool](repeating: false, count: cage.vertexCount)
        selectedFaces = [Bool](repeating: false, count: cage.faceCount)
        loop = nil
        slideBase = nil
        rebuildPartners()
    }

    @inline(__always) private func partner(of v: Int32) -> Int32 {
        symmetry != nil && v >= 0 && Int(v) < partners.count ? partners[Int(v)] : -1
    }

    /// The face whose vertices are all partners of face `f`'s vertices (found among the faces at the first partner
    /// vertex, using `vf` the vertex-to-faces table); -1 if none.
    private func partnerFace(_ f: Int32, _ vf: (start: [Int32], faces: [Int32]), scratch: inout [Int32]) -> Int32 {
        let s = Int(cage.faceStart[Int(f)]), e = Int(cage.faceStart[Int(f) + 1])
        scratch.removeAll(keepingCapacity: true)
        for i in s..<e {
            let p = partner(of: cage.faceVerts[i])
            if p < 0 { return -1 }
            scratch.append(p)
        }
        let first = scratch[0]
        scratch.sort()
        for k in Int(vf.start[Int(first)])..<Int(vf.start[Int(first) + 1]) {
            let g = Int(vf.faces[k])
            let gs = Int(cage.faceStart[g]), ge = Int(cage.faceStart[g + 1])
            if ge - gs != scratch.count { continue }
            var all = true
            for i in gs..<ge where !scratch.contains(cage.faceVerts[i]) { all = false; break }
            if all { return Int32(g) }
        }
        return -1
    }

    /// Vertex → faces CSR of the cage.
    private func vertexFaces() -> (start: [Int32], faces: [Int32]) {
        let a = CageLoops.adjacency(cage)
        return (a.vStart, a.vFaces)
    }

    // MARK: selection

    public mutating func selectVertex(_ v: Int32, extend: Bool) {
        endDrawBuild()
        guard v >= 0, Int(v) < selectedVertices.count else { return }
        loop = nil
        let p = partner(of: v)
        if extend {
            let state = !selectedVertices[Int(v)]
            selectedVertices[Int(v)] = state
            if p >= 0 { selectedVertices[Int(p)] = state }
        } else {
            for i in 0..<selectedVertices.count { selectedVertices[i] = false }
            selectedVertices[Int(v)] = true
            if p >= 0 { selectedVertices[Int(p)] = true }
        }
    }

    /// Takes the vertex (and its mirror partner) out of the selection.
    public mutating func deselectVertex(_ v: Int32) {
        endDrawBuild()
        guard v >= 0, Int(v) < selectedVertices.count else { return }
        loop = nil
        selectedVertices[Int(v)] = false
        let p = partner(of: v)
        if p >= 0 { selectedVertices[Int(p)] = false }
    }

    public mutating func selectFace(_ f: Int32, extend: Bool) {
        endDrawBuild()
        guard f >= 0, Int(f) < selectedFaces.count else { return }
        loop = nil
        var pf: Int32 = -1
        if symmetry != nil {
            var scratch = [Int32]()
            pf = partnerFace(f, vertexFaces(), scratch: &scratch)
        }
        if extend {
            let state = !selectedFaces[Int(f)]
            selectedFaces[Int(f)] = state
            if pf >= 0 { selectedFaces[Int(pf)] = state }
        } else {
            for i in 0..<selectedFaces.count { selectedFaces[i] = false }
            selectedFaces[Int(f)] = true
            if pf >= 0 { selectedFaces[Int(pf)] = true }
        }
    }

    /// extend: toggles each id; else selects exactly these.
    public mutating func selectVertices(_ ids: [Int32], extend: Bool) {
        endDrawBuild()
        loop = nil
        if !extend { for i in 0..<selectedVertices.count { selectedVertices[i] = false } }
        for v in ids where v >= 0 && Int(v) < selectedVertices.count {
            if extend { selectedVertices[Int(v)].toggle() } else { selectedVertices[Int(v)] = true }
        }
    }

    public mutating func clearSelection() {
        endDrawBuild()
        loop = nil
        for i in 0..<selectedVertices.count { selectedVertices[i] = false }
        for i in 0..<selectedFaces.count { selectedFaces[i] = false }
    }

    /// Selects the edge loop through edge (a, b) (vertices mode) and stores it as `loop`. extend adds it to the
    /// selection, or takes it out when all of it is already selected. With symmetry the mirror loop's vertices are
    /// selected too, but only the first loop is stored.
    public mutating func selectLoop(_ a: Int32, _ b: Int32, extend: Bool) {
        endDrawBuild()
        guard let found = CageLoops.edgeLoop(cage, a, b) else { return }
        mode = .vertices
        if !extend {
            for i in 0..<selectedVertices.count { selectedVertices[i] = false }
            for i in 0..<selectedFaces.count { selectedFaces[i] = false }
        }
        var all = extend
        if extend { for v in found.vertices where !selectedVertices[Int(v)] { all = false; break } }
        let state = !all
        for v in found.vertices {
            selectedVertices[Int(v)] = state
            let p = partner(of: v)
            if p >= 0 { selectedVertices[Int(p)] = state }
        }
        loop = found
    }

    /// Selects the faces of the edge ring through edge (a, b) (faces mode); extend as for `selectLoop`.
    public mutating func selectRing(_ a: Int32, _ b: Int32, extend: Bool, stopAtPoles: Bool = true) {
        endDrawBuild()
        guard let ring = CageLoops.edgeRing(cage, a, b, stopAtPoles: stopAtPoles) else { return }
        mode = .faces
        loop = nil
        if !extend {
            for i in 0..<selectedVertices.count { selectedVertices[i] = false }
            for i in 0..<selectedFaces.count { selectedFaces[i] = false }
        }
        var faces = ring.faces
        if symmetry != nil {
            let vf = vertexFaces()
            var scratch = [Int32]()
            for f in ring.faces {
                let p = partnerFace(f, vf, scratch: &scratch)
                if p >= 0 { faces.append(p) }
            }
        }
        var all = extend
        if extend { for f in faces where !selectedFaces[Int(f)] { all = false; break } }
        for f in faces { selectedFaces[Int(f)] = !all }
    }

    // MARK: history

    /// Pushes the cage on the undo stack (dropping the oldest past `undoLimit`), clears redo, edits += 1. Call once before
    /// an edit (a whole drag is one checkpoint).
    public mutating func checkpoint() {
        undoStack.append(cage)
        if undoStack.count > Self.undoLimit { undoStack.removeFirst(undoStack.count - Self.undoLimit) }
        redoStack.removeAll()
        edits += 1
    }

    /// Takes back the last checkpoint without restoring it (a press that ended up not moving anything).
    public mutating func discardCheckpoint() {
        guard !undoStack.isEmpty else { return }
        undoStack.removeLast()
        edits = max(0, edits - 1)
    }

    /// Moves vertices without a checkpoint (during a drag). `positions` is xyz flat, 3 per id. With symmetry the
    /// partners move to the mirrored positions, and vertices on the plane stay on it.
    public mutating func setPositions(_ ids: [Int32], _ positions: [Float]) {
        if let plane = symmetry {
            let m = CageMirror.mirrored(ids: ids, positions: positions, partners: partners, plane: plane)
            CageEdit.move(&cage, m.ids, to: m.positions)
        } else {
            CageEdit.move(&cage, ids, to: positions)
        }
    }

    public mutating func undo() {
        endDrawBuild()
        guard let last = undoStack.popLast() else { return }
        redoStack.append(cage)
        cage = last
        topologyChanged()
        edits += 1
    }

    public mutating func redo() {
        endDrawBuild()
        guard let next = redoStack.popLast() else { return }
        undoStack.append(cage)
        cage = next
        topologyChanged()
        edits += 1
    }

    public mutating func markSaved() { edits = 0 }

    /// A new cage (start over): clears the selection and the history.
    public mutating func replace(_ cage: PolyMesh) {
        endDrawBuild()
        self.cage = cage
        undoStack.removeAll()
        redoStack.removeAll()
        edits = 0
        topologyChanged()
    }

    // MARK: quad draw

    /// Ends a build or strip in progress, and the contour chain: picks that formed no face are dropped, loose points stay
    /// as plain vertices.
    private mutating func endDrawBuild() {
        endQuadDraw()
        contourRing = []
        contourBase = nil
    }

    /// Ends a build or strip in progress (the contour chain is left alone).
    private mutating func endQuadDraw() {
        drawPicks.removeAll()
        drawLoose.removeAll()
        drawBase = nil
        extrudeA = -1; extrudeB = -1
        extrudeBase.removeAll()
    }

    private mutating func beginBuildIfNeeded() {
        if drawBase == nil {
            drawBase = cage
            checkpoint()
            drawDepth = undoStack.count
        }
    }

    /// Picks an existing vertex for the face being built (the first pick of a build makes a checkpoint). Picking the
    /// first pick again with 3 or more picks commits the face. A vertex already picked (other than that) is ignored.
    /// Returns the new face when it committed.
    public mutating func drawPick(_ v: Int32, normal: SIMD3<Float>?) -> Int32? {
        guard v >= 0, Int(v) < cage.vertexCount else { return nil }
        if drawPicks.count >= 3, v == drawPicks[0] { return drawCommit(normal: normal) }
        if drawPicks.contains(v) || drawPicks.count >= 4 { return nil }
        extrudeA = -1; extrudeB = -1
        beginBuildIfNeeded()
        drawPicks.append(v)
        return drawPicks.count == 4 ? drawCommit(normal: normal) : nil
    }

    /// Adds a new point at `p` (already on the surface) and picks it. Returns the new face when it committed.
    public mutating func drawPoint(_ p: SIMD3<Float>, normal: SIMD3<Float>?) -> Int32? {
        if drawPicks.count >= 4 { return nil }
        extrudeA = -1; extrudeB = -1
        beginBuildIfNeeded()
        let v = CageDraw.addVertex(&cage, p)
        selectedVertices.append(false)
        if symmetry != nil { partners.append(-1) }
        drawLoose.append(v)
        drawPicks.append(v)
        return drawPicks.count == 4 ? drawCommit(normal: normal) : nil
    }

    /// Makes a face from 3 (triangle) or 4 picks. On success the picks are cleared and the build ends; if the face is
    /// rejected (it would overlap the cage) the picks stay and nil is returned.
    @discardableResult
    public mutating func drawCommit(normal: SIMD3<Float>?) -> Int32? {
        guard drawPicks.count == 3 || drawPicks.count == 4 else { return nil }
        guard let f = CageDraw.addFace(&cage, drawPicks, normal: normal) else { return nil }
        endDrawBuild()
        topologyChanged()
        return f
    }

    /// Cancels the build: restores the cage to the build's checkpoint (taking it off the undo stack, no redo entry) and
    /// clears picks and loose points.
    public mutating func drawCancel() {
        if let base = drawBase {
            let extra = min(undoStack.count, max(1, undoStack.count - drawDepth + 1))
            undoStack.removeLast(extra)
            edits = max(0, edits - extra)
            cage = base
            endDrawBuild()
            topologyChanged()
        } else {
            endDrawBuild()
        }
    }

    /// Begins growing a strip on boundary edge (a, b): checkpoint, then a quad whose new vertices start at a and b.
    /// Returns the new vertices (next to a, next to b), or nil if (a, b) isn't a boundary edge.
    public mutating func beginExtrude(_ a: Int32, _ b: Int32) -> (Int32, Int32)? {
        endDrawBuild()
        guard a >= 0, b >= 0, Int(a) < cage.vertexCount, Int(b) < cage.vertexCount,
              CageDraw.isBoundaryEdge(cage, a, b) else { return nil }
        let pa = cage.position(Int(a)), pb = cage.position(Int(b))
        checkpoint()
        guard let r = CageDraw.extrude(&cage, a, b, pa: pa, pb: pb) else { discardCheckpoint(); return nil }
        topologyChanged()
        extrudeA = r.na; extrudeB = r.nb
        extrudeBase = [pa.x, pa.y, pa.z, pb.x, pb.y, pb.z]
        return (r.na, r.nb)
    }

    /// Moves the strip's two new vertices (no checkpoint).
    public mutating func moveExtrude(_ pa: SIMD3<Float>, _ pb: SIMD3<Float>) {
        guard extrudeA >= 0 else { return }
        CageEdit.move(&cage, [extrudeA, extrudeB], to: [pa.x, pa.y, pa.z, pb.x, pb.y, pb.z])
    }

    /// Ends the strip. If the new vertices never moved, the checkpoint is reverted. Otherwise each pair of `welds`
    /// (new vertex, existing vertex to weld it into) is welded.
    public mutating func endExtrude(welds: [(Int32, Int32)]) {
        guard extrudeA >= 0 else { return }
        let a = Int(extrudeA) * 3, b = Int(extrudeB) * 3
        let moved = cage.positions[a] != extrudeBase[0] || cage.positions[a + 1] != extrudeBase[1] || cage.positions[a + 2] != extrudeBase[2]
            || cage.positions[b] != extrudeBase[3] || cage.positions[b + 1] != extrudeBase[4] || cage.positions[b + 2] != extrudeBase[5]
        endDrawBuild()
        if !moved, let last = undoStack.popLast() {
            edits = max(0, edits - 1)
            cage = last
            topologyChanged()
            return
        }
        var pend = [Int32]()
        for (v, w) in welds { pend.append(v); pend.append(w) }
        var i = 0
        while i + 1 < pend.count {
            let v = pend[i], w = pend[i + 1]
            i += 2
            if v == w || v < 0 || w < 0 || Int(v) >= cage.vertexCount || Int(w) >= cage.vertexCount { continue }
            let r = CageDraw.weld(&cage, v, into: w)
            var j = i
            while j < pend.count { pend[j] = pend[j] >= 0 ? r.map[Int(pend[j])] : -1; j += 1 }
        }
        topologyChanged()
    }

    /// Welds v into w as one undoable step (after a vertex drag that ends on another vertex).
    public mutating func weld(_ v: Int32, into w: Int32) {
        endDrawBuild()
        let n = cage.vertexCount
        guard v != w, v >= 0, w >= 0, Int(v) < n, Int(w) < n else { return }
        checkpoint()
        CageDraw.weld(&cage, v, into: w)
        topologyChanged()
    }

    // MARK: strokes

    /// Pops the last checkpoint back into the cage (no redo entry); redo is what it was before the checkpoint.
    private mutating func restoreCheckpoint(redo: [PolyMesh]) {
        if let last = undoStack.popLast() { cage = last }
        redoStack = redo
        edits = max(0, edits - 1)
    }

    /// Adds a quad strip along a stroke (one undo step). Returns faces made (0: nothing changed, no undo entry).
    public mutating func strokeStrip(_ stroke: [Float], normals: [Float], width: Float, startEdge: (Int32, Int32)?, weldRadius: Float, surface: SurfaceIndex?) -> Int {
        endDrawBuild()
        let redo = redoStack
        checkpoint()
        let nv0 = cage.vertexCount
        let r = CageStrokes.strip(&cage, stroke: stroke, normals: normals, width: width, startEdge: startEdge)
        if r.faces == 0 { restoreCheckpoint(redo: redo); return 0 }
        if let surface {
            var ids = [Int32]()
            for v in r.left where Int(v) >= nv0 { ids.append(v) }
            for v in r.right where Int(v) >= nv0 { ids.append(v) }
            CageEdit.snap(&cage, ids, to: surface)
        }
        if weldRadius > 0 {
            var cand = [r.left[r.left.count - 1], r.right[r.right.count - 1]]
            if startEdge == nil { cand.append(r.left[0]); cand.append(r.right[0]) }
            var inStrip = [Bool](repeating: false, count: cage.vertexCount)
            for v in r.left { inStrip[Int(v)] = true }
            for v in r.right { inStrip[Int(v)] = true }
            var pend = [Int32]()    // (vertex, target) pairs
            let r2 = weldRadius * weldRadius
            for v in cand {
                let p = cage.position(Int(v))
                var best: Int32 = -1
                var bestD = r2
                for w in 0..<nv0 where !inStrip[w] {
                    var taken = false
                    var k = 1
                    while k < pend.count { if pend[k] == Int32(w) { taken = true; break }; k += 2 }
                    if taken { continue }
                    let q = cage.position(w) - p
                    let d = (q * q).sum()
                    if d <= bestD { bestD = d; best = Int32(w) }
                }
                if best >= 0 { pend.append(v); pend.append(best) }
            }
            var i = 0
            while i + 1 < pend.count {
                let v = pend[i], w = pend[i + 1]
                i += 2
                if v == w || v < 0 || w < 0 || Int(v) >= cage.vertexCount || Int(w) >= cage.vertexCount { continue }
                let m = CageDraw.weld(&cage, v, into: w)
                var j = i
                while j < pend.count { pend[j] = pend[j] >= 0 ? m.map[Int(pend[j])] : -1; j += 1 }
            }
        }
        topologyChanged()
        return r.faces
    }

    /// Adds a contour ring from a closed section loop; from the second ring on, bridges it to the previous ring with quads (one undo step each). Returns faces made.
    public mutating func addContour(_ loop: [Float], count: Int, surface: SurfaceIndex?) -> Int {
        guard loop.count >= 9 else { return 0 }
        endQuadDraw()
        let n = min(256, max(3, count))
        let redo = redoStack
        if contourRing.isEmpty {
            contourBase = cage
            checkpoint()
            contourRing = CageStrokes.ring(&cage, loop: loop, count: n)
            topologyChanged()
            return 0
        }
        checkpoint()
        let prev0 = cage.position(Int(contourRing[0])), prev1 = cage.position(Int(contourRing[1 % contourRing.count]))
        var prevC = SIMD3<Float>.zero, loopC = SIMD3<Float>.zero
        for v in contourRing { prevC += cage.position(Int(v)) }
        prevC /= Float(contourRing.count)
        let lp = loop.count / 3
        for i in 0..<lp { loopC += SIMD3(loop[i * 3], loop[i * 3 + 1], loop[i * 3 + 2]) }
        loopC /= Float(lp)
        let ring = CageStrokes.ring(&cage, loop: CageStrokes.aligned(loop, start: prev0, next: prev1, axis: loopC - prevC),
                                    count: n)
        let r = CageStrokes.bridge(&cage, contourRing, ring, closed: true, segments: 1, surface: surface)
        if r.quads + r.triangles == 0 { restoreCheckpoint(redo: redo); return 0 }
        contourBase = nil
        contourRing = ring
        topologyChanged()
        return r.quads + r.triangles
    }

    /// Ends the contour chain; a lone first ring (never bridged) is removed again, with its undo entry.
    public mutating func endContours() {
        if let base = contourBase {
            cage = base
            _ = undoStack.popLast()
            edits = max(0, edits - 1)
            topologyChanged()
        }
        contourRing = []
        contourBase = nil
    }

    /// Selects the whole boundary loop through border edge (a, b) (vertices mode); with symmetry, the partners too.
    public mutating func selectBorder(_ a: Int32, _ b: Int32, extend: Bool) {
        endDrawBuild()
        guard let found = CageStrokes.boundaryLoop(cage, a, b) else { return }
        mode = .vertices
        loop = nil
        if !extend {
            for i in 0..<selectedVertices.count { selectedVertices[i] = false }
            for i in 0..<selectedFaces.count { selectedFaces[i] = false }
        }
        for v in found.verts {
            selectedVertices[Int(v)] = true
            let p = partner(of: v)
            if p >= 0 { selectedVertices[Int(p)] = true }
        }
    }

    /// Bridges the two border chains in the vertex selection (one undo step). nil when the selection isn't exactly two chains of the same kind (both closed or both open).
    public mutating func bridgeSelection(segments: Int, surface: SurfaceIndex?) -> BridgeResult? {
        endDrawBuild()
        let chains = CageStrokes.borderChains(cage, selected: selectedVertices)
        guard chains.count == 2, chains[0].closed == chains[1].closed else { return nil }
        let redo = redoStack
        checkpoint()
        let r = CageStrokes.bridge(&cage, chains[0].verts, chains[1].verts, closed: chains[0].closed, segments: segments, surface: surface)
        if r.quads + r.triangles == 0 { restoreCheckpoint(redo: redo); return r }
        topologyChanged()
        return r
    }

    /// Patch-fills the closed boundary loop through border edge (a, b) (one undo step). nil when it isn't a closed hole.
    public mutating func fillHole(_ a: Int32, _ b: Int32, surface: SurfaceIndex?) -> PatchFillResult? {
        endDrawBuild()
        guard let found = CageStrokes.boundaryLoop(cage, a, b), found.closed else { return nil }
        let redo = redoStack
        checkpoint()
        guard let r = PatchFill.fillLoop(&cage, loop: found.verts, surface: surface) else {
            restoreCheckpoint(redo: redo)
            return nil
        }
        topologyChanged()
        return r
    }

    // MARK: edits

    /// Deletes the selected vertices (vertices mode) or faces (faces mode), with a checkpoint. No-op without a selection.
    /// With symmetry the selection already holds both sides.
    public mutating func deleteSelection() {
        endDrawBuild()
        let ids = mode == .vertices ? selectedVertexIDs : selectedFaceIDs
        if ids.isEmpty { return }
        checkpoint()
        if mode == .vertices { CageEdit.deleteVertices(&cage, ids) } else { CageEdit.deleteFaces(&cage, ids) }
        topologyChanged()
    }

    /// Merges the selected vertices (two or more) at their average, then puts the merged vertex on `surface` when given.
    /// The merged vertex becomes the selection. With symmetry each side merges separately (vertices on the plane go with
    /// the positive side); a side with fewer than 2 vertices is skipped.
    public mutating func mergeSelection(surface: SurfaceIndex?) {
        endDrawBuild()
        let ids = selectedVertexIDs
        if ids.count < 2 { return }
        guard let plane = symmetry else {
            checkpoint()
            let merged = CageEdit.merge(&cage, ids).merged
            if merged >= 0, let surface { CageEdit.snap(&cage, [merged], to: surface) }
            topologyChanged()
            if merged >= 0 { selectedVertices[Int(merged)] = true }
            return
        }
        let a = plane.axis.index
        var pos = [Int32](), neg = [Int32]()
        for v in ids {
            if cage.positions[Int(v) * 3 + a] - plane.offset >= -symmetryTolerance { pos.append(v) } else { neg.append(v) }
        }
        let doPos = pos.count >= 2, doNeg = neg.count >= 2
        if !doPos && !doNeg { return }
        checkpoint()
        var merged = [Int32]()
        var rest = doNeg ? neg : pos
        if doPos {
            let r = CageEdit.merge(&cage, pos)
            if doNeg {
                var mapped = [Int32]()
                for v in rest where r.map[Int(v)] >= 0 { mapped.append(r.map[Int(v)]) }
                rest = mapped
            }
            if r.merged >= 0 { merged.append(r.merged) }
        }
        if doNeg {
            let r = CageEdit.merge(&cage, rest)
            if doPos { for i in 0..<merged.count { merged[i] = r.map[Int(merged[i])] } }
            if r.merged >= 0 { merged.append(r.merged) }
        }
        merged = merged.filter { $0 >= 0 }
        if let surface, !merged.isEmpty { CageEdit.snap(&cage, merged, to: surface) }
        topologyChanged()
        for v in merged { selectedVertices[Int(v)] = true }
    }

    /// Loop cut across the edge ring through (a, b): one new vertex per ring edge at `t` from a to b, snapped to
    /// `surface`. With symmetry the mirror ring is cut too, unless it is the same ring. The new loop is selected and
    /// stored as `loop`. nil if (a, b) isn't an edge.
    @discardableResult
    public mutating func insertLoop(_ a: Int32, _ b: Int32, t: Float = 0.5, stopAtPoles: Bool = true, surface: SurfaceIndex?) -> CageLoop? {
        endDrawBuild()
        guard let ring = CageLoops.edgeRing(cage, a, b, stopAtPoles: stopAtPoles) else { return nil }
        // the mirror edge, from the partners of the old vertices (a cut only appends vertices)
        var pa: Int32 = -1, pb: Int32 = -1
        var mirror = false
        if symmetry != nil {
            pa = partner(of: a); pb = partner(of: b)
            if pa >= 0 && pb >= 0 && CageLoops.ukey(pa, pb) != CageLoops.ukey(a, b) {
                if let r2 = CageLoops.edgeRing(cage, pa, pb, stopAtPoles: stopAtPoles) {
                    let k = CageLoops.ukey(a, b)
                    mirror = true
                    for i in 0..<(r2.edges.count / 2) where CageLoops.ukey(r2.edges[2 * i], r2.edges[2 * i + 1]) == k { mirror = false; break }
                }
            }
        }
        checkpoint()
        let nv0 = cage.vertexCount
        guard let first = CageLoops.insertLoop(&cage, ring: ring, t: t) else { discardCheckpoint(); return nil }
        var second: CageLoop?
        if mirror, let ring2 = CageLoops.edgeRing(cage, pa, pb, stopAtPoles: stopAtPoles) {
            // pa runs to pb as a runs to b, so the same t mirrors
            second = CageLoops.insertLoop(&cage, ring: ring2, t: t)
        }
        let nv1 = cage.vertexCount
        if let surface, nv1 > nv0 {
            var ids = [Int32](); ids.reserveCapacity(nv1 - nv0)
            for v in nv0..<nv1 { ids.append(Int32(v)) }
            CageEdit.snap(&cage, ids, to: surface)
        }
        topologyChanged()
        mode = .vertices
        for v in first.vertices { selectedVertices[Int(v)] = true }
        if let second { for v in second.vertices { selectedVertices[Int(v)] = true } }
        loop = first
        return first
    }

    /// Starts a slide of the selected `loop`: remembers the positions and makes one checkpoint.
    public mutating func beginSlide() {
        endDrawBuild()
        slideBase = cage.positions
        checkpoint()
    }

    /// Slides the selected loop by `amount` in -1...1 from where `beginSlide` found it (+ to the left of the loop
    /// direction), snapped to `surface`; with symmetry the mirror side follows.
    public mutating func slide(_ amount: Float, surface: SurfaceIndex?) {
        guard let base = slideBase, let loop else { return }
        var (ids, pos) = CageLoops.slide(cage, loop: loop, amount: amount, base: base)
        if ids.isEmpty { return }
        if let surface { pos = surface.closestPoints(pos).points }
        if let plane = symmetry {
            let m = CageMirror.mirrored(ids: ids, positions: pos, partners: partners, plane: plane)
            ids = m.ids; pos = m.positions
        }
        CageEdit.move(&cage, ids, to: pos)
    }

    /// Ends a slide; when nothing moved the checkpoint is discarded.
    public mutating func endSlide() {
        if let base = slideBase, base == cage.positions { discardCheckpoint() }
        slideBase = nil
    }

    /// Removes the selected `loop` (and its mirror loop with symmetry, when different), with a checkpoint.
    public mutating func dissolveLoop() {
        endDrawBuild()
        guard let loop else { return }
        var other: CageLoop?
        if symmetry != nil, loop.vertices.count >= 2 {
            let pa = partner(of: loop.vertices[0]), pb = partner(of: loop.vertices[1])
            if pa >= 0 && pb >= 0, let l2 = CageLoops.edgeLoop(cage, pa, pb) {
                var same = false
                let n = loop.vertices.count
                for i in 0..<(loop.closed ? n : n - 1) where CageLoops.ukey(loop.vertices[i], loop.vertices[(i + 1) % n]) == CageLoops.ukey(pa, pb) { same = true; break }
                if !same { other = l2 }
            }
        }
        checkpoint()
        let map = CageLoops.dissolve(&cage, loop: loop)
        if var other {
            other.vertices = other.vertices.compactMap { map[Int($0)] >= 0 ? map[Int($0)] : nil }
            if other.vertices.count >= 2 { CageLoops.dissolve(&cage, loop: other) }
        }
        topologyChanged()
    }

    /// One relax step on the given vertices (weights 0...1, same order), snapped to `surface`; with symmetry the mirror
    /// side follows. No checkpoint: the app makes one per brush stroke.
    public mutating func relax(_ ids: [Int32], weights: [Float], strength: Float, surface: SurfaceIndex?) {
        endDrawBuild()
        if ids.isEmpty { return }
        var pos = CageRelax.relax(cage, ids: ids, weights: weights, strength: strength)
        if let surface { pos = surface.closestPoints(pos).points }
        var all = ids
        if let plane = symmetry {
            let m = CageMirror.mirrored(ids: ids, positions: pos, partners: partners, plane: plane)
            all = m.ids; pos = m.positions
        }
        CageEdit.move(&cage, all, to: pos)
    }
}

/// What the overlay draws, by kind (the app maps kinds to colours).
public enum CageOverlay {
    public enum EdgeKind: UInt8 { case normal = 0, boundary = 1, selected = 2 }
    /// `normal` is unused (plain vertices are `hidden`: the app draws no dot for them); kept for compatibility.
    public enum VertexKind: UInt8 { case normal = 0, pole = 1, selected = 2, hidden = 3 }

    /// Line endpoints (6 floats per unique edge) and a kind per edge. An edge is selected when both ends are selected
    /// (vertices mode) or it belongs to a selected face (faces mode). Selected wins over boundary.
    public static func edges(_ s: CageSession) -> (positions: [Float], kinds: [UInt8]) {
        let m = s.cage
        let (pairs, boundary, _) = CageEdit.edges(m)
        let ne = pairs.count / 2
        var kinds = [UInt8](repeating: EdgeKind.normal.rawValue, count: ne)
        var positions = [Float](repeating: 0, count: ne * 6)
        m.positions.withUnsafeBufferPointer { p in
            for e in 0..<ne {
                let a = Int(pairs[2 * e]) * 3, b = Int(pairs[2 * e + 1]) * 3
                let o = e * 6
                positions[o] = p[a]; positions[o + 1] = p[a + 1]; positions[o + 2] = p[a + 2]
                positions[o + 3] = p[b]; positions[o + 4] = p[b + 1]; positions[o + 5] = p[b + 2]
                if boundary[e] { kinds[e] = EdgeKind.boundary.rawValue }
            }
        }
        if s.mode == .vertices {
            let sel = s.selectedVertices
            for e in 0..<ne where sel[Int(pairs[2 * e])] && sel[Int(pairs[2 * e + 1])] {
                kinds[e] = EdgeKind.selected.rawValue
            }
        } else {
            // Edges are sorted by (a, b): binary-search each selected face's edges.
            for f in 0..<m.faceCount where s.selectedFaces[f] {
                let st = Int(m.faceStart[f]), en = Int(m.faceStart[f + 1])
                if en - st < 2 { continue }
                for i in st..<en {
                    let u = m.faceVerts[i], w = m.faceVerts[i + 1 < en ? i + 1 : st]
                    let a = min(u, w), b = max(u, w)
                    var lo = 0, hi = ne
                    while lo < hi {
                        let mid = (lo + hi) / 2
                        let pa = pairs[2 * mid], pb = pairs[2 * mid + 1]
                        if pa < a || (pa == a && pb < b) { lo = mid + 1 } else { hi = mid }
                    }
                    if lo < ne, pairs[2 * lo] == a, pairs[2 * lo + 1] == b { kinds[lo] = EdgeKind.selected.rawValue }
                }
            }
        }
        return (positions, kinds)
    }

    /// A kind per vertex: selected, then pole (interior valence other than 4; unused vertices are never poles), else hidden.
    public static func vertices(_ s: CageSession) -> [UInt8] {
        let (val, bv) = CageEdit.valence(s.cage)
        var out = [UInt8](repeating: VertexKind.hidden.rawValue, count: val.count)
        for v in 0..<val.count {
            if s.selectedVertices[v] { out[v] = VertexKind.selected.rawValue }
            else if val[v] > 0 && !bv[v] && val[v] != 4 { out[v] = VertexKind.pole.rawValue }
        }
        return out
    }
}
