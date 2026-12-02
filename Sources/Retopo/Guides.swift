import Foundation
import simd

/// Guide curves on the model's surface that the quad edges should follow: closed loops (around an eye, a mouth, an
/// elbow) or open curves (a nose-to-mouth fold). Stored as surface points in the model's own space (the GLB's world
/// space, as GLTFLoader and BakeSource give it), so they survive remeshes of the same model.
///
/// Layout: one flat point stream and a CSR range table; `closed` and `labels` are per curve (labels are cold: "" for a
/// curve the user drew, a name such as "eye.left.inner" for one CharacterLoops found).
public struct GuideCurves: Sendable, Equatable, Codable {
    public var points: [Float] = []     // xyz per point
    public var start: [Int32] = [0]     // curve c = points start[c] ..< start[c + 1]; count + 1 entries
    public var closed: [Bool] = []      // per curve: a loop (last point joins the first) or an open curve
    public var labels: [String] = []    // per curve

    public init() {}

    public var count: Int { closed.count }
    public var isEmpty: Bool { closed.isEmpty }
    public var pointCount: Int { points.count / 3 }

    /// Point range of curve `c`.
    public func range(_ c: Int) -> Range<Int> { Int(start[c])..<Int(start[c + 1]) }

    public func point(_ i: Int) -> SIMD3<Float> { SIMD3(points[i * 3], points[i * 3 + 1], points[i * 3 + 2]) }

    /// The points of curve `c`.
    public func curve(_ c: Int) -> [SIMD3<Float>] { range(c).map(point) }

    /// Adds a curve (fewer than 2 points, or fewer than 3 for a loop, is ignored).
    public mutating func append(_ curve: [SIMD3<Float>], closed isClosed: Bool, label: String = "") {
        guard curve.count >= (isClosed ? 3 : 2) else { return }
        points.reserveCapacity(points.count + curve.count * 3)
        for p in curve { points.append(p.x); points.append(p.y); points.append(p.z) }
        start.append(Int32(points.count / 3))
        closed.append(isClosed)
        labels.append(label)
    }

    /// Adds every curve of `other`.
    public mutating func append(contentsOf other: GuideCurves) {
        for c in 0..<other.count { append(other.curve(c), closed: other.closed[c], label: other.labels[c]) }
    }

    /// Removes curve `c`.
    public mutating func remove(_ c: Int) {
        let r = range(c)
        points.removeSubrange(r.lowerBound * 3..<r.upperBound * 3)
        start.remove(at: c + 1)
        for k in (c + 1)..<start.count { start[k] -= Int32(r.count) }
        closed.remove(at: c)
        labels.remove(at: c)
    }

    /// Keeps the curves for which `keep(label)` is true.
    public mutating func filter(labels keep: (String) -> Bool) {
        var out = GuideCurves()
        for c in 0..<count where keep(labels[c]) { out.append(curve(c), closed: closed[c], label: labels[c]) }
        self = out
    }

    /// Length of curve `c` (the closing segment included for loops).
    public func length(_ c: Int) -> Float {
        let r = range(c)
        var sum: Float = 0
        for i in r.lowerBound..<(r.upperBound - 1) { sum += distance(point(i), point(i + 1)) }
        if closed[c] && r.count > 2 { sum += distance(point(r.upperBound - 1), point(r.lowerBound)) }
        return sum
    }

    /// The curves a remesh at quad size `scale` can follow: loops at least `minLoop` quads around and open curves at
    /// least `minCurve` quads long; of two curves closer than `minGap` quads on average (concentric eye rings at a low
    /// quad count), the shorter one is dropped. Returns the kept curves and how many were dropped.
    /// `curveScales`: a relative quad size per curve (adaptive sizes: the face's quads are smaller); nil = all 1.
    public func fitting(scale: Float, curveScales: [Float]? = nil, minLoop: Float = 8, minCurve: Float = 3,
                        minGap: Float = 1) -> (GuideCurves, skipped: Int) {
        guard scale > 0, !isEmpty else { return (self, 0) }
        let lengths = (0..<count).map(length)
        let cs = curveScales.flatMap { $0.count == count ? $0 : nil } ?? [Float](repeating: 1, count: count)
        var keep = (0..<count).map { lengths[$0] >= (closed[$0] ? minLoop : minCurve) * scale * cs[$0] }
        // shortest first: each is checked against every longer curve still kept
        let order = (0..<count).sorted { lengths[$0] < lengths[$1] }
        for (k, a) in order.enumerated() where keep[a] {
            for b in order[(k + 1)...] where keep[b] {
                var sum: Float = 0
                let rb = range(b)
                for i in range(a) {
                    let p = point(i)
                    var best = Float.infinity
                    for j in rb { best = min(best, distance_squared(p, point(j))) }
                    sum += best.squareRoot()
                }
                if sum / Float(range(a).count) < minGap * scale * min(cs[a], cs[b]) { keep[a] = false; break }
            }
        }
        var out = GuideCurves()
        for c in 0..<count where keep[c] { out.append(curve(c), closed: closed[c], label: labels[c]) }
        return (out, count - out.count)
    }

    // Lenient decoding: a missing or malformed table decodes as no curves.
    private enum CodingKeys: String, CodingKey { case points, start, closed, labels }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let points = try c.decodeIfPresent([Float].self, forKey: .points) ?? []
        let start = try c.decodeIfPresent([Int32].self, forKey: .start) ?? [0]
        let closed = try c.decodeIfPresent([Bool].self, forKey: .closed) ?? []
        var labels = try c.decodeIfPresent([String].self, forKey: .labels) ?? []
        if labels.count != closed.count { labels = Array(repeating: "", count: closed.count) }
        guard start.count == closed.count + 1, start.first == 0, Int(start.last ?? 0) * 3 == points.count,
              zip(start, start.dropFirst()).allSatisfy({ $0 <= $1 }) else { return }
        self.points = points; self.start = start; self.closed = closed; self.labels = labels
    }
}

/// How strongly guide curves steer the remesh. Distances are in quad sizes (the target quad edge).
public struct GuideOptions: Sendable, Equatable {
    /// Directions within this distance of a guide are pulled along it (soft, fading out with distance).
    public var band: Float = 2.0
    /// Pull at the guide itself, relative to all neighbours together (sharp edges use 1).
    public var weight: Float = 10
    /// Dense vertices this close (in dense edge lengths) are locked to the guide's direction.
    public var hard: Float = 0.75
    /// After the remesh, quad vertices within this distance of a guide move onto it.
    public var snap: Float = 0.3
    public init() {}
}

/// Guide curves prepared for the solvers: straight segments (flat streams) with a spatial hash for nearest queries.
/// Built once per remesh; queries allocate nothing.
public struct GuideLines: Sendable, Equatable {
    var a: [Float] = []         // 3 per segment: start
    var b: [Float] = []         // 3 per segment: end
    var cell: Float = 1         // hash cell size (the largest query radius)
    var keys: [UInt64] = []     // sorted cell keys, one entry per (cell, segment) pair
    var items: [Int32] = []     // segment per entry, same order as keys

    public var segmentCount: Int { a.count / 3 }
    public var isEmpty: Bool { a.isEmpty }

    /// Segments of every curve (loops closed), split so none is longer than `spacing`. `cell` = the largest radius
    /// later queries use.
    public init(_ guides: GuideCurves, spacing: Float, cell: Float) {
        self.cell = max(cell, 1e-12)
        let step = max(spacing, 1e-12)
        for c in 0..<guides.count {
            let r = guides.range(c)
            let n = r.count
            let segs = guides.closed[c] ? n : n - 1
            guard segs > 0 else { continue }
            for k in 0..<segs {
                let p = guides.point(r.lowerBound + k), q = guides.point(r.lowerBound + (k + 1) % n)
                let parts = max(1, Int((distance(p, q) / step).rounded(.up)))
                for s in 0..<parts {
                    let u = p + (q - p) * (Float(s) / Float(parts)), w = p + (q - p) * (Float(s + 1) / Float(parts))
                    a.append(u.x); a.append(u.y); a.append(u.z)
                    b.append(w.x); b.append(w.y); b.append(w.z)
                }
            }
        }
        buildHash()
    }

    @inline(__always) static func key(_ x: Int, _ y: Int, _ z: Int) -> UInt64 {
        UInt64(UInt32(truncatingIfNeeded: x + (1 << 20))) << 42 | UInt64(UInt32(truncatingIfNeeded: y + (1 << 20))) << 21
            | UInt64(UInt32(truncatingIfNeeded: z + (1 << 20)) & 0x1F_FFFF)
    }

    @inline(__always) func cellOf(_ p: SIMD3<Float>) -> SIMD3<Int32> {
        SIMD3<Int32>((p / cell).rounded(.down))
    }

    private mutating func buildHash() {
        var pairs = [(UInt64, Int32)]()
        pairs.reserveCapacity(segmentCount * 2)
        for s in 0..<segmentCount {
            let p = SIMD3<Float>(a[s * 3], a[s * 3 + 1], a[s * 3 + 2]), q = SIMD3<Float>(b[s * 3], b[s * 3 + 1], b[s * 3 + 2])
            let lo = cellOf(simd_min(p, q)), hi = cellOf(simd_max(p, q))
            for x in lo.x...hi.x { for y in lo.y...hi.y { for z in lo.z...hi.z {
                pairs.append((Self.key(Int(x), Int(y), Int(z)), Int32(s)))
            } } }
        }
        pairs.sort { $0.0 < $1.0 || ($0.0 == $1.0 && $0.1 < $1.1) }
        keys = pairs.map(\.0); items = pairs.map(\.1)
    }

    /// The nearest segment point within `radius` (≤ cell): distance, the point and the segment's unit direction.
    /// nil when nothing is that close.
    @inline(__always)
    func nearest(_ p: SIMD3<Float>, radius: Float) -> (distance: Float, point: SIMD3<Float>, tangent: SIMD3<Float>)? {
        guard !keys.isEmpty else { return nil }
        let c = cellOf(p)
        var best = radius * radius
        var bp = SIMD3<Float>(), bt = SIMD3<Float>()
        var found = false
        for x in (c.x - 1)...(c.x + 1) { for y in (c.y - 1)...(c.y + 1) { for z in (c.z - 1)...(c.z + 1) {
            let k = Self.key(Int(x), Int(y), Int(z))
            // lower bound
            var lo = 0, hi = keys.count
            while lo < hi { let m = (lo + hi) >> 1; if keys[m] < k { lo = m + 1 } else { hi = m } }
            var i = lo
            while i < keys.count && keys[i] == k {
                let s = Int(items[i])
                let sa = SIMD3<Float>(a[s * 3], a[s * 3 + 1], a[s * 3 + 2]), sb = SIMD3<Float>(b[s * 3], b[s * 3 + 1], b[s * 3 + 2])
                let d = sb - sa
                let l2 = length_squared(d)
                let t = l2 > 0 ? min(max(dot(p - sa, d) / l2, 0), 1) : 0
                let q = sa + d * t
                let dd = length_squared(p - q)
                if dd < best && l2 > 0 { best = dd; bp = q; bt = d / l2.squareRoot(); found = true }
                i += 1
            }
        } } }
        return found ? (best.squareRoot(), bp, bt) : nil
    }

    /// A copy mirrored through `plane` (unit normal xyz, offset w), segments in the same order.
    func mirrored(_ plane: SIMD4<Float>) -> GuideLines {
        var m = self
        let n = SIMD3<Float>(plane.x, plane.y, plane.z)
        for s in 0..<segmentCount {
            for arr in [0, 1] {
                var p = arr == 0 ? SIMD3<Float>(a[s * 3], a[s * 3 + 1], a[s * 3 + 2]) : SIMD3<Float>(b[s * 3], b[s * 3 + 1], b[s * 3 + 2])
                p -= 2 * (dot(n, p) - plane.w) * n
                if arr == 0 { m.a[s * 3] = p.x; m.a[s * 3 + 1] = p.y; m.a[s * 3 + 2] = p.z }
                else { m.b[s * 3] = p.x; m.b[s * 3 + 1] = p.y; m.b[s * 3 + 2] = p.z }
            }
        }
        m.buildHash()
        return m
    }

    /// Every segment end moved to the nearest point of `surface`.
    func projected(onto surface: SurfaceIndex) -> GuideLines {
        guard !isEmpty else { return self }
        var m = self
        m.a = surface.closestPoints(a).points
        m.b = surface.closestPoints(b).points
        m.buildHash()
        return m
    }

    /// This plus `other`'s segments.
    func merged(_ other: GuideLines) -> GuideLines {
        var m = self
        m.a += other.a; m.b += other.b
        m.cell = max(cell, other.cell)
        m.buildHash()
        return m
    }

    // MARK: solver inputs

    /// Field targets on vertices (flat positions/normals): within `hardRadius` the direction is locked along the
    /// nearest guide; out to `band` it is pulled with `weight` × (1 − d/band)². Returns the number of vertices touched.
    func fieldTargets(positions: [Float], normals: [Float], hardRadius: Float, band: Float, weight: Float,
                      constraint: inout [Float], guide: inout [Float], guideWeight: inout [Float]) -> Int {
        let n = positions.count / 3
        var touched = 0
        for v in 0..<n {
            let p = SIMD3<Float>(positions[v * 3], positions[v * 3 + 1], positions[v * 3 + 2])
            guard let hit = nearest(p, radius: band) else { continue }
            let nv = SIMD3<Float>(normals[v * 3], normals[v * 3 + 1], normals[v * 3 + 2])
            guard let u = RoSy.tangent(hit.tangent, nv, eps: 0.2) else { continue }   // guide runs along the normal: skip
            touched += 1
            let hasBoundary = constraint[v * 3] != 0 || constraint[v * 3 + 1] != 0 || constraint[v * 3 + 2] != 0
            if hit.distance <= hardRadius && !hasBoundary {
                constraint[v * 3] = u.x; constraint[v * 3 + 1] = u.y; constraint[v * 3 + 2] = u.z
            } else {
                let f = 1 - hit.distance / band
                let w = weight * f * f
                if w > guideWeight[v] {
                    guide[v * 3] = u.x; guide[v * 3 + 1] = u.y; guide[v * 3 + 2] = u.z
                    guideWeight[v] = w
                }
            }
        }
        return touched
    }

    /// Lattice-line constraints: vertices within `tolerance` of a guide get the unit tangent across it (xyz) and the
    /// offset of the guide point along it, so the position solver can put a lattice line on the guide.
    func lineConstraints(positions: [Float], normals: [Float], tolerance: Float,
                         lineNormal: inout [Float], lineOffset: inout [Float]) -> Int {
        let n = positions.count / 3
        var count = 0
        for v in 0..<n where lineNormal[v * 3] == 0 && lineNormal[v * 3 + 1] == 0 && lineNormal[v * 3 + 2] == 0 {
            let p = SIMD3<Float>(positions[v * 3], positions[v * 3 + 1], positions[v * 3 + 2])
            guard let hit = nearest(p, radius: tolerance) else { continue }
            let nv = SIMD3<Float>(normals[v * 3], normals[v * 3 + 1], normals[v * 3 + 2])
            guard let m = RoSy.tangent(cross(nv, hit.tangent), nv, eps: 0.2) else { continue }
            lineNormal[v * 3] = m.x; lineNormal[v * 3 + 1] = m.y; lineNormal[v * 3 + 2] = m.z
            lineOffset[v] = dot(m, hit.point)
            count += 1
        }
        return count
    }

    /// Moves vertices within `tolerance` of a guide onto it. Returns how many moved.
    func snap(_ positions: inout [Float], tolerance: Float) -> Int {
        var moved = 0
        for v in 0..<(positions.count / 3) {
            let p = SIMD3<Float>(positions[v * 3], positions[v * 3 + 1], positions[v * 3 + 2])
            guard let hit = nearest(p, radius: tolerance) else { continue }
            positions[v * 3] = hit.point.x; positions[v * 3 + 1] = hit.point.y; positions[v * 3 + 2] = hit.point.z
            moved += 1
        }
        return moved
    }
}

public enum GuideField {
    /// How well a quad mesh follows guides: sample the guides every 0.25 × `scale`; a sample is covered when a mesh
    /// edge within 0.15 × scale runs within 25° of the guide there. Returns the covered fraction and the mean distance
    /// to the nearest edge ÷ scale.
    public static func alignment(_ mesh: PolyMesh, guides: GuideCurves, scale: Float) -> (coverage: Float, distance: Float) {
        guard !guides.isEmpty, mesh.faceCount > 0, scale > 0 else { return (0, 0) }
        // mesh edges as segments (each undirected edge once)
        var curves = GuideCurves()
        var seen = Set<UInt64>()
        for f in 0..<mesh.faceCount {
            let s = Int(mesh.faceStart[f]), e = Int(mesh.faceStart[f + 1])
            for k in s..<e {
                let i = mesh.faceVerts[k], j = mesh.faceVerts[k + 1 == e ? s : k + 1]
                let key = UInt64(UInt32(min(i, j))) << 32 | UInt64(UInt32(max(i, j)))
                if seen.insert(key).inserted { curves.append([mesh.position(Int(i)), mesh.position(Int(j))], closed: false) }
            }
        }
        let edges = GuideLines(curves, spacing: .infinity, cell: 0.5 * scale)
        let samples = GuideLines(guides, spacing: 0.25 * scale, cell: scale)
        var covered = 0, total = 0
        var dist = 0.0
        for s in 0..<samples.segmentCount {
            let p = SIMD3<Float>(samples.a[s * 3], samples.a[s * 3 + 1], samples.a[s * 3 + 2])
            let q = SIMD3<Float>(samples.b[s * 3], samples.b[s * 3 + 1], samples.b[s * 3 + 2])
            let t = normalize(q - p)
            total += 1
            guard let hit = edges.nearest(p, radius: 0.5 * scale) else { dist += 0.5; continue }
            dist += Double(hit.distance / scale)
            if hit.distance <= 0.15 * scale && abs(dot(hit.tangent, t)) >= cos(25 * Float.pi / 180) { covered += 1 }
        }
        return (total > 0 ? Float(covered) / Float(total) : 0, total > 0 ? Float(dist / Double(total)) : 0)
    }
}
