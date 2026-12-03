import Foundation

/// Laplacian relax brush for the cage.
public enum CageRelax {
    /// One Laplacian smoothing step of the given vertices, each moved toward the average of its neighbours by
    /// strength × weight (weights 0...1, same order as ids). Boundary vertices are fixed unless `boundary` is true (then
    /// they move toward the average of their boundary neighbours only). Returns new positions for ids (flat xyz). The
    /// caller snaps them to the surface.
    public static func relax(_ m: PolyMesh, ids: [Int32], weights: [Float], strength: Float, boundary: Bool = false) -> [Float] {
        let n = m.vertexCount
        var out = [Float](); out.reserveCapacity(ids.count * 3)
        // CSR neighbour lists from the unique edges, built once
        let (pairs, isBoundary, _) = CageEdit.edges(m)
        let ne = pairs.count / 2
        var bv = [Bool](repeating: false, count: n)
        for e in 0..<ne where isBoundary[e] { bv[Int(pairs[2 * e])] = true; bv[Int(pairs[2 * e + 1])] = true }
        var start = [Int32](repeating: 0, count: n + 1)
        @inline(__always) func uses(_ v: Int, _ e: Int) -> Bool { !bv[v] || (boundary && isBoundary[e]) }
        for e in 0..<ne {
            let a = Int(pairs[2 * e]), b = Int(pairs[2 * e + 1])
            if uses(a, e) { start[a + 1] += 1 }
            if uses(b, e) { start[b + 1] += 1 }
        }
        for v in 0..<n { start[v + 1] += start[v] }
        var fill = Array(start[0..<n])
        var nb = [Int32](repeating: 0, count: Int(start[n]))
        for e in 0..<ne {
            let a = Int(pairs[2 * e]), b = Int(pairs[2 * e + 1])
            if uses(a, e) { nb[Int(fill[a])] = Int32(b); fill[a] += 1 }
            if uses(b, e) { nb[Int(fill[b])] = Int32(a); fill[b] += 1 }
        }
        for (i, id) in ids.enumerated() {
            guard id >= 0, Int(id) < n else { out.append(contentsOf: [0, 0, 0]); continue }
            let v = Int(id)
            let p = m.position(v)
            let s = Int(start[v]), e = Int(start[v + 1])
            if e == s { out.append(p.x); out.append(p.y); out.append(p.z); continue }
            var sum = SIMD3<Float>.zero
            for k in s..<e { sum += m.position(Int(nb[k])) }
            let avg = sum / Float(e - s)
            let w = i < weights.count ? weights[i] : 1
            let k = min(1, max(0, strength * w))
            let q = p + (avg - p) * k
            out.append(q.x); out.append(q.y); out.append(q.z)
        }
        return out
    }
}
