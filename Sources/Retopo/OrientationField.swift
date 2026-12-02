import Foundation
import simd

/// A 4-RoSy orientation field on the vertices of a triangle mesh (Instant Meshes style): one unit tangent per vertex,
/// meaning the four directions at 90 degrees. `solve` compacts the mesh first when it has removed triangles or unused
/// vertices, so `directions` and `singularity` index the compacted mesh.
public struct OrientationField: Sendable, Equatable {
    public var directions: [Float]   // 3 per level-0 vertex, unit tangent
    public var singularity: [Int8]   // per triangle of the mesh: 0, 1 (index +1) or 3 (index -1)

    public static func solve(_ mesh: TriMesh, options: FieldOptions = .init()) -> (field: OrientationField, report: FieldReport) {
        let t0 = Date()
        var m = mesh
        if m.liveTriangleCount != m.triangleSlots || m.vertexCorner.contains(-1) { m = m.compacted() }
        let h = FieldHierarchy.build(m, options: options)
        let t1 = Date()
        var (field, report) = solve(h, mesh: m, options: options)
        report.hierarchySeconds = t1.timeIntervalSince(t0)
        report.seconds = Date().timeIntervalSince(t0)
        return (field, report)
    }

    /// The solve on a prebuilt hierarchy. `mesh` must be compact (no removed triangles or unused vertices) and the one `h`
    /// was built from. `hierarchySeconds` stays 0 here; `seconds` covers this call only.
    public static func solve(_ h: FieldHierarchy, mesh m: TriMesh, options: FieldOptions = .init()) -> (field: OrientationField, report: FieldReport) {
        let t1 = Date()
        var report = FieldReport()
        let top = h.levels[h.levels.count - 1]
        let initial = initialDirections(top, seed: options.seed)
        var directions: [Float]? = nil
        if options.useGPU, let d = FieldGPU.solve(h, initial: initial, options: options) {
            directions = d; report.gpu = true
        }
        let q = directions ?? solveCPU(h, initial: initial, options: options)
        let base = h.levels[0]
        let sing = singularities(m, normals: base.normals, directions: q)
        let t2 = Date()

        report.vertices = base.count
        report.levels = h.levels.count
        report.colors = base.colorStart.count - 1
        report.featureEdges = h.featureEdges
        report.boundaryEdges = h.boundaryEdges
        report.constrainedVertices = h.constrainedVertices
        report.featureVertices = h.featureVertices
        if !h.featureVertexIDs.isEmpty {
            var sum: Float = 0
            for v32 in h.featureVertexIDs {
                let v = Int(v32)
                let g = SIMD3<Float>(base.guide[v * 3], base.guide[v * 3 + 1], base.guide[v * 3 + 2])
                let d = SIMD3<Float>(q[v * 3], q[v * 3 + 1], q[v * 3 + 2])
                let n = SIMD3<Float>(base.normals[v * 3], base.normals[v * 3 + 1], base.normals[v * 3 + 2])
                let c = max(abs(dot(g, d)), abs(dot(g, cross(n, d))))
                sum += acos(min(1, c)) * 180 / .pi
            }
            report.featureDeviation = sum / Float(h.featureVertexIDs.count)
        }
        for s in sing { if s == 1 { report.positiveSingularities += 1 } else if s == 3 { report.negativeSingularities += 1 } }
        for w in base.guideWeight where w >= 0.02 { report.guidedVertices += 1 }
        report.meanEdgeAngle = meanEdgeAngle(base, q)
        report.solveSeconds = t2.timeIntervalSince(t1)
        report.seconds = Date().timeIntervalSince(t1)
        return (OrientationField(directions: q, singularity: sing), report)
    }

    /// Mean over unique level-0 edges of the angle (degrees) between the matched directions of the endpoints.
    private static func meanEdgeAngle(_ L: FieldLevel, _ q: [Float]) -> Float {
        var sum = 0.0
        var edges = 0
        L.normals.withUnsafeBufferPointer { nrm in
            q.withUnsafeBufferPointer { qp in
                for i in 0..<L.count {
                    let qi = RoSy.load(qp.baseAddress!, i), ni = RoSy.load(nrm.baseAddress!, i)
                    for k in Int(L.adjStart[i])..<Int(L.adjStart[i + 1]) {
                        let j = Int(L.adj[k])
                        if j <= i { continue }
                        let (a, b) = RoSy.compat4(qi, ni, RoSy.load(qp.baseAddress!, j), RoSy.load(nrm.baseAddress!, j))
                        sum += Double(acos(min(1, abs(dot(a, b))))) * 180 / .pi
                        edges += 1
                    }
                }
            }
        }
        return edges > 0 ? Float(sum / Double(edges)) : 0
    }

    // MARK: initial directions

    @inline(__always)
    private static func splitMix(_ s: inout UInt64) -> UInt64 {
        s &+= 0x9E37_79B9_7F4A_7C15
        var z = s
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// Seeded unit tangents for the coarsest level (constrained vertices get their constraint).
    public static func initialDirections(_ level: FieldLevel, seed: UInt64) -> [Float] {
        var out = [Float](repeating: 0, count: level.count * 3)
        for v in 0..<level.count {
            let c = SIMD3<Float>(level.constraint[v * 3], level.constraint[v * 3 + 1], level.constraint[v * 3 + 2])
            var q: SIMD3<Float>
            if c != .zero {
                q = c
            } else if level.guideWeight[v] >= 0.02 {
                q = SIMD3(level.guide[v * 3], level.guide[v * 3 + 1], level.guide[v * 3 + 2])
            } else {
                var s = seed &+ UInt64(v) &* 0x9E37_79B9_7F4A_7C15
                var r = SIMD3<Float>(repeating: 0)
                for d in 0..<3 { r[d] = Float(splitMix(&s) >> 40) / Float(1 << 24) * 2 - 1 }
                let n = SIMD3<Float>(level.normals[v * 3], level.normals[v * 3 + 1], level.normals[v * 3 + 2])
                q = RoSy.tangent(r, n) ?? RoSy.fallbackTangent(n)
            }
            out[v * 3] = q.x; out[v * 3 + 1] = q.y; out[v * 3 + 2] = q.z
        }
        return out
    }

    // MARK: solve

    /// The level-by-level solve on the CPU from `initial` (3 per coarsest vertex). Returns level-0 directions.
    public static func solveCPU(_ h: FieldHierarchy, initial: [Float], options: FieldOptions) -> [Float] {
        solveCPU(h, initial: initial, options: options, parallelThreshold: 4096)
    }

    /// `parallelThreshold`: colours with more vertices than this are split over threads (Int.max = serial; same result).
    static func solveCPU(_ h: FieldHierarchy, initial: [Float], options: FieldOptions, parallelThreshold: Int) -> [Float] {
        let last = h.levels.count - 1
        var q = initial
        for li in stride(from: last, through: 0, by: -1) {
            let L = h.levels[li]
            if li < last {
                var f = [Float](repeating: 0, count: L.count * 3)
                for v in 0..<L.count {
                    let c = Int(L.toCoarse[v])
                    let n = SIMD3<Float>(L.normals[v * 3], L.normals[v * 3 + 1], L.normals[v * 3 + 2])
                    let u = RoSy.tangent(SIMD3(q[c * 3], q[c * 3 + 1], q[c * 3 + 2]), n) ?? RoSy.fallbackTangent(n)
                    f[v * 3] = u.x; f[v * 3 + 1] = u.y; f[v * 3 + 2] = u.z
                }
                q = f
            }
            for v in 0..<L.count where L.constraint[v * 3] != 0 || L.constraint[v * 3 + 1] != 0 || L.constraint[v * 3 + 2] != 0 {
                q[v * 3] = L.constraint[v * 3]; q[v * 3 + 1] = L.constraint[v * 3 + 1]; q[v * 3 + 2] = L.constraint[v * 3 + 2]
            }
            // guideWeight already holds the absolute pull (curvatureWeight × confidence, or featureWeight), so the scale is 1.
            smooth(L, &q, iterations: options.iterations, lambda: 1, parallelThreshold: parallelThreshold)
        }
        return q
    }

    private struct Smoother: @unchecked Sendable {
        let q: UnsafeMutablePointer<Float>
        let n: UnsafePointer<Float>
        let adjStart: UnsafePointer<Int32>
        let adj: UnsafePointer<Int32>
        let weight: UnsafePointer<Float>
        let constraint: UnsafePointer<Float>
        let order: UnsafePointer<Int32>
        let guide: UnsafePointer<Float>
        let guideWeight: UnsafePointer<Float>
        let lambda: Float

        /// Updates the vertices order[from ..< to]; they are all of one colour.
        func run(_ from: Int, _ to: Int) {
            for idx in from..<to {
                let i = Int(order[idx])
                if constraint[i * 3] != 0 || constraint[i * 3 + 1] != 0 || constraint[i * 3 + 2] != 0 { continue }
                var cur = RoSy.load(UnsafePointer(q), i)
                let ni = RoSy.load(n, i)
                var wsum: Float = 0
                for k in Int(adjStart[i])..<Int(adjStart[i + 1]) {
                    let j = Int(adj[k]), w = weight[k]
                    let (a, b) = RoSy.compat4(cur, ni, RoSy.load(UnsafePointer(q), j), RoSy.load(n, j))
                    var t = a * wsum + b * w
                    wsum += w
                    t -= ni * dot(ni, t)
                    let l = length(t)
                    if l >= 1e-20 { cur = t / l }
                }
                let gw = guideWeight[i]
                if lambda > 0 && gw > 0 {
                    let (a, b) = RoSy.compat4(cur, ni, RoSy.load(guide, i), ni)
                    var t = a * wsum + b * (lambda * gw * wsum)
                    t -= ni * dot(ni, t)
                    let l = length(t)
                    if l >= 1e-20 { cur = t / l }
                }
                q[i * 3] = cur.x; q[i * 3 + 1] = cur.y; q[i * 3 + 2] = cur.z
            }
        }
    }

    private static func smooth(_ L: FieldLevel, _ q: inout [Float], iterations: Int, lambda: Float, parallelThreshold: Int) {
        let chunk = 2048
        q.withUnsafeMutableBufferPointer { qp in
            L.normals.withUnsafeBufferPointer { np in
                L.adjStart.withUnsafeBufferPointer { sp in
                    L.adj.withUnsafeBufferPointer { ap in
                        L.adjWeight.withUnsafeBufferPointer { wp in
                            L.constraint.withUnsafeBufferPointer { cp in
                                L.colorOrder.withUnsafeBufferPointer { op in
                                  L.guide.withUnsafeBufferPointer { gp in
                                   L.guideWeight.withUnsafeBufferPointer { gwp in
                                    guard let qb = qp.baseAddress, let nb = np.baseAddress, let sb = sp.baseAddress,
                                          let ab = ap.baseAddress, let wb = wp.baseAddress, let cb = cp.baseAddress,
                                          let ob = op.baseAddress, let gb = gp.baseAddress, let gwb = gwp.baseAddress else { return }
                                    let s = Smoother(q: qb, n: nb, adjStart: sb, adj: ab, weight: wb, constraint: cb, order: ob,
                                                  guide: gb, guideWeight: gwb, lambda: lambda)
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

    // MARK: singularities

    /// Per triangle 0/1/3: the summed matching index around the triangle modulo 4 (1 = +1, 3 = -1).
    public static func singularities(_ mesh: TriMesh, normals: [Float], directions: [Float]) -> [Int8] {
        let nt = mesh.triangleSlots
        var out = [Int8](repeating: 0, count: nt)
        normals.withUnsafeBufferPointer { np in
            directions.withUnsafeBufferPointer { qp in
                for t in 0..<nt {
                    let v0 = Int(mesh.tris[t * 3])
                    if v0 < 0 { continue }
                    let v1 = Int(mesh.tris[t * 3 + 1]), v2 = Int(mesh.tris[t * 3 + 2])
                    var idx = 0
                    let (i0, j0) = RoSy.compatIndex4(RoSy.load(qp.baseAddress!, v0), RoSy.load(np.baseAddress!, v0),
                                                     RoSy.load(qp.baseAddress!, v1), RoSy.load(np.baseAddress!, v1))
                    let (i1, j1) = RoSy.compatIndex4(RoSy.load(qp.baseAddress!, v1), RoSy.load(np.baseAddress!, v1),
                                                     RoSy.load(qp.baseAddress!, v2), RoSy.load(np.baseAddress!, v2))
                    let (i2, j2) = RoSy.compatIndex4(RoSy.load(qp.baseAddress!, v2), RoSy.load(np.baseAddress!, v2),
                                                     RoSy.load(qp.baseAddress!, v0), RoSy.load(np.baseAddress!, v0))
                    idx = (j0 - i0) + (j1 - i1) + (j2 - i2)
                    idx = ((idx % 4) + 4) % 4
                    if idx == 1 || idx == 3 { out[t] = Int8(idx) }
                }
            }
        }
        return out
    }
}
