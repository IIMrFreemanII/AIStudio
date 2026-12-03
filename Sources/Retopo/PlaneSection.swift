import Foundation
import simd

/// Plane sections of triangle meshes: the loops where a plane cuts the surface, picking among them, and the weld that
/// makes them chain across seams. Flat arrays and batch loops; nothing here allocates per triangle.
public enum PlaneSection {

    /// Every closed loop where the plane through `point` with `normal` cuts the mesh. Triangles are cut along their
    /// two crossing edges; segments chain through shared mesh edges (key = sorted vertex pair), so vertices that are
    /// split in the index buffer (seams) must be welded first (see `weld`). Open chains are dropped. The plane is
    /// nudged by 1e-6 × the diagonal so no vertex lies exactly on it.
    public static func section(positions: [Float], triangles: [Int32], point: SIMD3<Float>, normal: SIMD3<Float>)
        -> [[SIMD3<Float>]] {
        let nv = positions.count / 3, nt = triangles.count / 3
        guard nv > 0, nt > 0 else { return [] }
        let n = simd_normalize(normal)
        var lo = SIMD3<Float>(repeating: .infinity), hi = SIMD3<Float>(repeating: -.infinity)
        for i in 0..<nv {
            let p = SIMD3<Float>(positions[i * 3], positions[i * 3 + 1], positions[i * 3 + 2])
            lo = pointwiseMin(lo, p); hi = pointwiseMax(hi, p)
        }
        let offset = simd_dot(point, n) + 1e-6 * simd_length(hi - lo)

        var dist = [Float](repeating: 0, count: nv)
        for i in 0..<nv { dist[i] = n.x * positions[i * 3] + n.y * positions[i * 3 + 1] + n.z * positions[i * 3 + 2] - offset }

        // Segments: two edge keys and two points each.
        var keys = [UInt64](); var pts = [Float]()
        keys.reserveCapacity(1024); pts.reserveCapacity(3072)
        positions.withUnsafeBufferPointer { pos in
        triangles.withUnsafeBufferPointer { tri in
        dist.withUnsafeBufferPointer { dd in
            for t in 0..<nt {
                let v0 = Int(tri[t * 3]), v1 = Int(tri[t * 3 + 1]), v2 = Int(tri[t * 3 + 2])
                let s0 = dd[v0] > 0, s1 = dd[v1] > 0, s2 = dd[v2] > 0
                if s0 == s1 && s1 == s2 { continue }
                var found = 0
                for e in 0..<3 {
                    let a = e == 0 ? v0 : (e == 1 ? v1 : v2)
                    let b = e == 0 ? v1 : (e == 1 ? v2 : v0)
                    if (dd[a] > 0) == (dd[b] > 0) { continue }
                    let l = min(a, b), h = max(a, b)    // same interpolation from both triangles of the edge
                    let dl = dd[l], dh = dd[h]
                    let f = dl / (dl - dh)
                    keys.append(UInt64(l) << 32 | UInt64(h))
                    for k in 0..<3 {
                        let pl = pos[l * 3 + k], ph = pos[h * 3 + k]
                        pts.append(pl + (ph - pl) * f)
                    }
                    found += 1
                }
                if found != 2 { keys.removeLast(found); pts.removeLast(found * 3) }
            }
        }}}

        // Chain: nodes are the distinct crossed edges, links the segments.
        let segCount = keys.count / 2
        if segCount == 0 { return [] }
        var nodeOf = [UInt64: Int32](minimumCapacity: segCount)
        var nodePos = [SIMD3<Float>](); nodePos.reserveCapacity(segCount)
        var adj = [Int32](); adj.reserveCapacity(segCount * 2)
        func node(_ endpoint: Int) -> Int {
            if let id = nodeOf[keys[endpoint]] { return Int(id) }
            let id = nodePos.count
            nodeOf[keys[endpoint]] = Int32(id)
            nodePos.append(SIMD3(pts[endpoint * 3], pts[endpoint * 3 + 1], pts[endpoint * 3 + 2]))
            adj.append(-1); adj.append(-1)
            return id
        }
        func link(_ a: Int, _ b: Int) {
            if adj[a * 2] < 0 { adj[a * 2] = Int32(b) } else if adj[a * 2 + 1] < 0 { adj[a * 2 + 1] = Int32(b) }
        }
        for s in 0..<segCount {
            let a = node(s * 2), b = node(s * 2 + 1)
            if a == b { continue }
            link(a, b); link(b, a)
        }
        var visited = [Bool](repeating: false, count: nodePos.count)
        var loops = [[SIMD3<Float>]]()
        var chain = [Int32]()
        for start in 0..<nodePos.count where !visited[start] && adj[start * 2 + 1] >= 0 {
            chain.removeAll(keepingCapacity: true)
            var prev = -1, cur = start, closedLoop = false
            while true {
                visited[cur] = true
                chain.append(Int32(cur))
                let a0 = Int(adj[cur * 2]), a1 = Int(adj[cur * 2 + 1])
                let next = a0 == prev ? a1 : a0
                if next < 0 { break }
                if next == start { closedLoop = chain.count >= 3; break }
                if visited[next] { break }
                prev = cur; cur = next
            }
            if closedLoop { loops.append(chain.map { nodePos[Int($0)] }) }
        }
        return loops
    }

    /// The loop around `centre` among `loops` of the plane (`normal`): the smallest-area one whose outline, projected
    /// into the plane, contains the centre's projection. nil when none does.
    public static func ringAround(_ loops: [[SIMD3<Float>]], centre: SIMD3<Float>, normal: SIMD3<Float>) -> [SIMD3<Float>]? {
        let n = simd_normalize(normal)
        let helper: SIMD3<Float> = abs(n.y) < 0.9 ? SIMD3(0, 1, 0) : SIMD3(1, 0, 0)
        let u = simd_normalize(simd_cross(n, helper)), v = simd_cross(n, u)
        var best: [SIMD3<Float>]?
        var bestArea = Float.infinity
        for loop in loops where loop.count >= 3 {
            var inside = false
            var area: Float = 0
            let last = loop[loop.count - 1] - centre
            var pu = simd_dot(last, u), pv = simd_dot(last, v)
            for p in loop {
                let q = p - centre
                let qu = simd_dot(q, u), qv = simd_dot(q, v)
                // ray cast from the origin along +u
                if (qv > 0) != (pv > 0) {
                    let x = pu + (0 - pv) / (qv - pv) * (qu - pu)
                    if x > 0 { inside.toggle() }
                }
                area += pu * qv - qu * pv
                pu = qu; pv = qv
            }
            if inside && abs(area) < bestArea { bestArea = abs(area); best = loop }
        }
        return best
    }

    /// Triangle indices with vertices at identical positions merged, so sections chain across UV and normal seams.
    public static func weld(positions: [Float], triangles: [Int32]) -> [Int32] {
        let nv = positions.count / 3
        var canon = [Int32](repeating: 0, count: nv)
        var seen = [SIMD3<UInt32>: Int32](minimumCapacity: nv)
        for i in 0..<nv {
            let key = SIMD3<UInt32>((positions[i * 3] + 0).bitPattern, (positions[i * 3 + 1] + 0).bitPattern,
                                    (positions[i * 3 + 2] + 0).bitPattern)
            if let c = seen[key] { canon[i] = c } else { seen[key] = Int32(i); canon[i] = Int32(i) }
        }
        return triangles.map { canon[Int($0)] }
    }

    /// Index of the loop with the smallest distance from `point` to any of its points (loops with fewer than 3 points
    /// are skipped); nil when there is none. Ties go to the first loop.
    public static func nearestLoop(_ loops: [[SIMD3<Float>]], to point: SIMD3<Float>) -> Int? {
        var best: Int?
        var bestD = Float.infinity
        for (i, loop) in loops.enumerated() where loop.count >= 3 {
            var d = Float.infinity
            for p in loop {
                let q = p - point
                d = min(d, (q * q).sum())
            }
            if d < bestD { bestD = d; best = i }
        }
        return best
    }
}
