import Foundation
import simd

/// Detail the user painted on the model: round stamps on the surface that make quads smaller (factor > 1) or larger
/// (factor < 1) around them. In the model's own space, like GuideCurves. `factor` multiplies the quad density
/// (quads per area): 4 = edges half as long, 0.25 = twice as long.
public struct DensityPaint: Sendable, Equatable, Codable {
    public var points: [Float] = []     // xyz per stamp
    public var radius: [Float] = []     // per stamp, model units
    public var factor: [Float] = []     // per stamp

    public init() {}

    public var count: Int { radius.count }
    public var isEmpty: Bool { radius.isEmpty }
    public func point(_ i: Int) -> SIMD3<Float> { SIMD3(points[i * 3], points[i * 3 + 1], points[i * 3 + 2]) }

    public mutating func append(_ p: SIMD3<Float>, radius r: Float, factor f: Float) {
        guard r > 0, f > 0 else { return }
        points.append(p.x); points.append(p.y); points.append(p.z)
        radius.append(r); factor.append(f)
    }

    public mutating func removeLast() {
        guard !isEmpty else { return }
        points.removeLast(3); radius.removeLast(); factor.removeLast()
    }

    /// A copy mirrored through `plane` (unit normal xyz, offset w), appended to the original stamps.
    func withMirror(_ plane: SIMD4<Float>) -> DensityPaint {
        var out = self
        let n = SIMD3<Float>(plane.x, plane.y, plane.z)
        for i in 0..<count {
            var p = point(i)
            p -= 2 * (dot(n, p) - plane.w) * n
            out.append(p, radius: radius[i], factor: factor[i])
        }
        return out
    }

    private enum CodingKeys: String, CodingKey { case points, radius, factor }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let p = try c.decodeIfPresent([Float].self, forKey: .points) ?? []
        let r = try c.decodeIfPresent([Float].self, forKey: .radius) ?? []
        let f = try c.decodeIfPresent([Float].self, forKey: .factor) ?? []
        guard p.count == r.count * 3, f.count == r.count else { return }
        points = p; radius = r; factor = f
    }
}

/// Where the remesh puts more (or fewer) quads. The result is a relative edge length per vertex (1 = the uniform
/// size); the face count stays at the target, so detail in one place costs quads elsewhere.
public struct DensityOptions: Sendable, Equatable {
    /// 0 = even quads everywhere; 1 = strongly smaller quads where the surface curves (detail) and larger on flat areas.
    public var adaptive: Float = 0
    /// Parts thinner than two quads get quads small enough to keep their shape.
    public var thickness = false
    /// The largest edge is at most this many times the smallest.
    public var maxRatio: Float = 4
    /// How fast the size may change: at most this much (relative) per unit of distance ÷ local size (≈ per quad).
    public var gradation: Float = 0.3
    public var paint = DensityPaint()
    public init() {}

    /// Whether anything makes the sizes uneven.
    public var isActive: Bool { adaptive > 0 || thickness || !paint.isEmpty }
}

public struct DensityReport: Sendable, Codable, Equatable {
    public var minSize: Float = 1, maxSize: Float = 1   // relative edge lengths after normalisation
    public var thinVertices = 0                         // vertices the thickness rule shrank
    public var paintedVertices = 0                      // vertices inside a paint stamp
    public var seconds = 0.0
    public init() {}
}

public enum DensityField {
    /// Relative edge length per vertex of `mesh` (1 = the uniform size `scale`), normalised so the area-weighted mean
    /// of 1/size² is 1 (the face count stays). `index` is a ray/closest index over the same surface (thickness rays).
    public static func compute(_ mesh: TriMesh, index: SurfaceIndex, scale: Float,
                               options: DensityOptions) -> (sizes: [Float], report: DensityReport) {
        let t0 = CFAbsoluteTimeGetCurrent()
        let n = mesh.vertexCount
        var report = DensityReport()
        var sizes = [Float](repeating: 1, count: n)
        guard options.isActive, n > 0, scale > 0 else { return (sizes, report) }

        let g = geometry(mesh)
        var rho = [Float](repeating: 1, count: n)

        if options.adaptive > 0 { applyCurvature(g, scale: scale, adaptive: options.adaptive, rho: &rho) }
        if options.thickness {
            report.thinVertices = applyThickness(g, index: index, scale: scale, rho: &rho)
        }
        if !options.paint.isEmpty {
            report.paintedVertices = applyPaint(g, paint: options.paint, rho: &rho)
        }
        for v in 0..<n { sizes[v] = 1 / rho[v].squareRoot() }

        clampRatio(g, maxRatio: options.maxRatio, sizes: &sizes)
        grade(g, gradation: options.gradation, scale: scale, sizes: &sizes)

        // Normalise: the area-weighted mean of 1/s² becomes 1.
        var num = 0.0, den = 0.0
        for v in 0..<n where g.area[v] > 0 {
            num += Double(g.area[v]) / Double(sizes[v] * sizes[v])
            den += Double(g.area[v])
        }
        if den > 0, num > 0 {
            let f = Float((num / den).squareRoot())
            for v in 0..<n where g.area[v] > 0 { sizes[v] *= f }
        }
        var lo = Float.infinity, hi: Float = 0
        for v in 0..<n where g.area[v] > 0 { lo = min(lo, sizes[v]); hi = max(hi, sizes[v]) }
        if lo <= hi { report.minSize = lo; report.maxSize = hi }
        report.seconds = CFAbsoluteTimeGetCurrent() - t0
        return (sizes, report)
    }

    // MARK: geometry streams

    private struct Geometry {
        var n = 0
        var pos: [Float] = []
        var normal: [Float] = []
        var area: [Float] = []          // one third of incident triangle areas; 0 = unused vertex
        var adjStart: [Int32] = []
        var adj: [Int32] = []
        var edgeLen: [Float] = []       // per adjacency entry
        var meanEdge: Float = 1
    }

    private static func geometry(_ mesh: TriMesh) -> Geometry {
        var g = Geometry()
        let n = mesh.vertexCount, nt = mesh.triangleSlots
        g.n = n
        g.pos = mesh.positions
        g.normal = [Float](repeating: 0, count: n * 3)
        g.area = [Float](repeating: 0, count: n)
        var keys = [UInt64]()
        keys.reserveCapacity(nt * 6)
        mesh.tris.withUnsafeBufferPointer { tris in
        mesh.positions.withUnsafeBufferPointer { pos in
            for t in 0..<nt {
                let i0 = tris[t * 3], i1 = tris[t * 3 + 1], i2 = tris[t * 3 + 2]
                if i0 < 0 || i1 < 0 || i2 < 0 { continue }
                let v0 = Int(i0), v1 = Int(i1), v2 = Int(i2)
                let p0 = SIMD3(pos[v0 * 3], pos[v0 * 3 + 1], pos[v0 * 3 + 2])
                let p1 = SIMD3(pos[v1 * 3], pos[v1 * 3 + 1], pos[v1 * 3 + 2])
                let p2 = SIMD3(pos[v2 * 3], pos[v2 * 3 + 1], pos[v2 * 3 + 2])
                let cr = cross(p1 - p0, p2 - p0)
                let len = length(cr)
                let a = len * 0.5 / 3
                g.area[v0] += a; g.area[v1] += a; g.area[v2] += a
                if len > 0 {
                    let fn = cr / len
                    let a0 = atan2(len, dot(p1 - p0, p2 - p0))
                    let a1 = atan2(len, dot(p2 - p1, p0 - p1))
                    let a2 = atan2(len, dot(p0 - p2, p1 - p2))
                    for k in 0..<3 {
                        g.normal[v0 * 3 + k] += fn[k] * a0
                        g.normal[v1 * 3 + k] += fn[k] * a1
                        g.normal[v2 * 3 + k] += fn[k] * a2
                    }
                }
                let a64 = UInt64(UInt32(i0)), b64 = UInt64(UInt32(i1)), c64 = UInt64(UInt32(i2))
                keys.append(a64 << 32 | b64); keys.append(b64 << 32 | a64)
                keys.append(b64 << 32 | c64); keys.append(c64 << 32 | b64)
                keys.append(c64 << 32 | a64); keys.append(a64 << 32 | c64)
            }
        }}
        for v in 0..<n {
            let s = SIMD3<Float>(g.normal[v * 3], g.normal[v * 3 + 1], g.normal[v * 3 + 2])
            let l = length(s)
            let u = l > 1e-20 ? s / l : SIMD3<Float>(0, 0, 1)
            g.normal[v * 3] = u.x; g.normal[v * 3 + 1] = u.y; g.normal[v * 3 + 2] = u.z
        }
        keys.sort()
        g.adjStart = [Int32](repeating: 0, count: n + 1)
        g.adj.reserveCapacity(keys.count / 2)
        var prev = UInt64.max
        for k in keys where k != prev {
            prev = k
            g.adjStart[Int(k >> 32) + 1] += 1
            g.adj.append(Int32(truncatingIfNeeded: k & 0xFFFF_FFFF))
        }
        for v in 0..<n { g.adjStart[v + 1] += g.adjStart[v] }
        g.edgeLen = [Float](repeating: 0, count: g.adj.count)
        var sum = 0.0
        for v in 0..<n {
            let p = SIMD3<Float>(g.pos[v * 3], g.pos[v * 3 + 1], g.pos[v * 3 + 2])
            for e in Int(g.adjStart[v])..<Int(g.adjStart[v + 1]) {
                let u = Int(g.adj[e])
                let q = SIMD3<Float>(g.pos[u * 3], g.pos[u * 3 + 1], g.pos[u * 3 + 2])
                let l = length(q - p)
                g.edgeLen[e] = l
                sum += Double(l)
            }
        }
        g.meanEdge = g.adj.isEmpty ? 1 : max(1e-12, Float(sum / Double(g.adj.count)))
        return g
    }

    // MARK: curvature

    private static func applyCurvature(_ g: Geometry, scale: Float, adaptive: Float, rho: inout [Float]) {
        let n = g.n
        var k = [Float](repeating: 0, count: n)
        for v in 0..<n {
            let s = Int(g.adjStart[v]), e = Int(g.adjStart[v + 1])
            if e == s { continue }
            let nv = SIMD3<Float>(g.normal[v * 3], g.normal[v * 3 + 1], g.normal[v * 3 + 2])
            var acc: Float = 0
            for j in s..<e {
                let u = Int(g.adj[j])
                let nu = SIMD3<Float>(g.normal[u * 3], g.normal[u * 3 + 1], g.normal[u * 3 + 2])
                let ang = acos(max(-1, min(1, dot(nv, nu))))
                acc += ang / max(g.edgeLen[j], 1e-12)
            }
            k[v] = acc / Float(e - s)
        }
        let ratio = scale / g.meanEdge
        let rounds = max(2, min(40, Int(ratio * ratio)))
        var tmp = [Float](repeating: 0, count: n)
        for _ in 0..<rounds {
            for v in 0..<n {
                let s = Int(g.adjStart[v]), e = Int(g.adjStart[v + 1])
                var acc = k[v]
                for j in s..<e { acc += k[Int(g.adj[j])] }
                tmp[v] = acc / Float(e - s + 1)
            }
            swap(&k, &tmp)
        }
        let power = 2 * adaptive
        for v in 0..<n where g.area[v] > 0 {
            rho[v] *= powf(1 + k[v] * scale / 0.35, power)
        }
    }

    // MARK: thickness

    private static func applyThickness(_ g: Geometry, index: SurfaceIndex, scale: Float, rho: inout [Float]) -> Int {
        let n = g.n
        var thick = [Float](repeating: .infinity, count: n)
        let chunk = 512
        let chunks = (n + chunk - 1) / chunk
        let off = 1e-4 * scale
        thick.withUnsafeMutableBufferPointer { out in
            let outP = SendablePointer(out.baseAddress!)
            g.pos.withUnsafeBufferPointer { pos in
            g.normal.withUnsafeBufferPointer { nrm in
            g.area.withUnsafeBufferPointer { area in
                DispatchQueue.concurrentPerform(iterations: chunks) { c in
                    let lo = c * chunk, hi = min(n, lo + chunk)
                    for v in lo..<hi where area[v] > 0 {
                        let p = SIMD3<Float>(pos[v * 3], pos[v * 3 + 1], pos[v * 3 + 2])
                        let nv = SIMD3<Float>(nrm[v * 3], nrm[v * 3 + 1], nrm[v * 3 + 2])
                        let hits = index.allHits(origin: p - nv * off, direction: -nv, maxHits: 2)
                        if let t = hits.first { outP.p[v] = t }
                    }
                }
            }}}
        }
        var thin = 0
        let limit = 2 * scale
        for v in 0..<n where thick[v] < limit {
            rho[v] *= min((limit / max(thick[v], 1e-12)) * (limit / max(thick[v], 1e-12)), 16)
            thin += 1
        }
        return thin
    }

    // MARK: paint

    private static func applyPaint(_ g: Geometry, paint: DensityPaint, rho: inout [Float]) -> Int {
        let n = g.n
        var inside = [Bool](repeating: false, count: n)
        for i in 0..<paint.count {
            let c = paint.point(i)
            let r = paint.radius[i]
            let r2 = r * r
            let logF = logf(paint.factor[i])
            for v in 0..<n where g.area[v] > 0 {
                let dx = g.pos[v * 3] - c.x
                if abs(dx) >= r { continue }
                let dy = g.pos[v * 3 + 1] - c.y
                if abs(dy) >= r { continue }
                let dz = g.pos[v * 3 + 2] - c.z
                let d2 = dx * dx + dy * dy + dz * dz
                if d2 >= r2 { continue }
                let w = 1 - d2 / r2
                rho[v] *= expf(logF * w * w)
                inside[v] = true
            }
        }
        var count = 0
        for v in 0..<n where inside[v] { count += 1 }
        return count
    }

    // MARK: ratio and gradation

    private static func clampRatio(_ g: Geometry, maxRatio: Float, sizes: inout [Float]) {
        let n = g.n
        var order = [Int32]()
        order.reserveCapacity(n)
        var logs = [Float](repeating: 0, count: n)
        var total: Double = 0
        for v in 0..<n where g.area[v] > 0 {
            logs[v] = logf(sizes[v]); order.append(Int32(v)); total += Double(g.area[v])
        }
        guard !order.isEmpty, maxRatio >= 1 else { return }
        order.sort { logs[Int($0)] < logs[Int($1)] }
        var acc = 0.0
        var median = logs[Int(order[0])]
        for v in order {
            acc += Double(g.area[Int(v)])
            if acc >= total * 0.5 { median = logs[Int(v)]; break }
        }
        let half = logf(maxRatio) * 0.5
        for v in order { sizes[Int(v)] = expf(max(median - half, min(median + half, logs[Int(v)]))) }
    }

    private static func grade(_ g: Geometry, gradation: Float, scale: Float, sizes: inout [Float]) {
        guard gradation > 0 else { return }
        let n = g.n
        let k = gradation / scale
        for _ in 0..<50 {
            var change: Float = 0
            for pass in 0..<2 {
                var v = pass == 0 ? 0 : n - 1
                let step = pass == 0 ? 1 : -1
                while v >= 0 && v < n {
                    var s = sizes[v]
                    for j in Int(g.adjStart[v])..<Int(g.adjStart[v + 1]) {
                        let su = sizes[Int(g.adj[j])]
                        s = min(s, su + k * g.edgeLen[j] * su)
                    }
                    change = max(change, sizes[v] - s)
                    sizes[v] = s
                    v += step
                }
            }
            if change <= 1e-4 { break }
        }
    }
}

private struct SendablePointer: @unchecked Sendable {
    let p: UnsafeMutablePointer<Float>
    init(_ p: UnsafeMutablePointer<Float>) { self.p = p }
}
