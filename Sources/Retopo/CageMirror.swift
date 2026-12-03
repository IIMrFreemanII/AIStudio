import Foundation
import simd

/// Mirror symmetry helpers for the cage: partner vertices across a plane and mirrored moves.
public enum CageMirror {
    /// Reflects a point across the plane.
    public static func reflect(_ p: SIMD3<Float>, _ plane: Symmetry.Plane) -> SIMD3<Float> {
        var q = p
        let a = plane.axis.index
        q[a] = 2 * plane.offset - p[a]
        return q
    }

    @inline(__always) private static func cell(_ x: Float, _ inv: Float) -> Int {
        let c = Int((x * inv).rounded(.down))
        return min(max(c, -(1 << 20) + 2), (1 << 20) - 3) + (1 << 20)
    }

    @inline(__always) private static func cellKey(_ x: Int, _ y: Int, _ z: Int) -> UInt64 {
        UInt64(x) << 42 | UInt64(y) << 21 | UInt64(z)
    }

    /// The mirror partner of every vertex across `plane` (-1 none; a vertex within `tolerance` of the plane is its own
    /// partner). Each position is reflected and the nearest vertex within `tolerance` is looked up in a uniform grid of
    /// sorted cell keys (cell = tolerance × 2) with binary search.
    public static func partners(_ positions: [Float], plane: Symmetry.Plane, tolerance: Float) -> [Int32] {
        let n = positions.count / 3
        var out = [Int32](repeating: -1, count: n)
        if n == 0 { return out }
        let tol = max(tolerance, 1e-12)
        let inv = 1 / (tol * 2)
        let a = plane.axis.index
        // sorted (cell key, vertex) stream
        var keys = [UInt64](repeating: 0, count: n)
        var ids = [Int32](repeating: 0, count: n)
        var order = [Int32](repeating: 0, count: n)
        for v in 0..<n {
            keys[v] = cellKey(cell(positions[v * 3], inv), cell(positions[v * 3 + 1], inv), cell(positions[v * 3 + 2], inv))
            order[v] = Int32(v)
        }
        order.sort { keys[Int($0)] != keys[Int($1)] ? keys[Int($0)] < keys[Int($1)] : $0 < $1 }
        var sk = [UInt64](); sk.reserveCapacity(n)
        for i in 0..<n { sk.append(keys[Int(order[i])]); ids[i] = order[i] }
        let t2 = tol * tol
        for v in 0..<n {
            var p = SIMD3<Float>(positions[v * 3], positions[v * 3 + 1], positions[v * 3 + 2])
            if abs(p[a] - plane.offset) <= tol { out[v] = Int32(v); continue }
            p[a] = 2 * plane.offset - p[a]
            let cx = cell(p.x, inv), cy = cell(p.y, inv), cz = cell(p.z, inv)
            var best: Int32 = -1
            var bestD = t2
            for dx in -1...1 {
                for dy in -1...1 {
                    for dz in -1...1 {
                        let k = cellKey(cx + dx, cy + dy, cz + dz)
                        var lo = 0, hi = n
                        while lo < hi { let mid = (lo + hi) >> 1; if sk[mid] < k { lo = mid + 1 } else { hi = mid } }
                        while lo < n && sk[lo] == k {
                            let u = Int(ids[lo])
                            let d = SIMD3<Float>(positions[u * 3], positions[u * 3 + 1], positions[u * 3 + 2]) - p
                            let d2 = (d * d).sum()
                            if d2 <= bestD { bestD = d2; best = ids[lo] }
                            lo += 1
                        }
                    }
                }
            }
            out[v] = best
        }
        // Keep only mutual pairs (a's nearest mirror is b and b's is a), so mirrored edits never disagree.
        for v in 0..<n {
            let u = Int(out[v])
            if u >= 0 && u != v && Int(out[u]) != v { out[v] = -1 }
        }
        for v in 0..<n where out[v] >= 0 && Int(out[v]) != v && Int(out[Int(out[v])]) != v { out[v] = -1 }
        return out
    }

    /// Expands moves to the mirror side: for every (id, position) whose partner exists and isn't in ids, adds (partner,
    /// reflected position). Self-partnered ids get their plane coordinate set to the plane (they stay on it).
    public static func mirrored(ids: [Int32], positions: [Float], partners: [Int32], plane: Symmetry.Plane) -> (ids: [Int32], positions: [Float]) {
        let count = min(ids.count, positions.count / 3)
        var outIds = [Int32](), outPos = [Float]()
        outIds.reserveCapacity(count * 2); outPos.reserveCapacity(count * 6)
        var sorted = Array(ids[0..<count])
        sorted.sort()
        let a = plane.axis.index
        var extraIds = [Int32](), extraPos = [Float]()
        for i in 0..<count {
            let id = ids[i]
            var p = SIMD3<Float>(positions[i * 3], positions[i * 3 + 1], positions[i * 3 + 2])
            let partner: Int32 = id >= 0 && Int(id) < partners.count ? partners[Int(id)] : -1
            if partner == id { p[a] = plane.offset }
            outIds.append(id); outPos.append(p.x); outPos.append(p.y); outPos.append(p.z)
            if partner >= 0 && partner != id {
                var lo = 0, hi = sorted.count
                while lo < hi { let mid = (lo + hi) >> 1; if sorted[mid] < partner { lo = mid + 1 } else { hi = mid } }
                if lo < sorted.count && sorted[lo] == partner { continue }
                let r = reflect(p, plane)
                extraIds.append(partner); extraPos.append(r.x); extraPos.append(r.y); extraPos.append(r.z)
            }
        }
        outIds.append(contentsOf: extraIds); outPos.append(contentsOf: extraPos)
        return (outIds, outPos)
    }
}
