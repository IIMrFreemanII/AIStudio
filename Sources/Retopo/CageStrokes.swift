import Foundation
import simd

/// What `CageStrokes.strip` made. `left` / `right` hold each row's two vertices (row 0 may be the start edge).
public struct StripResult: Sendable, Equatable {
    public var faces = 0
    public var left: [Int32] = []    // row i's left vertex (row 0 may be an existing vertex: the start edge)
    public var right: [Int32] = []
    public init() {}
}

/// What `CageStrokes.bridge` made.
public struct BridgeResult: Sendable, Equatable {
    public var quads = 0, triangles = 0, rejected = 0
    public init() {}
}

/// Pure geometry of the manual retopo stroke tools on a quad cage: strips along a stroke, contour rings, bridges between
/// two border chains, and the boundary walks that find those chains. Flat arrays and Int32 handles; edge lookups are
/// sorted keys with binary search.
public enum CageStrokes {
    // MARK: resampling

    /// Segment index and fraction of `count` points evenly by arc length along the polyline (closed: along the loop
    /// including its closing edge, starting at the first point). Needs at least 2 points and a non-zero length.
    static func samples(_ points: [Float], count: Int, closed: Bool) -> (seg: [Int32], t: [Float])? {
        let n = points.count / 3
        guard n >= 2, count >= 1 else { return nil }
        let segs = closed ? n : n - 1
        var cum = [Float](repeating: 0, count: segs + 1)
        for i in 0..<segs {
            let a = i * 3, b = ((i + 1) % n) * 3
            let dx = points[b] - points[a], dy = points[b + 1] - points[a + 1], dz = points[b + 2] - points[a + 2]
            cum[i + 1] = cum[i] + (dx * dx + dy * dy + dz * dz).squareRoot()
        }
        let total = cum[segs]
        guard total > 0 else { return nil }
        var seg = [Int32](repeating: 0, count: count), tt = [Float](repeating: 0, count: count)
        let step = closed ? total / Float(count) : total / Float(max(count - 1, 1))
        var s = 0
        for k in 0..<count {
            if !closed && k == count - 1 { seg[k] = Int32(segs - 1); tt[k] = 1; continue }
            let target = min(step * Float(k), total)
            while s < segs - 1 && cum[s + 1] < target { s += 1 }
            let len = cum[s + 1] - cum[s]
            seg[k] = Int32(s)
            tt[k] = len > 0 ? min(max((target - cum[s]) / len, 0), 1) : 0
        }
        return (seg, tt)
    }

    static func polylineLength(_ points: [Float]) -> Float {
        var total: Float = 0
        let n = points.count / 3
        if n < 2 { return 0 }
        for i in 0..<(n - 1) {
            let a = i * 3, b = a + 3
            let dx = points[b] - points[a], dy = points[b + 1] - points[a + 1], dz = points[b + 2] - points[a + 2]
            total += (dx * dx + dy * dy + dz * dz).squareRoot()
        }
        return total
    }

    private static func lerpPoints(_ points: [Float], _ s: (seg: [Int32], t: [Float]), closed: Bool) -> [Float] {
        let n = points.count / 3
        var out = [Float](); out.reserveCapacity(s.seg.count * 3)
        for k in 0..<s.seg.count {
            let a = Int(s.seg[k]) * 3, b = ((Int(s.seg[k]) + 1) % n) * 3
            let t = s.t[k]
            for c in 0..<3 { out.append(points[a + c] * (1 - t) + points[b + c] * t) }
        }
        return out
    }

    /// Open polyline (xyz flat) to points evenly spaced by arc length; the first and last points are kept exactly. The
    /// count is `max(2, Int((length / spacing).rounded()) + 1)`. Empty in, empty out; one point stays; zero length gives
    /// the first point once.
    public static func resample(_ points: [Float], spacing: Float) -> [Float] {
        let n = points.count / 3
        if n == 0 { return [] }
        if n == 1 { return Array(points[0..<3]) }
        let len = polylineLength(points)
        if len <= 0 { return Array(points[0..<3]) }
        let count = spacing > 0 ? max(2, Int((len / spacing).rounded()) + 1) : 2
        guard let s = samples(points, count: count, closed: false) else { return Array(points[0..<3]) }
        return lerpPoints(points, s, closed: false)
    }

    /// Closed loop to exactly `count` (at least 3) points evenly spaced by arc length, starting at `points[0]`.
    public static func resampleClosed(_ points: [Float], count: Int) -> [Float] {
        let c = max(3, count)
        let n = points.count / 3
        if n == 0 { return [] }
        guard n >= 2, let s = samples(points, count: c, closed: true) else {
            var out = [Float](); out.reserveCapacity(c * 3)
            for _ in 0..<c { out.append(points[0]); out.append(points[1]); out.append(points[2]) }
            return out
        }
        return lerpPoints(points, s, closed: true)
    }

    // MARK: boundary walks

    /// The boundary directed edges (used by a face whose reverse no face uses), as vertex pairs in key order, with the
    /// lookups to walk them: `outKeys` = from << 32 | edge, `inKeys` = to << 32 | edge, both sorted.
    private struct BorderGraph {
        var from: [Int32] = [], to: [Int32] = []
        var used: [Bool] = []
        var outKeys: [UInt64] = [], inKeys: [UInt64] = []

        /// `keep` (optional, per vertex) restricts the edges to those with both ends flagged.
        init(_ m: PolyMesh, keep: [Bool]?) {
            let dkeys = QuadExtract.directedKeys(m)
            @inline(__always) func has(_ key: UInt64) -> Bool {
                var lo = 0, hi = dkeys.count
                while lo < hi {
                    let mid = (lo + hi) >> 1
                    if dkeys[mid] < key { lo = mid + 1 } else { hi = mid }
                }
                return lo < dkeys.count && dkeys[lo] == key
            }
            for k in dkeys {
                let a = k >> 32, b = k & 0xFFFF_FFFF
                if has(b << 32 | a) { continue }
                if let keep, !(Int(a) < keep.count && keep[Int(a)] && Int(b) < keep.count && keep[Int(b)]) { continue }
                from.append(Int32(truncatingIfNeeded: a)); to.append(Int32(truncatingIfNeeded: b))
            }
            used = [Bool](repeating: false, count: from.count)
            outKeys.reserveCapacity(from.count); inKeys.reserveCapacity(from.count)
            for e in 0..<from.count {
                outKeys.append(UInt64(UInt32(bitPattern: from[e])) << 32 | UInt64(e))
                inKeys.append(UInt64(UInt32(bitPattern: to[e])) << 32 | UInt64(e))
            }
            inKeys.sort()   // outKeys is sorted already: edges come in (from, to) order
        }

        /// First unused edge of the sorted `keys` at vertex v (edge index), or -1.
        func firstUnused(_ keys: [UInt64], _ v: Int32) -> Int {
            var lo = 0, hi = keys.count
            let base = UInt64(UInt32(bitPattern: v)) << 32
            while lo < hi {
                let mid = (lo + hi) >> 1
                if keys[mid] < base { lo = mid + 1 } else { hi = mid }
            }
            while lo < keys.count && keys[lo] & ~0xFFFF_FFFF == base {
                let e = Int(keys[lo] & 0xFFFF_FFFF)
                if !used[e] { return e }
                lo += 1
            }
            return -1
        }

        /// The maximal chain of unused edges through edge `e`, in face direction; marks its edges used.
        mutating func chain(through e: Int) -> (verts: [Int32], closed: Bool) {
            var s = e
            var closed = false
            var steps = 0
            while steps <= from.count {
                let p = firstUnused(inKeys, from[s])
                if p < 0 { break }
                if p == e { closed = true; break }
                s = p
                steps += 1
            }
            var verts = [Int32]()
            verts.append(from[s])
            var cur = s
            used[cur] = true
            while true {
                if to[cur] == from[s] { closed = true; break }
                verts.append(to[cur])
                let nx = firstUnused(outKeys, to[cur])
                if nx < 0 { break }
                cur = nx
                used[cur] = true
            }
            return (verts, closed)
        }
    }

    /// The boundary loop through border edge (a, b), vertices in the direction of the faces' boundary edges. nil unless
    /// (a, b) is used by exactly one face. `closed` is false when the walk breaks (a non-manifold or open border).
    public static func boundaryLoop(_ m: PolyMesh, _ a: Int32, _ b: Int32) -> (verts: [Int32], closed: Bool)? {
        var g = BorderGraph(m, keep: nil)
        // the border edge in face direction (a→b or b→a)
        var e = -1
        for key in [CageLoops.dkey(a, b), CageLoops.dkey(b, a)] {
            let u = Int32(truncatingIfNeeded: key >> 32), v = Int32(truncatingIfNeeded: key & 0xFFFF_FFFF)
            var lo = 0, hi = g.from.count
            while lo < hi {
                let mid = (lo + hi) >> 1
                if g.from[mid] < u || (g.from[mid] == u && g.to[mid] < v) { lo = mid + 1 } else { hi = mid }
            }
            if lo < g.from.count && g.from[lo] == u && g.to[lo] == v { e = lo; break }
        }
        if e < 0 { return nil }
        let r = g.chain(through: e)
        return (r.verts, r.closed)
    }

    /// The boundary edges whose two ends are both selected, chained into maximal chains in face direction; closed when
    /// a chain is a full loop. Sorted by each chain's smallest vertex id.
    public static func borderChains(_ m: PolyMesh, selected: [Bool]) -> [(verts: [Int32], closed: Bool)] {
        var g = BorderGraph(m, keep: selected)
        var out = [(verts: [Int32], closed: Bool)]()
        for e in 0..<g.from.count where !g.used[e] { out.append(g.chain(through: e)) }
        var order = [(Int32, Int)]()
        for (i, c) in out.enumerated() { order.append((c.verts.min() ?? 0, i)) }
        order.sort { $0.0 != $1.0 ? $0.0 < $1.0 : $0.1 < $1.1 }
        return order.map { out[$0.1] }
    }

    // MARK: strip

    @inline(__always) private static func unit(_ v: SIMD3<Float>, fallback: SIMD3<Float>) -> SIMD3<Float> {
        let l = simd_length(v)
        return l > 1e-12 ? v / l : fallback
    }

    /// A quad strip along `stroke` (xyz flat) with surface `normals` (one per stroke point, xyz flat) and the given
    /// `width`. With a start edge the first row is that edge (the stroke starts at its midpoint, the width is its
    /// length). Vertices are not snapped here. The mesh is unchanged when no face could be made.
    public static func strip(_ m: inout PolyMesh, stroke: [Float], normals: [Float], width: Float, startEdge: (Int32, Int32)?) -> StripResult {
        var result = StripResult()
        var pts = stroke
        let nIn = pts.count / 3
        guard nIn >= 2, normals.count >= nIn * 3 else { return result }
        var w = width
        let nv0 = m.vertexCount
        if let (a, b) = startEdge {
            guard a >= 0, b >= 0, Int(a) < nv0, Int(b) < nv0, a != b else { return result }
            let pa = m.position(Int(a)), pb = m.position(Int(b))
            let mid = (pa + pb) * 0.5
            pts[0] = mid.x; pts[1] = mid.y; pts[2] = mid.z
            w = simd_length(pa - pb)
        }
        guard w > 0, w.isFinite else { return result }
        let len = polylineLength(pts)
        guard len > 0 else { return result }
        let rows = max(2, Int((len / w).rounded()) + 1)
        guard let s = samples(pts, count: rows, closed: false) else { return result }
        let p = lerpPoints(pts, s, closed: false)
        // normals with the same parameters
        var nrm = [Float](); nrm.reserveCapacity(rows * 3)
        for k in 0..<rows {
            let i0 = Int(s.seg[k]) * 3, i1 = i0 + 3, t = s.t[k]
            let n0 = SIMD3(normals[i0], normals[i0 + 1], normals[i0 + 2]), n1 = SIMD3(normals[i1], normals[i1 + 1], normals[i1 + 2])
            let n = unit(n0 * (1 - t) + n1 * t, fallback: unit(n0, fallback: SIMD3(0, 0, 1)))
            nrm.append(n.x); nrm.append(n.y); nrm.append(n.z)
        }
        @inline(__always) func P(_ i: Int) -> SIMD3<Float> { SIMD3(p[i * 3], p[i * 3 + 1], p[i * 3 + 2]) }
        @inline(__always) func N(_ i: Int) -> SIMD3<Float> { SIMD3(nrm[i * 3], nrm[i * 3 + 1], nrm[i * 3 + 2]) }
        @inline(__always) func side(_ i: Int) -> SIMD3<Float> {
            let t = unit(P(min(i + 1, rows - 1)) - P(max(i - 1, 0)), fallback: SIMD3(1, 0, 0))
            let n = N(i)
            return unit(simd_cross(n, t), fallback: unit(simd_cross(n, SIMD3(1, 0, 0)), fallback: SIMD3(0, 1, 0)))
        }
        let half = w * 0.5
        let l0: Int32, r0: Int32
        let s0 = side(0)
        if let (a, b) = startEdge {
            if simd_dot(m.position(Int(a)) - m.position(Int(b)), s0) > 0 { l0 = a; r0 = b } else { l0 = b; r0 = a }
        } else {
            l0 = CageDraw.addVertex(&m, P(0) + s0 * half)
            r0 = CageDraw.addVertex(&m, P(0) - s0 * half)
        }
        result.left.append(l0); result.right.append(r0)
        var quad: [Int32] = [0, 0, 0, 0]
        for i in 0..<(rows - 1) {
            let sd = side(i + 1)
            let nl = CageDraw.addVertex(&m, P(i + 1) + sd * half)
            let nr = CageDraw.addVertex(&m, P(i + 1) - sd * half)
            quad[0] = result.left[i]; quad[1] = result.right[i]; quad[2] = nr; quad[3] = nl
            let hint = unit(N(i) + N(i + 1), fallback: N(i))
            if CageDraw.addFace(&m, quad, normal: hint) == nil {
                m.positions.removeLast(6)
                break
            }
            result.left.append(nl); result.right.append(nr)
            result.faces += 1
        }
        if result.faces == 0 {
            m.positions.removeLast(m.positions.count - nv0 * 3)
            return StripResult()
        }
        return result
    }

    // MARK: contour ring

    /// The closed loop (xyz flat) re-started at the point of the loop nearest `start` (an exact point on a segment, put
    /// first), running the way that heads toward `next`. Distances leave out the component along `axis` (the tube's
    /// direction): rings cut by tilted planes otherwise pull the start toward where they rise, and the columns of a
    /// contour tube spiral. Successive rings then line up vertex for vertex.
    public static func aligned(_ loop: [Float], start: SIMD3<Float>, next: SIMD3<Float>, axis: SIMD3<Float>) -> [Float] {
        let n = loop.count / 3
        guard n >= 3 else { return loop }
        @inline(__always) func P(_ i: Int) -> SIMD3<Float> { SIMD3(loop[i * 3], loop[i * 3 + 1], loop[i * 3 + 2]) }
        let al = simd_length(axis)
        let ax = al > 1e-12 ? axis / al : SIMD3<Float>.zero
        @inline(__always) func flat(_ v: SIMD3<Float>) -> SIMD3<Float> { v - ax * simd_dot(v, ax) }
        // The closest point over all segments, measured across the axis.
        var bestSeg = 0
        var bestT: Float = 0
        var bestD = Float.infinity
        let s0 = flat(start)
        for i in 0..<n {
            let a = flat(P(i)), b = flat(P((i + 1) % n))
            let ab = b - a
            let l2 = simd_length_squared(ab)
            let t = l2 > 0 ? min(max(simd_dot(s0 - a, ab) / l2, 0), 1) : 0
            let d = simd_distance_squared(a + ab * t, s0)
            if d < bestD { bestD = d; bestSeg = i; bestT = t }
        }
        let i0 = bestSeg, i1 = (bestSeg + 1) % n
        let q = P(i0) + (P(i1) - P(i0)) * bestT
        // Forward runs i1, i1+1, …, i0; backward runs i0, i0-1, …, i1. Pick the one whose first few points head toward
        // `next` (a few points: section points are dense).
        let dir = flat(next - start)
        let k = max(1, n / 16)
        let fwd = simd_dot(flat(P((i1 + k) % n) - q), dir)
        let bwd = simd_dot(flat(P((i0 - k % n + n) % n) - q), dir)
        var out = [Float]()
        out.reserveCapacity((n + 1) * 3)
        out.append(q.x); out.append(q.y); out.append(q.z)
        for j in 0..<n {
            let i = bwd > fwd ? (i0 - j % n + n) % n : (i1 + j) % n
            out.append(loop[i * 3]); out.append(loop[i * 3 + 1]); out.append(loop[i * 3 + 2])
        }
        return out
    }

    /// Appends the vertices of a closed loop resampled to `count` points; returns their ids in order.
    public static func ring(_ m: inout PolyMesh, loop: [Float], count: Int) -> [Int32] {
        let pts = resampleClosed(loop, count: count)
        let n = pts.count / 3
        var ids = [Int32](); ids.reserveCapacity(n)
        let base = m.vertexCount
        m.positions.append(contentsOf: pts)
        for i in 0..<n { ids.append(Int32(base + i)) }
        return ids
    }

    // MARK: bridge

    /// Bridges chain `a` to chain `b` with quads (and triangles when the counts differ). Closed: two loops (3+ vertices
    /// each); open: two chains (2+ each). Returns an empty result and changes nothing when the chains share a vertex or
    /// are too short. `b` is reversed and rotated to the best fit. With equal counts `segments` rows of quads are made
    /// (the extra rows snapped to `surface`); otherwise one band.
    public static func bridge(_ m: inout PolyMesh, _ a: [Int32], _ b: [Int32], closed: Bool, segments: Int, surface: SurfaceIndex?) -> BridgeResult {
        var result = BridgeResult()
        let na = a.count, nb = b.count
        let nv0 = m.vertexCount
        let minCount = closed ? 3 : 2
        guard na >= minCount, nb >= minCount else { return result }
        var sortedB = b; sortedB.sort()
        for v in a {
            if v < 0 || Int(v) >= nv0 { return result }
            var lo = 0, hi = nb
            while lo < hi { let mid = (lo + hi) >> 1; if sortedB[mid] < v { lo = mid + 1 } else { hi = mid } }
            if lo < nb && sortedB[lo] == v { return result }
        }
        for v in b where v < 0 || Int(v) >= nv0 { return result }

        // flat positions of both chains
        var pa = [Float](); pa.reserveCapacity(na * 3)
        for v in a { let o = Int(v) * 3; pa.append(m.positions[o]); pa.append(m.positions[o + 1]); pa.append(m.positions[o + 2]) }
        var pb = [Float](); pb.reserveCapacity(nb * 3)
        for v in b { let o = Int(v) * 3; pb.append(m.positions[o]); pb.append(m.positions[o + 1]); pb.append(m.positions[o + 2]) }
        @inline(__always) func d2(_ x: [Float], _ i: Int, _ y: [Float], _ j: Int) -> Float {
            let dx = x[i * 3] - y[j * 3], dy = x[i * 3 + 1] - y[j * 3 + 1], dz = x[i * 3 + 2] - y[j * 3 + 2]
            return dx * dx + dy * dy + dz * dz
        }

        // orientation of b
        var bOrder = b
        if closed {
            var pbRev = [Float](); pbRev.reserveCapacity(nb * 3)
            for j in (0..<nb).reversed() { pbRev.append(pb[j * 3]); pbRev.append(pb[j * 3 + 1]); pbRev.append(pb[j * 3 + 2]) }
            var bestCost = Float.infinity, bestDir = 0, bestK = 0
            for dir in 0..<2 {
                let q = dir == 0 ? pb : pbRev
                for k in 0..<nb {
                    var cost: Float = 0
                    for i in 0..<na {
                        let j = (k + Int((Float(i) * Float(nb) / Float(na)).rounded())) % nb
                        cost += d2(pa, i, q, j)
                    }
                    if cost < bestCost { bestCost = cost; bestDir = dir; bestK = k }
                }
            }
            let src = bestDir == 0 ? b : Array(b.reversed())
            bOrder.removeAll(keepingCapacity: true)
            for j in 0..<nb { bOrder.append(src[(bestK + j) % nb]) }
        } else {
            let straight = sqrt(d2(pa, 0, pb, 0)) + sqrt(d2(pa, na - 1, pb, nb - 1))
            let crossed = sqrt(d2(pa, 0, pb, nb - 1)) + sqrt(d2(pa, na - 1, pb, 0))
            if crossed < straight { bOrder = Array(b.reversed()) }
        }

        // axis for the tube-outward winding hint (closed)
        var ca = SIMD3<Float>.zero, cb = SIMD3<Float>.zero
        var axis = SIMD3<Float>.zero
        var hasAxis = false
        if closed {
            for v in a { ca += m.position(Int(v)) }
            for v in bOrder { cb += m.position(Int(v)) }
            ca /= Float(na); cb /= Float(nb)
            let d = cb - ca
            let l = simd_length(d)
            if l > 1e-9 { axis = d / l; hasAxis = true }
        }
        @inline(__always) func hint(_ face: [Int32]) -> SIMD3<Float>? {
            guard hasAxis else { return nil }
            var c = SIMD3<Float>.zero
            for v in face { c += m.position(Int(v)) }
            c /= Float(face.count)
            let d = c - ca
            let perp = d - axis * simd_dot(d, axis)
            let l = simd_length(perp)
            return l > 1e-9 ? perp / l : nil
        }

        var quad: [Int32] = [0, 0, 0, 0], tri: [Int32] = [0, 0, 0]
        func addQuad() { let h = hint(quad); if CageDraw.addFace(&m, quad, normal: h) != nil { result.quads += 1 } else { result.rejected += 1 } }
        func addTri() { let h = hint(tri); if CageDraw.addFace(&m, tri, normal: h) != nil { result.triangles += 1 } else { result.rejected += 1 } }

        if na == nb {
            let segs = max(1, segments)
            var rows: [[Int32]] = [a]
            if segs > 1 {
                let base = m.vertexCount
                var pts = [Float](); pts.reserveCapacity((segs - 1) * na * 3)
                for j in 1..<segs {
                    let f = Float(j) / Float(segs)
                    for i in 0..<na {
                        for c in 0..<3 {
                            let x = pa[i * 3 + c]
                            pts.append(x + (m.positions[Int(bOrder[i]) * 3 + c] - x) * f)
                        }
                    }
                }
                if let surface { pts = surface.closestPoints(pts).points }
                m.positions.append(contentsOf: pts)
                for j in 1..<segs {
                    var row = [Int32](); row.reserveCapacity(na)
                    for i in 0..<na { row.append(Int32(base + (j - 1) * na + i)) }
                    rows.append(row)
                }
            }
            rows.append(bOrder)
            let count = closed ? na : na - 1
            for r in 0..<segs {
                for i in 0..<count {
                    let i1 = (i + 1) % na
                    quad[0] = rows[r][i]; quad[1] = rows[r][i1]; quad[2] = rows[r + 1][i1]; quad[3] = rows[r + 1][i]
                    addQuad()
                }
            }
            return result
        }

        // unequal counts: walk both chains by arc-length parameter
        func params(_ p: [Float], _ n: Int) -> [Float] {
            let segs = closed ? n : n - 1
            var u = [Float](repeating: 0, count: segs + 1)
            for i in 0..<segs { u[i + 1] = u[i] + d2(p, i, p, (i + 1) % n).squareRoot() }
            let total = u[segs]
            if total > 0 { for i in 0...segs { u[i] /= total } } else { for i in 0...segs { u[i] = Float(i) / Float(max(segs, 1)) } }
            return u
        }
        var pbo = [Float](); pbo.reserveCapacity(nb * 3)
        for v in bOrder { let o = Int(v) * 3; pbo.append(m.positions[o]); pbo.append(m.positions[o + 1]); pbo.append(m.positions[o + 2]) }
        let ua = params(pa, na), ub = params(pbo, nb)
        let endI = closed ? na : na - 1, endJ = closed ? nb : nb - 1
        var i = 0, j = 0
        while i < endI || j < endJ {
            let ai = a[i % na], ai1 = a[(i + 1) % na], bj = bOrder[j % nb], bj1 = bOrder[(j + 1) % nb]
            if i == endI {
                tri[0] = ai; tri[1] = bj1; tri[2] = bj
                addTri(); j += 1
            } else if j == endJ {
                tri[0] = ai; tri[1] = ai1; tri[2] = bj
                addTri(); i += 1
            } else {
                let cq = abs(ua[i + 1] - ub[j + 1]), ca2 = abs(ua[i + 1] - ub[j]), cb2 = abs(ua[i] - ub[j + 1])
                if cq <= ca2 && cq <= cb2 {
                    quad[0] = ai; quad[1] = ai1; quad[2] = bj1; quad[3] = bj
                    addQuad(); i += 1; j += 1
                } else if ca2 <= cb2 {
                    tri[0] = ai; tri[1] = ai1; tri[2] = bj
                    addTri(); i += 1
                } else {
                    tri[0] = ai; tri[1] = bj1; tri[2] = bj
                    addTri(); j += 1
                }
            }
        }
        return result
    }
}
