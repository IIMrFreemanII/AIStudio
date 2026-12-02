import Foundation
import simd

public struct PositionOptions: Sendable, Equatable {
    public var iterations = 10      // Gauss-Seidel sweeps per level
    /// Symmetric remesh of one half: boundary vertices on this plane (unit normal xyz, offset w) get a lattice line
    /// exactly on it, so the half's border vertices land on the plane and weld to their mirror images.
    public var mirrorPlane: SIMD4<Float>? = nil
    /// Guide curves: vertices within `guideTolerance` × the level's mean edge length of a guide get a lattice line
    /// through it (the same slide as the mirror seam), so a quad edge loop runs along the guide.
    public var guides: GuideLines? = nil
    public var guideTolerance: Float = 0.6
    /// Relative lattice spacing per level-0 vertex (× scale; nil = even): adaptive quad sizes.
    public var sizes: [Float]? = nil
    public init() {}
}

public struct PositionReport: Sendable, Codable, Equatable {
    public var meanMisfit: Float = 0    // mean over level-0 edges of |a - b| / scale, (a, b) = compatPosition4 of the endpoints
    public var lineVertices = 0         // level-0 vertices holding a lattice line (mirror seam or guide)
    public var seconds = 0.0
    public init() {}
}

/// Instant Meshes' 4-PoSy helpers (extrinsic), copied from its field optimiser.
enum PoSy {
    @inline(__always)
    static func middlePoint(_ p0: SIMD3<Float>, _ n0: SIMD3<Float>, _ p1: SIMD3<Float>, _ n1: SIMD3<Float>) -> SIMD3<Float> {
        let n0p0 = dot(n0, p0), n0p1 = dot(n0, p1), n1p0 = dot(n1, p0), n1p1 = dot(n1, p1), n0n1 = dot(n0, n1)
        let denom = 1 / (1 - n0n1 * n0n1 + 1e-4)
        let l0 = 2 * (n0p1 - n0p0 - n0n1 * (n1p0 - n1p1)) * denom
        let l1 = 2 * (n1p0 - n1p1 - n0n1 * (n0p1 - n0p0)) * denom
        return 0.5 * (p0 + p1) - 0.25 * (n0 * l0 + n1 * l1)
    }

    @inline(__always)
    static func floor4(_ o: SIMD3<Float>, _ q: SIMD3<Float>, _ n: SIMD3<Float>, _ p: SIMD3<Float>,
                       _ scale: Float, _ inv: Float) -> SIMD3<Float> {
        let t = cross(n, q), d = p - o
        return o + q * (dot(q, d) * inv).rounded(.down) * scale + t * (dot(t, d) * inv).rounded(.down) * scale
    }

    @inline(__always)
    static func round4(_ o: SIMD3<Float>, _ q: SIMD3<Float>, _ n: SIMD3<Float>, _ p: SIMD3<Float>,
                       _ scale: Float, _ inv: Float) -> SIMD3<Float> {
        let t = cross(n, q), d = p - o
        return o + q * (dot(q, d) * inv).rounded(.toNearestOrAwayFromZero) * scale
                 + t * (dot(t, d) * inv).rounded(.toNearestOrAwayFromZero) * scale
    }

    /// compatPosition4 with each side on its own lattice spacing (adaptive sizes).
    @inline(__always)
    static func compatPosition4(_ p0: SIMD3<Float>, _ n0: SIMD3<Float>, _ q0: SIMD3<Float>, _ o0: SIMD3<Float>, _ s0: Float,
                                _ p1: SIMD3<Float>, _ n1: SIMD3<Float>, _ q1: SIMD3<Float>, _ o1: SIMD3<Float>, _ s1: Float)
        -> (SIMD3<Float>, SIMD3<Float>) {
        let t0 = cross(n0, q0), t1 = cross(n1, q1)
        let m = middlePoint(p0, n0, p1, n1)
        let a0 = floor4(o0, q0, n0, m, s0, 1 / s0), b0 = floor4(o1, q1, n1, m, s1, 1 / s1)
        var bestCost = Float.greatestFiniteMagnitude
        var bestA = a0, bestB = b0
        for i in 0..<4 {
            let oa = a0 + (q0 * Float(i & 1) + t0 * Float((i & 2) >> 1)) * s0
            for j in 0..<4 {
                let ob = b0 + (q1 * Float(j & 1) + t1 * Float((j & 2) >> 1)) * s1
                let cost = length_squared(oa - ob)
                if cost < bestCost { bestCost = cost; bestA = oa; bestB = ob }
            }
        }
        return (bestA, bestB)
    }

    @inline(__always)
    static func compatPosition4(_ p0: SIMD3<Float>, _ n0: SIMD3<Float>, _ q0: SIMD3<Float>, _ o0: SIMD3<Float>,
                                _ p1: SIMD3<Float>, _ n1: SIMD3<Float>, _ q1: SIMD3<Float>, _ o1: SIMD3<Float>,
                                _ scale: Float, _ inv: Float) -> (SIMD3<Float>, SIMD3<Float>) {
        let t0 = cross(n0, q0), t1 = cross(n1, q1)
        let m = middlePoint(p0, n0, p1, n1)
        let a0 = floor4(o0, q0, n0, m, scale, inv), b0 = floor4(o1, q1, n1, m, scale, inv)
        var bestCost = Float.greatestFiniteMagnitude
        var bestA = a0, bestB = b0
        for i in 0..<4 {
            let oa = a0 + (q0 * Float(i & 1) + t0 * Float((i & 2) >> 1)) * scale
            for j in 0..<4 {
                let ob = b0 + (q1 * Float(j & 1) + t1 * Float((j & 2) >> 1)) * scale
                let cost = length_squared(oa - ob)
                if cost < bestCost { bestCost = cost; bestA = oa; bestB = ob }
            }
        }
        return (bestA, bestB)
    }
}

public enum PositionField {
    /// Directions for every level: [0] = `directions`, coarser levels restricted from their children.
    public static func restrict(_ h: FieldHierarchy, directions: [Float]) -> [[Float]] {
        var out = [[Float]]()
        out.reserveCapacity(h.levels.count)
        out.append(directions)
        for li in 1..<max(h.levels.count, 1) {
            let C = h.levels[li]
            let prev = out[li - 1]
            var q = [Float](repeating: 0, count: C.count * 3)
            prev.withUnsafeBufferPointer { qp in
                for c in 0..<C.count {
                    let n = SIMD3<Float>(C.normals[c * 3], C.normals[c * 3 + 1], C.normals[c * 3 + 2])
                    let f0 = Int(C.toFine[c * 2]), f1 = Int(C.toFine[c * 2 + 1])
                    var v = RoSy.load(qp.baseAddress!, f0)
                    if f1 >= 0 {
                        let (a, b) = RoSy.compat4(v, n, RoSy.load(qp.baseAddress!, f1), n)
                        v = a + b
                    }
                    let u = RoSy.tangent(v, n) ?? RoSy.fallbackTangent(n)
                    q[c * 3] = u.x; q[c * 3 + 1] = u.y; q[c * 3 + 2] = u.z
                }
            }
            out.append(q)
        }
        return out
    }

    public static func solve(_ h: FieldHierarchy, directions: [Float], scale: Float,
                             options: PositionOptions = .init()) -> (origins: [Float], report: PositionReport) {
        solve(h, directions: directions, scale: scale, options: options, parallelThreshold: 4096)
    }

    /// `parallelThreshold`: colours with more vertices than this are split over threads (Int.max = serial; same result).
    static func solve(_ h: FieldHierarchy, directions: [Float], scale: Float, options: PositionOptions,
                      parallelThreshold: Int) -> (origins: [Float], report: PositionReport) {
        let t0 = Date()
        var report = PositionReport()
        let last = h.levels.count - 1
        let dirs = restrict(h, directions: directions)
        let inv = 1 / scale
        // relative spacing per level: level 0 = options.sizes, coarser = mean of the children
        var levelSizes = [[Float]]()
        if let s0 = options.sizes, s0.count == h.levels[0].count {
            levelSizes.append(s0)
            for li in 1..<max(h.levels.count, 1) {
                let C = h.levels[li], prev = levelSizes[li - 1]
                var sz = [Float](repeating: 1, count: C.count)
                for c in 0..<C.count {
                    let f0 = Int(C.toFine[c * 2]), f1 = Int(C.toFine[c * 2 + 1])
                    sz[c] = f1 >= 0 ? 0.5 * (prev[f0] + prev[f1]) : prev[f0]
                }
                levelSizes.append(sz)
            }
        }
        var o = h.levels[last].positions
        for li in stride(from: last, through: 0, by: -1) {
            let L = h.levels[li]
            if li < last {
                var f = [Float](repeating: 0, count: L.count * 3)
                for v in 0..<L.count {
                    let c = Int(L.toCoarse[v])
                    var ov = SIMD3<Float>(o[c * 3], o[c * 3 + 1], o[c * 3 + 2])
                    let n = SIMD3<Float>(L.normals[v * 3], L.normals[v * 3 + 1], L.normals[v * 3 + 2])
                    let p = SIMD3<Float>(L.positions[v * 3], L.positions[v * 3 + 1], L.positions[v * 3 + 2])
                    ov -= n * dot(n, ov - p)
                    f[v * 3] = ov.x; f[v * 3 + 1] = ov.y; f[v * 3 + 2] = ov.z
                }
                o = f
            }
            var lineN = [Float](), lineD = [Float]()
            if options.mirrorPlane != nil || options.guides != nil {
                lineN = [Float](repeating: 0, count: L.count * 3); lineD = [Float](repeating: 0, count: L.count)
                var count = 0
                if let plane = options.mirrorPlane {
                    let seam = seamMask(L, plane: plane, tolerance: 0.05 * scale)
                    for v in 0..<L.count where seam[v] != 0 {
                        lineN[v * 3] = plane.x; lineN[v * 3 + 1] = plane.y; lineN[v * 3 + 2] = plane.z; lineD[v] = plane.w
                        count += 1
                    }
                }
                if let g = options.guides, !g.isEmpty {
                    let tol = min(options.guideTolerance * meanEdge(L), g.cell)
                    count += g.lineConstraints(positions: L.positions, normals: L.normals, tolerance: tol,
                                               lineNormal: &lineN, lineOffset: &lineD)
                }
                if li == 0 { report.lineVertices = count }
                if count == 0 { lineN = []; lineD = [] }
            }
            smooth(L, dirs[li], &o, scale: scale, inv: inv, iterations: options.iterations, parallelThreshold: parallelThreshold,
                   lineN: lineN, lineD: lineD, sizes: levelSizes.isEmpty ? [] : levelSizes[li])
        }
        report.meanMisfit = meanMisfit(h.levels[0], dirs[0], o, scale: scale, inv: inv)
        report.seconds = Date().timeIntervalSince(t0)
        return (o, report)
    }

    /// Mean length of the level's edges.
    static func meanEdge(_ L: FieldLevel) -> Float {
        var sum = 0.0
        var n = 0
        for i in 0..<L.count {
            let p = SIMD3<Float>(L.positions[i * 3], L.positions[i * 3 + 1], L.positions[i * 3 + 2])
            for k in Int(L.adjStart[i])..<Int(L.adjStart[i + 1]) {
                let j = Int(L.adj[k])
                if j <= i { continue }
                sum += Double(distance(p, SIMD3(L.positions[j * 3], L.positions[j * 3 + 1], L.positions[j * 3 + 2])))
                n += 1
            }
        }
        return n > 0 ? Float(sum / Double(n)) : 0
    }

    /// 1 for constrained (boundary) vertices within `tolerance` of the plane.
    static func seamMask(_ L: FieldLevel, plane: SIMD4<Float>, tolerance: Float) -> [UInt8] {
        let pn = SIMD3<Float>(plane.x, plane.y, plane.z)
        var m = [UInt8](repeating: 0, count: L.count)
        for v in 0..<L.count {
            let c = SIMD3<Float>(L.constraint[v * 3], L.constraint[v * 3 + 1], L.constraint[v * 3 + 2])
            if c == .zero { continue }
            let p = SIMD3<Float>(L.positions[v * 3], L.positions[v * 3 + 1], L.positions[v * 3 + 2])
            if abs(dot(pn, p) - plane.w) <= tolerance { m[v] = 1 }
        }
        return m
    }

    private static func meanMisfit(_ L: FieldLevel, _ q: [Float], _ o: [Float], scale: Float, inv: Float) -> Float {
        var sum = 0.0
        var edges = 0
        L.positions.withUnsafeBufferPointer { pp in
            L.normals.withUnsafeBufferPointer { np in
                q.withUnsafeBufferPointer { qp in
                    o.withUnsafeBufferPointer { op in
                        for i in 0..<L.count {
                            let pi = RoSy.load(pp.baseAddress!, i), ni = RoSy.load(np.baseAddress!, i)
                            let qi = RoSy.load(qp.baseAddress!, i), oi = RoSy.load(op.baseAddress!, i)
                            for k in Int(L.adjStart[i])..<Int(L.adjStart[i + 1]) {
                                let j = Int(L.adj[k])
                                if j <= i { continue }
                                let (a, b) = PoSy.compatPosition4(pi, ni, qi, oi,
                                                                  RoSy.load(pp.baseAddress!, j), RoSy.load(np.baseAddress!, j),
                                                                  RoSy.load(qp.baseAddress!, j), RoSy.load(op.baseAddress!, j), scale, inv)
                                sum += Double(length(a - b) * inv)
                                edges += 1
                            }
                        }
                    }
                }
            }
        }
        return edges > 0 ? Float(sum / Double(edges)) : 0
    }

    private struct Smoother: @unchecked Sendable {
        let o: UnsafeMutablePointer<Float>
        let p: UnsafePointer<Float>
        let n: UnsafePointer<Float>
        let q: UnsafePointer<Float>
        let adjStart: UnsafePointer<Int32>
        let adj: UnsafePointer<Int32>
        let weight: UnsafePointer<Float>
        let order: UnsafePointer<Int32>
        let lineN: UnsafePointer<Float>?     // 3 per vertex: unit tangent across a lattice line to keep (zero = free)
        let lineD: UnsafePointer<Float>?     // per vertex: that line's offset along lineN
        let size: UnsafePointer<Float>?      // per vertex relative spacing (nil = even)
        let scale: Float
        let inv: Float

        /// Updates the vertices order[from ..< to]; they are all of one colour.
        func run(_ from: Int, _ to: Int) {
            for idx in from..<to {
                let i = Int(order[idx])
                let pi = RoSy.load(p, i), ni = RoSy.load(n, i), qi = RoSy.load(q, i)
                var cur = RoSy.load(UnsafePointer(o), i)
                var wsum: Float = 0
                let si = size.map { scale * $0[i] } ?? scale
                for k in Int(adjStart[i])..<Int(adjStart[i + 1]) {
                    let j = Int(adj[k]), w = weight[k]
                    let (a, b): (SIMD3<Float>, SIMD3<Float>)
                    if let size {
                        (a, b) = PoSy.compatPosition4(pi, ni, qi, cur, si, RoSy.load(p, j), RoSy.load(n, j), RoSy.load(q, j),
                                                      RoSy.load(UnsafePointer(o), j), scale * size[j])
                    } else {
                        (a, b) = PoSy.compatPosition4(pi, ni, qi, cur, RoSy.load(p, j), RoSy.load(n, j), RoSy.load(q, j),
                                                      RoSy.load(UnsafePointer(o), j), scale, inv)
                    }
                    cur = a * wsum + b * w
                    wsum += w
                    if wsum > 1e-20 { cur /= wsum }
                    cur -= ni * dot(ni, cur - pi)
                }
                if wsum > 0 {
                    var r = PoSy.round4(cur, qi, ni, pi, si, 1 / si)
                    if let lineN, let lineD, lineN[i * 3] != 0 || lineN[i * 3 + 1] != 0 || lineN[i * 3 + 2] != 0 {
                        // slide the origin along the lattice direction that crosses the line until a lattice line
                        // lies on it (mirror seam: the plane; guide: the curve)
                        let pn = RoSy.load(lineN, i)
                        let t2 = cross(ni, qi)
                        let t = abs(dot(pn, qi)) > abs(dot(pn, t2)) ? qi : t2
                        let c = dot(pn, t)
                        if abs(c) > 0.5 { r -= t * ((dot(pn, r) - lineD[i]) / c) }
                    }
                    o[i * 3] = r.x; o[i * 3 + 1] = r.y; o[i * 3 + 2] = r.z
                }
            }
        }
    }

    private static func smooth(_ L: FieldLevel, _ q: [Float], _ o: inout [Float], scale: Float, inv: Float,
                               iterations: Int, parallelThreshold: Int, lineN: [Float], lineD: [Float], sizes: [Float]) {
        let chunk = 2048
        o.withUnsafeMutableBufferPointer { op in
            q.withUnsafeBufferPointer { qp in
                L.positions.withUnsafeBufferPointer { pp in
                    L.normals.withUnsafeBufferPointer { np in
                        L.adjStart.withUnsafeBufferPointer { sp in
                            L.adj.withUnsafeBufferPointer { ap in
                                L.adjWeight.withUnsafeBufferPointer { wp in
                                    L.colorOrder.withUnsafeBufferPointer { cp in
                                        guard let ob = op.baseAddress, let qb = qp.baseAddress, let pb = pp.baseAddress,
                                              let nb = np.baseAddress, let sb = sp.baseAddress, let ab = ap.baseAddress,
                                              let wb = wp.baseAddress, let cb = cp.baseAddress else { return }
                                        lineN.withUnsafeBufferPointer { lnp in
                                        lineD.withUnsafeBufferPointer { ldp in
                                        sizes.withUnsafeBufferPointer { szp in
                                        let s = Smoother(o: ob, p: pb, n: nb, q: qb, adjStart: sb, adj: ab, weight: wb, order: cb,
                                                         lineN: lnp.isEmpty ? nil : lnp.baseAddress,
                                                         lineD: ldp.isEmpty ? nil : ldp.baseAddress,
                                                         size: szp.isEmpty ? nil : szp.baseAddress, scale: scale, inv: inv)
                                        let colors = L.colorStart.count - 1
                                        for _ in 0..<max(iterations, 0) {
                                            for c in 0..<colors {
                                                let lo = Int(L.colorStart[c]), hi = Int(L.colorStart[c + 1])
                                                if hi - lo > parallelThreshold {
                                                    let chunks = (hi - lo + chunk - 1) / chunk
                                                    DispatchQueue.concurrentPerform(iterations: chunks) { ci in
                                                        s.run(lo + ci * chunk, min(hi, lo + (ci + 1) * chunk))
                                                    }
                                                } else {
                                                    s.run(lo, hi)
                                                }
                                            }
                                        }
                                        }
                                        }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}
