import Foundation
import simd

/// What a click selects in the cage editor.
public enum CageSelectMode: String, Sendable, Codable, CaseIterable { case vertices, faces }

/// An editing session on a quad cage: the cage, the selection (as masks), and the undo history. Plain value data with
/// pure mutations; the app owns one per open retopology. Snapshots are whole cages (a few hundred KB at 10k quads), kept
/// up to `undoLimit`.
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

    private mutating func resizeMasks() {
        selectedVertices = [Bool](repeating: false, count: cage.vertexCount)
        selectedFaces = [Bool](repeating: false, count: cage.faceCount)
    }

    // MARK: selection

    public mutating func selectVertex(_ v: Int32, extend: Bool) {
        guard v >= 0, Int(v) < selectedVertices.count else { return }
        if extend {
            selectedVertices[Int(v)].toggle()
        } else {
            for i in 0..<selectedVertices.count { selectedVertices[i] = false }
            selectedVertices[Int(v)] = true
        }
    }

    public mutating func selectFace(_ f: Int32, extend: Bool) {
        guard f >= 0, Int(f) < selectedFaces.count else { return }
        if extend {
            selectedFaces[Int(f)].toggle()
        } else {
            for i in 0..<selectedFaces.count { selectedFaces[i] = false }
            selectedFaces[Int(f)] = true
        }
    }

    /// extend: toggles each id; else selects exactly these.
    public mutating func selectVertices(_ ids: [Int32], extend: Bool) {
        if !extend { for i in 0..<selectedVertices.count { selectedVertices[i] = false } }
        for v in ids where v >= 0 && Int(v) < selectedVertices.count {
            if extend { selectedVertices[Int(v)].toggle() } else { selectedVertices[Int(v)] = true }
        }
    }

    public mutating func clearSelection() {
        for i in 0..<selectedVertices.count { selectedVertices[i] = false }
        for i in 0..<selectedFaces.count { selectedFaces[i] = false }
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

    /// Moves vertices without a checkpoint (during a drag). `positions` is xyz flat, 3 per id.
    public mutating func setPositions(_ ids: [Int32], _ positions: [Float]) {
        CageEdit.move(&cage, ids, to: positions)
    }

    public mutating func undo() {
        guard let last = undoStack.popLast() else { return }
        redoStack.append(cage)
        cage = last
        resizeMasks()
        edits += 1
    }

    public mutating func redo() {
        guard let next = redoStack.popLast() else { return }
        undoStack.append(cage)
        cage = next
        resizeMasks()
        edits += 1
    }

    public mutating func markSaved() { edits = 0 }

    /// A new cage (start over): clears the selection and the history.
    public mutating func replace(_ cage: PolyMesh) {
        self.cage = cage
        undoStack.removeAll()
        redoStack.removeAll()
        edits = 0
        resizeMasks()
    }

    // MARK: edits

    /// Deletes the selected vertices (vertices mode) or faces (faces mode), with a checkpoint. No-op without a selection.
    public mutating func deleteSelection() {
        let ids = mode == .vertices ? selectedVertexIDs : selectedFaceIDs
        if ids.isEmpty { return }
        checkpoint()
        if mode == .vertices { CageEdit.deleteVertices(&cage, ids) } else { CageEdit.deleteFaces(&cage, ids) }
        resizeMasks()
    }

    /// Merges the selected vertices (two or more) at their average, then puts the merged vertex on `surface` when given.
    /// The merged vertex becomes the selection.
    public mutating func mergeSelection(surface: SurfaceIndex?) {
        let ids = selectedVertexIDs
        if ids.count < 2 { return }
        checkpoint()
        let merged = CageEdit.merge(&cage, ids).merged
        if merged >= 0, let surface { CageEdit.snap(&cage, [merged], to: surface) }
        resizeMasks()
        if merged >= 0 { selectedVertices[Int(merged)] = true }
    }
}

/// What the overlay draws, by kind (the app maps kinds to colours).
public enum CageOverlay {
    public enum EdgeKind: UInt8 { case normal = 0, boundary = 1, selected = 2 }
    public enum VertexKind: UInt8 { case normal = 0, pole = 1, selected = 2 }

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

    /// A kind per vertex: selected, then pole (interior valence other than 4; unused vertices are never poles), else normal.
    public static func vertices(_ s: CageSession) -> [UInt8] {
        let (val, bv) = CageEdit.valence(s.cage)
        var out = [UInt8](repeating: VertexKind.normal.rawValue, count: val.count)
        for v in 0..<val.count {
            if s.selectedVertices[v] { out[v] = VertexKind.selected.rawValue }
            else if val[v] > 0 && !bv[v] && val[v] != 4 { out[v] = VertexKind.pole.rawValue }
        }
        return out
    }
}
