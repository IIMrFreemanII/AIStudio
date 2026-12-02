import Foundation
import Render3D
import Retopo
import simd

/// The geometry under CharacterLoops: pixel rays, plane sections and polyline resampling. Flat arrays and batch
/// loops; nothing here allocates per triangle.
extension CharacterLoops {
    // MARK: rays

    /// The world ray through `pixel` of a `width` × `height` image drawn by `camera`: continuous pixel coordinates from
    /// the top-left, y down (so the centre of pixel (i, j) is (i + 0.5, j + 0.5), and a Vision point with normalised
    /// (nx, ny) from the bottom-left is (nx × width, (1 − ny) × height)). Exactly inverts `Camera3D.project`.
    /// The direction is a unit vector.
    static func ray(camera: Camera3D, pixel: SIMD2<Float>, width: Int, height: Int)
        -> (origin: SIMD3<Float>, direction: SIMD3<Float>) {
        let aspect = Float(width) / Float(height)
        let proj = camera.projectionMatrix(aspect: aspect)
        let ndcX = pixel.x / Float(width) * 2 - 1
        let ndcY = 1 - pixel.y / Float(height) * 2
        // view space: x = ndcX / xs, y = ndcY / ys at depth 1 along −Z
        let dView = SIMD4<Float>(ndcX / proj[0][0], ndcY / proj[1][1], -1, 0)
        let inv = camera.viewMatrix.inverse
        let d = inv * dView
        return (camera.position, simd_normalize(SIMD3(d.x, d.y, d.z)))
    }

    // MARK: resampling

    /// `count` points evenly by arc length along the closed polygon `pts`, starting at its first point.
    static func resampleClosed<V: SIMD>(_ pts: [V], count: Int) -> [V] where V.Scalar == Float {
        guard pts.count >= 2, count > 0 else { return pts }
        return resample(pts, count: count, closed: true)
    }

    /// `count` points evenly by arc length along the open polyline `pts`, first and last point included.
    static func resampleOpen<V: SIMD>(_ pts: [V], count: Int) -> [V] where V.Scalar == Float {
        guard pts.count >= 2, count >= 2 else { return pts }
        return resample(pts, count: count, closed: false)
    }

    private static func resample<V: SIMD>(_ pts: [V], count: Int, closed: Bool) -> [V] where V.Scalar == Float {
        let n = pts.count
        let segs = closed ? n : n - 1
        var cum = [Float](repeating: 0, count: segs + 1)
        for i in 0..<segs {
            let d = pts[(i + 1) % n] - pts[i]
            cum[i + 1] = cum[i] + (d * d).sum().squareRoot()
        }
        let total = cum[segs]
        guard total > 0 else { return Array(repeating: pts[0], count: count) }
        var out = [V](); out.reserveCapacity(count)
        var s = 0
        let step = closed ? total / Float(count) : total / Float(count - 1)
        for k in 0..<count {
            let target = min(step * Float(k), total)
            while s < segs - 1 && cum[s + 1] < target { s += 1 }
            let len = cum[s + 1] - cum[s]
            let t = len > 0 ? (target - cum[s]) / len : 0
            let a = pts[s], b = pts[(s + 1) % n]
            out.append(a + (b - a) * min(max(t, 0), 1))
        }
        return out
    }

    /// Perimeter of a closed 3D polygon.
    static func perimeter(_ pts: [SIMD3<Float>]) -> Float {
        var sum: Float = 0
        for i in 0..<pts.count { sum += simd_length(pts[(i + 1) % pts.count] - pts[i]) }
        return sum
    }

    // MARK: pixels to the surface

    /// Casts each pixel onto the surface (nearest hit). Points whose ray misses are left out; `missed` counts them.
    static func castPixels(_ pixels: [SIMD2<Float>], camera: Camera3D, width: Int, height: Int,
                           index: SurfaceIndex) -> (points: [SIMD3<Float>], missed: Int) {
        var out = [SIMD3<Float>](); out.reserveCapacity(pixels.count)
        var missed = 0
        for px in pixels {
            let r = ray(camera: camera, pixel: px, width: width, height: height)
            if let t = index.allHits(origin: r.origin, direction: r.direction, maxHits: 1).first {
                out.append(r.origin + r.direction * t)
            } else {
                missed += 1
            }
        }
        return (out, missed)
    }

    /// A ring around a 2D contour: the contour scaled by `scale` about its centroid, resampled to `count` points
    /// (closed) and cast onto the surface. nil when more than 25 % of the rays miss or the result is degenerate.
    static func scaledLoop(contour: [SIMD2<Float>], scale: Float, count: Int, camera: Camera3D, width: Int, height: Int,
                           index: SurfaceIndex) -> [SIMD3<Float>]? {
        guard contour.count >= 3 else { return nil }
        let c = centroid(contour)
        let scaled = contour.map { c + ($0 - c) * scale }
        return castClosed(resampleClosed(scaled, count: count), camera: camera, width: width, height: height, index: index)
    }

    /// An ellipse of `count` points around `centre` (pixels), cast onto the surface like `scaledLoop`.
    static func ellipseLoop(centre: SIMD2<Float>, halfWidth: Float, halfHeight: Float, count: Int, camera: Camera3D,
                            width: Int, height: Int, index: SurfaceIndex) -> [SIMD3<Float>]? {
        guard halfWidth > 0, halfHeight > 0 else { return nil }
        let px = (0..<count).map { i -> SIMD2<Float> in
            let a = 2 * Float.pi * Float(i) / Float(count)
            return centre + SIMD2(halfWidth * cos(a), halfHeight * sin(a))
        }
        return castClosed(px, camera: camera, width: width, height: height, index: index)
    }

    /// Casts a closed pixel loop; nil when more than 25 % of the rays miss.
    static func castClosed(_ px: [SIMD2<Float>], camera: Camera3D, width: Int, height: Int,
                           index: SurfaceIndex) -> [SIMD3<Float>]? {
        let cast = castPixels(px, camera: camera, width: width, height: height, index: index)
        guard Float(cast.missed) <= 0.25 * Float(px.count), cast.points.count >= 3 else { return nil }
        return cast.points
    }

    static func centroid(_ pts: [SIMD2<Float>]) -> SIMD2<Float> {
        var s = SIMD2<Float>.zero
        for p in pts { s += p }
        return s / Float(max(pts.count, 1))
    }

    // MARK: plane sections

    /// Every closed loop where the plane through `point` with `normal` cuts the mesh. Triangles are cut along their
    /// two crossing edges; segments chain through shared mesh edges (key = sorted vertex pair), so vertices that are
    /// split in the index buffer (seams) must be welded first (see `weld`). Open chains are dropped. The plane is
    /// nudged by 1e-6 × the diagonal so no vertex lies exactly on it.
    static func section(positions: [Float], triangles: [Int32], point: SIMD3<Float>, normal: SIMD3<Float>)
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
    static func ringAround(_ loops: [[SIMD3<Float>]], centre: SIMD3<Float>, normal: SIMD3<Float>) -> [SIMD3<Float>]? {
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
    static func weld(positions: [Float], triangles: [Int32]) -> [Int32] {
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
}
