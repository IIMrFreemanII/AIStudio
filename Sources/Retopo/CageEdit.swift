import Foundation
import simd

/// Counts of an editable cage.
public struct CageStats: Sendable, Equatable {
    public var vertices = 0, faces = 0, quads = 0, triangles = 0, ngons = 0
    public var poles = 0            // interior vertices with valence != 4 (boundary vertices excluded)
    public var boundaryEdges = 0, nonManifoldEdges = 0
    public init() {}
}

/// Pure operations on an editable cage (a `PolyMesh` of quads, triangles and n-gons). Flat arrays in, flat arrays out;
/// vertex maps keep the order of the vertices that stay, and face order is preserved.
public enum CageEdit {
    // MARK: queries

    /// Sorted unique edge keys (lo << 32 | hi) and the face count of each.
    private static func edgeKeys(_ m: PolyMesh) -> (keys: [UInt64], counts: [Int32]) {
        var all = [UInt64]()
        all.reserveCapacity(m.faceVerts.count)
        let nv = Int32(m.vertexCount)
        m.faceVerts.withUnsafeBufferPointer { fv in
            for f in 0..<m.faceCount {
                let s = Int(m.faceStart[f]), e = Int(m.faceStart[f + 1])
                if e - s < 2 { continue }
                for i in s..<e {
                    let a = fv[i], b = fv[i + 1 < e ? i + 1 : s]
                    if a == b || a < 0 || b < 0 || a >= nv || b >= nv { continue }
                    let lo = UInt64(UInt32(min(a, b))), hi = UInt64(UInt32(max(a, b)))
                    all.append(lo << 32 | hi)
                }
            }
        }
        all.sort()
        var keys = [UInt64](), counts = [Int32]()
        keys.reserveCapacity(all.count / 2 + 1); counts.reserveCapacity(all.count / 2 + 1)
        var i = 0
        while i < all.count {
            var j = i + 1
            while j < all.count && all[j] == all[i] { j += 1 }
            keys.append(all[i]); counts.append(Int32(j - i))
            i = j
        }
        return (keys, counts)
    }

    /// Unique undirected edges as vertex pairs [a0, b0, a1, b1, ...] with a < b, sorted by (a, b); `boundary[i]` true when
    /// edge i has exactly one face; `nonManifold[i]` true when it has 3 or more.
    public static func edges(_ m: PolyMesh) -> (pairs: [Int32], boundary: [Bool], nonManifold: [Bool]) {
        let (keys, counts) = edgeKeys(m)
        var pairs = [Int32](repeating: 0, count: keys.count * 2)
        var boundary = [Bool](repeating: false, count: keys.count)
        var nonManifold = [Bool](repeating: false, count: keys.count)
        for e in 0..<keys.count {
            pairs[2 * e] = Int32(truncatingIfNeeded: keys[e] >> 32)
            pairs[2 * e + 1] = Int32(truncatingIfNeeded: keys[e] & 0xFFFF_FFFF)
            boundary[e] = counts[e] == 1
            nonManifold[e] = counts[e] >= 3
        }
        return (pairs, boundary, nonManifold)
    }

    /// Valence (number of distinct neighbour vertices) per vertex, and whether it lies on a boundary edge.
    public static func valence(_ m: PolyMesh) -> (valence: [Int32], boundary: [Bool]) {
        let (keys, counts) = edgeKeys(m)
        return valence(m.vertexCount, keys, counts)
    }

    private static func valence(_ n: Int, _ keys: [UInt64], _ counts: [Int32]) -> (valence: [Int32], boundary: [Bool]) {
        var val = [Int32](repeating: 0, count: n)
        var bv = [Bool](repeating: false, count: n)
        for e in 0..<keys.count {
            let a = Int(keys[e] >> 32), b = Int(keys[e] & 0xFFFF_FFFF)
            val[a] += 1; val[b] += 1
            if counts[e] == 1 { bv[a] = true; bv[b] = true }
        }
        return (val, bv)
    }

    public static func stats(_ m: PolyMesh) -> CageStats {
        var s = CageStats()
        s.vertices = m.vertexCount
        s.faces = m.faceCount
        for f in 0..<m.faceCount {
            switch m.faceSize(f) {
            case 4: s.quads += 1
            case 3: s.triangles += 1
            default: s.ngons += 1
            }
        }
        let (keys, counts) = edgeKeys(m)
        for c in counts {
            if c == 1 { s.boundaryEdges += 1 } else if c >= 3 { s.nonManifoldEdges += 1 }
        }
        let (val, bv) = valence(m.vertexCount, keys, counts)
        for v in 0..<val.count where val[v] > 0 && !bv[v] && val[v] != 4 { s.poles += 1 }
        return s
    }

    // MARK: moving

    /// Sets the given vertices' positions (xyz flat, 3 per id, same order as ids).
    public static func move(_ m: inout PolyMesh, _ ids: [Int32], to positions: [Float]) {
        let n = m.vertexCount
        let count = min(ids.count, positions.count / 3)
        for i in 0..<count {
            let v = Int(ids[i])
            if v < 0 || v >= n { continue }
            m.positions[v * 3] = positions[i * 3]
            m.positions[v * 3 + 1] = positions[i * 3 + 1]
            m.positions[v * 3 + 2] = positions[i * 3 + 2]
        }
    }

    /// Puts the given vertices (all when ids is nil) on the surface: SurfaceIndex.closestPoints.
    public static func snap(_ m: inout PolyMesh, _ ids: [Int32]?, to surface: SurfaceIndex) {
        let n = m.vertexCount
        guard let ids else {
            if n == 0 { return }
            m.positions = surface.closestPoints(m.positions).points
            return
        }
        var valid = [Int32]()
        valid.reserveCapacity(ids.count)
        var pts = [Float]()
        pts.reserveCapacity(ids.count * 3)
        for id in ids where id >= 0 && Int(id) < n {
            valid.append(id)
            let o = Int(id) * 3
            pts.append(m.positions[o]); pts.append(m.positions[o + 1]); pts.append(m.positions[o + 2])
        }
        if valid.isEmpty { return }
        let out = surface.closestPoints(pts).points
        move(&m, valid, to: out)
    }

    // MARK: deleting and merging

    /// Keeps the faces whose `keep[f]` is true (keep.count == faceCount), in order.
    private static func filterFaces(_ m: inout PolyMesh, keep: [Bool]) {
        var outStart = [Int32](); outStart.reserveCapacity(m.faceCount + 1); outStart.append(0)
        var outVerts = [Int32](); outVerts.reserveCapacity(m.faceVerts.count)
        for f in 0..<m.faceCount where keep[f] {
            let s = Int(m.faceStart[f]), e = Int(m.faceStart[f + 1])
            outVerts.append(contentsOf: m.faceVerts[s..<e])
            outStart.append(Int32(outVerts.count))
        }
        m.faceStart = outStart
        m.faceVerts = outVerts
    }

    /// Removes the faces, then every vertex no face uses any more. Returns the old-to-new vertex map (-1 = removed).
    @discardableResult public static func deleteFaces(_ m: inout PolyMesh, _ faces: [Int32]) -> [Int32] {
        var keep = [Bool](repeating: true, count: m.faceCount)
        for f in faces where f >= 0 && Int(f) < keep.count { keep[Int(f)] = false }
        filterFaces(&m, keep: keep)
        return compact(&m)
    }

    /// Removes the vertices and every face that uses one of them, then vertices left unused. Returns the vertex map.
    @discardableResult public static func deleteVertices(_ m: inout PolyMesh, _ ids: [Int32]) -> [Int32] {
        let n = m.vertexCount
        var gone = [Bool](repeating: false, count: n)
        for v in ids where v >= 0 && Int(v) < n { gone[Int(v)] = true }
        var keep = [Bool](repeating: true, count: m.faceCount)
        for f in 0..<m.faceCount {
            let s = Int(m.faceStart[f]), e = Int(m.faceStart[f + 1])
            for i in s..<e {
                let v = Int(m.faceVerts[i])
                if v >= 0 && v < n && gone[v] { keep[f] = false; break }
            }
        }
        filterFaces(&m, keep: keep)
        // A removed vertex that no face used stays out too: mark it as used by nothing by compacting with the mask.
        return compact(&m, alsoRemove: gone)
    }

    /// Collapses the vertices into one at `at` (default: their average). In every face, consecutive repeats of a vertex
    /// (cyclically) become one; faces left with fewer than 3 distinct vertices are removed; then unused vertices are
    /// removed. Returns (the merged vertex's new id, or -1 if it ended up unused, and the vertex map). Fewer than 2 ids:
    /// no change, returns (map of the single id or -1, identity map).
    @discardableResult public static func merge(_ m: inout PolyMesh, _ ids: [Int32], at: SIMD3<Float>? = nil) -> (merged: Int32, map: [Int32]) {
        let n = m.vertexCount
        var inSet = [Bool](repeating: false, count: n)
        var rep = -1, count = 0
        var sum = SIMD3<Float>.zero
        for v in ids where v >= 0 && Int(v) < n && !inSet[Int(v)] {
            inSet[Int(v)] = true
            count += 1
            sum += m.position(Int(v))
            if rep < 0 || Int(v) < rep { rep = Int(v) }
        }
        let identity = (0..<n).map { Int32($0) }
        if count < 2 { return (rep >= 0 ? Int32(rep) : -1, identity) }

        let target = at ?? sum / Float(count)
        m.positions[rep * 3] = target.x; m.positions[rep * 3 + 1] = target.y; m.positions[rep * 3 + 2] = target.z

        var outStart = [Int32](); outStart.reserveCapacity(m.faceCount + 1); outStart.append(0)
        var outVerts = [Int32](); outVerts.reserveCapacity(m.faceVerts.count)
        let r = Int32(rep)
        for f in 0..<m.faceCount {
            let s = Int(m.faceStart[f]), e = Int(m.faceStart[f + 1])
            let base = outVerts.count
            for i in s..<e {
                var v = m.faceVerts[i]
                if v >= 0 && Int(v) < n && inSet[Int(v)] { v = r }
                if outVerts.count > base && outVerts[outVerts.count - 1] == v { continue }
                outVerts.append(v)
            }
            if outVerts.count - base > 1 && outVerts[outVerts.count - 1] == outVerts[base] { outVerts.removeLast() }
            if outVerts.count - base < 3 { outVerts.removeLast(outVerts.count - base); continue }
            outStart.append(Int32(outVerts.count))
        }
        m.faceStart = outStart
        m.faceVerts = outVerts
        let map = compact(&m)
        return (map[rep], map)
    }

    /// Removes vertices no face uses; returns the vertex map. Order of the kept vertices is preserved.
    @discardableResult public static func compact(_ m: inout PolyMesh) -> [Int32] {
        compact(&m, alsoRemove: nil)
    }

    private static func compact(_ m: inout PolyMesh, alsoRemove: [Bool]?) -> [Int32] {
        let n = m.vertexCount
        var map = [Int32](repeating: -1, count: n)
        for v in m.faceVerts where v >= 0 && Int(v) < n { map[Int(v)] = 0 }   // mark used
        if let alsoRemove { for v in 0..<n where alsoRemove[v] { map[v] = -1 } }
        var next: Int32 = 0
        for v in 0..<n where map[v] == 0 { map[v] = next; next += 1 }
        if Int(next) == n { return map }
        var pos = [Float](); pos.reserveCapacity(Int(next) * 3)
        for v in 0..<n where map[v] >= 0 {
            pos.append(m.positions[v * 3]); pos.append(m.positions[v * 3 + 1]); pos.append(m.positions[v * 3 + 2])
        }
        for i in 0..<m.faceVerts.count { m.faceVerts[i] = map[Int(m.faceVerts[i])] }
        m.positions = pos
        return map
    }
}
