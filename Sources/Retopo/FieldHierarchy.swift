import Foundation
import simd

public struct FieldOptions: Sendable, Equatable {
    public var iterations = 10          // Gauss-Seidel sweeps per level
    public var sharpAngle: Float = 40   // degrees; an interior edge whose two face normals differ by more is a feature. 0 = none
    public var minFeatureEdges = 4      // connected groups of sharp edges with fewer edges are ignored (noise)
    public var alignBoundaries = true   // open (boundary) edges are features
    public var coarsestVertices = 32    // stop coarsening at or below this many vertices
    public var useGPU = true            // try FieldGPU first; CPU when it returns nil
    public var seed: UInt64 = 1         // initial directions on the coarsest level
    public var curvatureWeight: Float = 0.2   // pull toward the principal curvature direction, times its confidence (0 = off, plain Instant Meshes)
    /// Pull toward sharp-edge directions, relative to all neighbours together (1 = as strong as them). Sharp edges are a soft
    /// guide, not a hard constraint: on resampled meshes creases zigzag, and hard constraints there leave pole pairs
    /// (bench 2026-12-02). Open boundaries are always hard constraints. 0 = ignore sharp edges.
    public var featureWeight: Float = 1
    public var curvatureScale: Float = 4      // guide weight = min(1, anisotropy * curvatureScale * mean edge length)
    public var curvatureSmoothing = 2         // Jacobi rounds on the curvature tensors
    public init() {}
}

public struct FieldReport: Sendable, Codable, Equatable {
    public var vertices = 0, levels = 0, colors = 0          // colors = colour count on level 0
    public var featureEdges = 0, boundaryEdges = 0, constrainedVertices = 0   // level 0, after filtering; constrained = hard (boundary)
    public var featureVertices = 0                           // level-0 vertices guided by a sharp edge
    public var featureDeviation: Float = 0                   // degrees: mean angle at those vertices between the field and the edge (mod 90)
    public var positiveSingularities = 0                     // triangles with index +1 (valence-3 pole in quads)
    public var negativeSingularities = 0                     // index -1 (valence 5)
    public var meanEdgeAngle: Float = 0                      // degrees: mean over edges of the angle between the matched directions
    public var guidedVertices = 0                            // level-0 vertices with guideWeight >= 0.02
    public var gpu = false
    public var hierarchySeconds = 0.0, solveSeconds = 0.0, seconds = 0.0
    public init() {}
}

/// One level of the field hierarchy, struct of arrays. Level 0 = the input mesh's vertices.
public struct FieldLevel: Sendable, Equatable {
    public var count: Int
    public var positions: [Float]   // 3 per vertex
    public var normals: [Float]     // 3 per vertex, unit
    public var areas: [Float]       // 1 per vertex
    public var adjStart: [Int32]    // count + 1 (CSR)
    public var adj: [Int32]         // neighbour ids; no self, no duplicates, ascending per vertex
    public var adjWeight: [Float]   // same length as adj
    public var constraint: [Float]  // 3 per vertex: unit tangent = locked direction, all zero = free
    public var guide: [Float]       // 3 per vertex: unit tangent of the principal curvature direction, zero when weight 0
    public var guideWeight: [Float] // 1 per vertex: absolute pull, relative to the neighbours' total weight (curvatureWeight × confidence, or featureWeight)
    public var colorOrder: [Int32]  // all vertices, grouped by colour (ascending id inside a colour)
    public var colorStart: [Int32]  // colours + 1
    public var toCoarse: [Int32]    // per vertex: its vertex on level+1; empty on the coarsest level
    public var toFine: [Int32]      // 2 per vertex: its children on level-1 (second = -1 when single); empty on level 0
}

/// 4-RoSy helpers (Instant Meshes, extrinsic).
enum RoSy {
    /// The best-matching representatives of two 4-fold directions: (a from q0, b from q1 signed to point with a).
    @inline(__always)
    static func compat4(_ q0: SIMD3<Float>, _ n0: SIMD3<Float>,
                        _ q1: SIMD3<Float>, _ n1: SIMD3<Float>) -> (SIMD3<Float>, SIMD3<Float>) {
        let a1 = cross(n0, q0), b1 = cross(n1, q1)
        var best = abs(dot(q0, q1))
        var a = q0, b = q1
        var d = dot(q0, q1)
        let d01 = dot(q0, b1)
        if abs(d01) > best { best = abs(d01); a = q0; b = b1; d = d01 }
        let d10 = dot(a1, q1)
        if abs(d10) > best { best = abs(d10); a = a1; b = q1; d = d10 }
        let d11 = dot(a1, b1)
        if abs(d11) > best { a = a1; b = b1; d = d11 }
        return (a, d < 0 ? -b : b)
    }

    /// Like compat4 but returns the indices (i, j) of the matched representatives, j += 2 when they point apart.
    @inline(__always)
    static func compatIndex4(_ q0: SIMD3<Float>, _ n0: SIMD3<Float>,
                             _ q1: SIMD3<Float>, _ n1: SIMD3<Float>) -> (Int, Int) {
        let a1 = cross(n0, q0), b1 = cross(n1, q1)
        var best = abs(dot(q0, q1))
        var i = 0, j = 0
        var d = dot(q0, q1)
        let d01 = dot(q0, b1)
        if abs(d01) > best { best = abs(d01); i = 0; j = 1; d = d01 }
        let d10 = dot(a1, q1)
        if abs(d10) > best { best = abs(d10); i = 1; j = 0; d = d10 }
        let d11 = dot(a1, b1)
        if abs(d11) > best { i = 1; j = 1; d = d11 }
        if d < 0 { j += 2 }
        return (i, j)
    }

    /// The axis-aligned tangent used when a projection degenerates.
    @inline(__always)
    static func fallbackTangent(_ n: SIMD3<Float>) -> SIMD3<Float> {
        let ax = abs(n.x), ay = abs(n.y), az = abs(n.z)
        var axis = SIMD3<Float>(1, 0, 0)
        if ay < ax && ay <= az { axis = SIMD3(0, 1, 0) }
        if az < ax && az < ay { axis = SIMD3(0, 0, 1) }
        let c = cross(n, axis)
        let l = length(c)
        return l > 1e-20 ? c / l : SIMD3(1, 0, 0)
    }

    /// v projected onto the tangent plane of n, normalised; nil when it is shorter than `eps` before normalising.
    @inline(__always)
    static func tangent(_ v: SIMD3<Float>, _ n: SIMD3<Float>, eps: Float = 1e-6) -> SIMD3<Float>? {
        let t = v - n * dot(n, v)
        let l = length(t)
        return l < eps ? nil : t / l
    }

    @inline(__always)
    static func load(_ a: UnsafePointer<Float>, _ i: Int) -> SIMD3<Float> {
        SIMD3(a[i * 3], a[i * 3 + 1], a[i * 3 + 2])
    }
}

public struct FieldHierarchy: Sendable {
    public var levels: [FieldLevel]       // [0] = input, last = coarsest
    public var featureEdges = 0, boundaryEdges = 0, constrainedVertices = 0, featureVertices = 0   // level 0
    public var featureVertexIDs: [Int32] = []   // level-0 vertices guided by a sharp edge (cold: for the report)
    public var guidedVertices = 0               // level-0 vertices steered by guide curves

    static let maxLevels = 32

    /// Guide curves steering the field on level 0 (before coarsening, so coarse levels inherit them).
    public struct Guides: Sendable {
        public var lines: GuideLines
        public var hardRadius: Float    // lock the direction this close
        public var band: Float          // soft pull out to here
        public var weight: Float
        public init(lines: GuideLines, hardRadius: Float, band: Float, weight: Float) {
            self.lines = lines; self.hardRadius = hardRadius; self.band = band; self.weight = weight
        }
    }

    public static func build(_ mesh: TriMesh, options: FieldOptions = .init(), guides: Guides? = nil) -> FieldHierarchy {
        var m = mesh
        if m.liveTriangleCount != m.triangleSlots || m.vertexCorner.contains(-1) { m = m.compacted() }
        var base = baseLevel(m, options: options)
        var guided = 0
        if let guides, !guides.lines.isEmpty {
            var L = base.level
            guided = guides.lines.fieldTargets(positions: L.positions, normals: L.normals, hardRadius: guides.hardRadius,
                                               band: guides.band, weight: guides.weight, constraint: &L.constraint,
                                               guide: &L.guide, guideWeight: &L.guideWeight)
            base.level = L
        }
        var h = FieldHierarchy(levels: [base.level], featureEdges: base.featureEdges,
                               boundaryEdges: base.boundaryEdges, constrainedVertices: base.constrained,
                               featureVertices: base.featureVertices.count, featureVertexIDs: base.featureVertices,
                               guidedVertices: guided)
        while h.levels[h.levels.count - 1].count > options.coarsestVertices && h.levels.count < maxLevels {
            let top = h.levels.count - 1
            guard let (coarse, toCoarse) = coarsen(h.levels[top]) else { break }
            h.levels[top].toCoarse = toCoarse
            h.levels.append(coarse)
        }
        return h
    }

    // MARK: level 0

    private static func baseLevel(_ mesh: TriMesh, options: FieldOptions)
        -> (level: FieldLevel, featureEdges: Int, boundaryEdges: Int, constrained: Int, featureVertices: [Int32]) {
        let n = mesh.vertexCount, nt = mesh.triangleSlots
        var normals = [Float](repeating: 0, count: n * 3)
        var areas = [Float](repeating: 0, count: n)
        var faceN = [Float](repeating: 0, count: nt * 3)
        mesh.tris.withUnsafeBufferPointer { tris in
            mesh.positions.withUnsafeBufferPointer { pos in
                for t in 0..<nt {
                    let v0 = Int(tris[t * 3]), v1 = Int(tris[t * 3 + 1]), v2 = Int(tris[t * 3 + 2])
                    let p0 = RoSy.load(pos.baseAddress!, v0), p1 = RoSy.load(pos.baseAddress!, v1), p2 = RoSy.load(pos.baseAddress!, v2)
                    let cr = cross(p1 - p0, p2 - p0)
                    let len = length(cr)
                    guard len > 0 else { continue }
                    let fn = cr / len
                    faceN[t * 3] = fn.x; faceN[t * 3 + 1] = fn.y; faceN[t * 3 + 2] = fn.z
                    let a = len * 0.5 / 3
                    areas[v0] += a; areas[v1] += a; areas[v2] += a
                    let a0 = atan2(len, dot(p1 - p0, p2 - p0))
                    let a1 = atan2(len, dot(p2 - p1, p0 - p1))
                    let a2 = atan2(len, dot(p0 - p2, p1 - p2))
                    normals[v0 * 3] += fn.x * a0; normals[v0 * 3 + 1] += fn.y * a0; normals[v0 * 3 + 2] += fn.z * a0
                    normals[v1 * 3] += fn.x * a1; normals[v1 * 3 + 1] += fn.y * a1; normals[v1 * 3 + 2] += fn.z * a1
                    normals[v2 * 3] += fn.x * a2; normals[v2 * 3 + 1] += fn.y * a2; normals[v2 * 3 + 2] += fn.z * a2
                }
            }
        }
        for v in 0..<n {
            let s = SIMD3<Float>(normals[v * 3], normals[v * 3 + 1], normals[v * 3 + 2])
            let l = length(s)
            let u = l > 1e-20 ? s / l : SIMD3<Float>(0, 0, 1)
            normals[v * 3] = u.x; normals[v * 3 + 1] = u.y; normals[v * 3 + 2] = u.z
        }

        // Adjacency: both directions of every edge as sorted keys, then CSR.
        var keys = [UInt64]()
        keys.reserveCapacity(nt * 6)
        for t in 0..<nt {
            for e in 0..<3 {
                let a = UInt64(UInt32(bitPattern: mesh.tris[t * 3 + e]))
                let b = UInt64(UInt32(bitPattern: mesh.tris[t * 3 + (e + 1) % 3]))
                keys.append(a << 32 | b); keys.append(b << 32 | a)
            }
        }
        keys.sort()
        var adjStart = [Int32](repeating: 0, count: n + 1)
        var adj = [Int32]()
        adj.reserveCapacity(keys.count / 2)
        var prev = UInt64.max
        for k in keys where k != prev {
            prev = k
            adjStart[Int(k >> 32) + 1] += 1
            adj.append(Int32(truncatingIfNeeded: k & 0xFFFF_FFFF))
        }
        for v in 0..<n { adjStart[v + 1] += adjStart[v] }
        let adjWeight = [Float](repeating: 1, count: adj.count)

        // Features.
        var sharpA = [Int32](), sharpB = [Int32]()
        var bndA = [Int32](), bndB = [Int32]()
        for c in 0..<mesh.tris.count {
            let a = mesh.tris[Int(TriMesh.next(Int32(c)))], b = mesh.tris[Int(TriMesh.prev(Int32(c)))]
            let o = Int(mesh.opposite[c])
            if o < 0 {
                if options.alignBoundaries { bndA.append(a); bndB.append(b) }
            } else if o > c && options.sharpAngle > 0 {
                let t0 = c / 3, t1 = o / 3
                let n0 = SIMD3<Float>(faceN[t0 * 3], faceN[t0 * 3 + 1], faceN[t0 * 3 + 2])
                let n1 = SIMD3<Float>(faceN[t1 * 3], faceN[t1 * 3 + 1], faceN[t1 * 3 + 2])
                if length_squared(n0) == 0 || length_squared(n1) == 0 { continue }
                let ang = acos(max(-1, min(1, dot(n0, n1)))) * 180 / .pi
                if ang > options.sharpAngle { sharpA.append(a); sharpB.append(b) }
            }
        }
        var parent = [Int32](0..<Int32(n))
        func find(_ x: Int32) -> Int32 {
            var x = x
            while parent[Int(x)] != x { parent[Int(x)] = parent[Int(parent[Int(x)])]; x = parent[Int(x)] }
            return x
        }
        for i in 0..<sharpA.count {
            let ra = find(sharpA[i]), rb = find(sharpB[i])
            if ra != rb { parent[Int(ra)] = rb }
        }
        var compEdges = [Int32](repeating: 0, count: n)
        for i in 0..<sharpA.count { compEdges[Int(find(sharpA[i]))] += 1 }
        var featCount = [Int32](repeating: 0, count: n)
        var feat = [Int32](repeating: -1, count: n * 2)   // first two feature neighbours
        @inline(__always) func addFeature(_ a: Int32, _ b: Int32) {
            let k = Int(featCount[Int(a)])
            if k < 2 { feat[Int(a) * 2 + k] = b }
            featCount[Int(a)] += 1
        }
        var keptSharp = 0
        for i in 0..<sharpA.count where Int(compEdges[Int(find(sharpA[i]))]) >= options.minFeatureEdges {
            addFeature(sharpA[i], sharpB[i]); addFeature(sharpB[i], sharpA[i])
            keptSharp += 1
        }
        var onBoundary = [Bool](repeating: false, count: n)
        for i in 0..<bndA.count {
            addFeature(bndA[i], bndB[i]); addFeature(bndB[i], bndA[i])
            onBoundary[Int(bndA[i])] = true; onBoundary[Int(bndB[i])] = true
        }

        var guide = [Float](), guideWeight = [Float]()
        if options.curvatureWeight > 0 {
            (guide, guideWeight) = curvatureGuide(positions: mesh.positions, normals: normals, adjStart: adjStart, adj: adj,
                                                  smoothing: options.curvatureSmoothing, scale: options.curvatureScale)
            for v in 0..<n { guideWeight[v] *= options.curvatureWeight }
        } else {
            guide = [Float](repeating: 0, count: n * 3); guideWeight = [Float](repeating: 0, count: n)
        }
        var constraint = [Float](repeating: 0, count: n * 3)
        var constrained = 0
        var featureVertices = [Int32]()
        for v in 0..<n {
            let k = featCount[v]
            guard k == 1 || k == 2 else { continue }
            let nv = SIMD3<Float>(normals[v * 3], normals[v * 3 + 1], normals[v * 3 + 2])
            let pv = mesh.position(Int32(v))
            var t = normalize(mesh.position(feat[v * 2]) - pv)
            if k == 2 {
                let e2 = normalize(mesh.position(feat[v * 2 + 1]) - pv)
                let (a, b) = RoSy.compat4(t, nv, e2, nv)
                t = a + b
            }
            guard let u = RoSy.tangent(t, nv) else { continue }
            if onBoundary[v] {
                constraint[v * 3] = u.x; constraint[v * 3 + 1] = u.y; constraint[v * 3 + 2] = u.z
                constrained += 1
            } else if options.featureWeight > 0 {
                guide[v * 3] = u.x; guide[v * 3 + 1] = u.y; guide[v * 3 + 2] = u.z
                guideWeight[v] = options.featureWeight
                featureVertices.append(Int32(v))
            }
        }
        var level = FieldLevel(count: n, positions: mesh.positions, normals: normals, areas: areas,
                               adjStart: adjStart, adj: adj, adjWeight: adjWeight, constraint: constraint,
                               guide: guide, guideWeight: guideWeight, colorOrder: [], colorStart: [], toCoarse: [], toFine: [])
        colorize(&level)
        return (level, keptSharp, bndA.count, constrained, featureVertices)
    }

    // MARK: curvature guide

    /// Principal curvature direction per vertex from a least-squares fit of the normal curvature over the neighbours,
    /// smoothed over the one-ring; weighted by the anisotropy.
    static func curvatureGuide(positions: [Float], normals: [Float], adjStart: [Int32], adj: [Int32],
                               smoothing: Int, scale: Float) -> (guide: [Float], weight: [Float]) {
        let n = normals.count / 3
        var guide = [Float](repeating: 0, count: n * 3)
        var weight = [Float](repeating: 0, count: n)
        var tensor = [Float](repeating: 0, count: n * 6)    // xx xy xz yy yz zz
        var basis1 = [Float](repeating: 0, count: n * 3)
        var edgeSum = 0.0
        var edgeCount = 0
        positions.withUnsafeBufferPointer { pp in
            normals.withUnsafeBufferPointer { np in
                let P = pp.baseAddress!, N = np.baseAddress!
                for i in 0..<n {
                    let pi = RoSy.load(P, i), ni = RoSy.load(N, i)
                    let lo = Int(adjStart[i]), hi = Int(adjStart[i + 1])
                    guard hi > lo else { continue }
                    let pj0 = RoSy.load(P, Int(adj[lo]))
                    let e1 = RoSy.tangent(pj0 - pi, ni) ?? RoSy.fallbackTangent(ni)
                    let e2 = cross(ni, e1)
                    basis1[i * 3] = e1.x; basis1[i * 3 + 1] = e1.y; basis1[i * 3 + 2] = e1.z
                    var s00: Float = 0, s01: Float = 0, s02: Float = 0, s11: Float = 0, s12: Float = 0, s22: Float = 0
                    var r0: Float = 0, r1: Float = 0, r2: Float = 0
                    var used = 0
                    for k in lo..<hi {
                        let j = Int(adj[k])
                        let pj = RoSy.load(P, j)
                        let e = pj - pi
                        let ee = dot(e, e)
                        if j > i { edgeSum += Double(ee.squareRoot()); edgeCount += 1 }
                        guard ee > 0, let t = RoSy.tangent(e, ni) else { continue }
                        let kappa = 2 * dot(ni, pi - pj) / ee
                        let u = dot(t, e1), v = dot(t, e2)
                        let x0 = u * u, x1 = 2 * u * v, x2 = v * v
                        s00 += x0 * x0; s01 += x0 * x1; s02 += x0 * x2
                        s11 += x1 * x1; s12 += x1 * x2; s22 += x2 * x2
                        r0 += x0 * kappa; r1 += x1 * kappa; r2 += x2 * kappa
                        used += 1
                    }
                    guard used >= 3 else { continue }
                    let det = s00 * (s11 * s22 - s12 * s12) - s01 * (s01 * s22 - s12 * s02) + s02 * (s01 * s12 - s11 * s02)
                    let tr = (s00 + s11 + s22) / 3
                    if det == 0 || abs(det) < 1e-12 * tr * tr * tr { continue }
                    // Cramer's rule on the symmetric normal equations.
                    let da = r0 * (s11 * s22 - s12 * s12) - s01 * (r1 * s22 - s12 * r2) + s02 * (r1 * s12 - s11 * r2)
                    let db = s00 * (r1 * s22 - s12 * r2) - r0 * (s01 * s22 - s12 * s02) + s02 * (s01 * r2 - r1 * s02)
                    let dc = s00 * (s11 * r2 - r1 * s12) - s01 * (s01 * r2 - r1 * s02) + r0 * (s01 * s12 - s11 * s02)
                    let a = da / det, b = db / det, c = dc / det
                    tensor[i * 6] = a * e1.x * e1.x + 2 * b * e1.x * e2.x + c * e2.x * e2.x
                    tensor[i * 6 + 1] = a * e1.x * e1.y + b * (e1.x * e2.y + e1.y * e2.x) + c * e2.x * e2.y
                    tensor[i * 6 + 2] = a * e1.x * e1.z + b * (e1.x * e2.z + e1.z * e2.x) + c * e2.x * e2.z
                    tensor[i * 6 + 3] = a * e1.y * e1.y + 2 * b * e1.y * e2.y + c * e2.y * e2.y
                    tensor[i * 6 + 4] = a * e1.y * e1.z + b * (e1.y * e2.z + e1.z * e2.y) + c * e2.y * e2.z
                    tensor[i * 6 + 5] = a * e1.z * e1.z + 2 * b * e1.z * e2.z + c * e2.z * e2.z
                }
                @inline(__always) func mat(_ t: UnsafePointer<Float>, _ i: Int) -> simd_float3x3 {
                    let o = i * 6
                    return simd_float3x3(columns: (SIMD3(t[o], t[o + 1], t[o + 2]), SIMD3(t[o + 1], t[o + 3], t[o + 4]),
                                                   SIMD3(t[o + 2], t[o + 4], t[o + 5])))
                }
                var next = tensor
                for _ in 0..<max(smoothing, 0) {
                    tensor.withUnsafeBufferPointer { tp in
                        for i in 0..<n {
                            var sum = mat(tp.baseAddress!, i)
                            let lo = Int(adjStart[i]), hi = Int(adjStart[i + 1])
                            for k in lo..<hi { sum += mat(tp.baseAddress!, Int(adj[k])) }
                            sum = sum * (1 / Float(1 + hi - lo))
                            let ni = RoSy.load(N, i)
                            let Pm = matrix_identity_float3x3 - simd_float3x3(columns: (ni * ni.x, ni * ni.y, ni * ni.z))
                            let r = Pm * sum * Pm
                            next[i * 6] = r[0][0]; next[i * 6 + 1] = r[1][0]; next[i * 6 + 2] = r[2][0]
                            next[i * 6 + 3] = r[1][1]; next[i * 6 + 4] = r[2][1]; next[i * 6 + 5] = r[2][2]
                        }
                    }
                    swap(&tensor, &next)
                }
                let meanEdge = edgeCount > 0 ? Float(edgeSum / Double(edgeCount)) : 0
                tensor.withUnsafeBufferPointer { tp in
                    for i in 0..<n {
                        if adjStart[i + 1] == adjStart[i] { continue }
                        let ni = RoSy.load(N, i)
                        let e1 = SIMD3<Float>(basis1[i * 3], basis1[i * 3 + 1], basis1[i * 3 + 2])
                        let e2 = cross(ni, e1)
                        let S = mat(tp.baseAddress!, i)
                        let m00 = dot(e1, S * e1), m01 = dot(e1, S * e2), m11 = dot(e2, S * e2)
                        let mean = (m00 + m11) / 2, diff = (m00 - m11) / 2
                        let r = (diff * diff + m01 * m01).squareRoot()
                        let w = min(1, 2 * r * scale * meanEdge)
                        guard w > 0 else { continue }
                        let th = 0.5 * atan2(m01, diff)
                        _ = mean
                        let d = e1 * cos(th) + e2 * sin(th)
                        let dl = length(d)
                        guard dl > 1e-20 else { continue }
                        let u = d / dl
                        guide[i * 3] = u.x; guide[i * 3 + 1] = u.y; guide[i * 3 + 2] = u.z
                        weight[i] = w
                    }
                }
            }
        }
        return (guide, weight)
    }

    // MARK: colouring

    /// Greedy in vertex id order: the smallest colour no coloured neighbour uses.
    static func colorize(_ level: inout FieldLevel) {
        let n = level.count
        var color = [Int32](repeating: -1, count: n)
        var maxDeg = 0
        for v in 0..<n { maxDeg = max(maxDeg, Int(level.adjStart[v + 1] - level.adjStart[v])) }
        var mark = [Int32](repeating: -1, count: maxDeg + 2)
        var colors = 0
        for v in 0..<n {
            for k in Int(level.adjStart[v])..<Int(level.adjStart[v + 1]) {
                let c = color[Int(level.adj[k])]
                if c >= 0 { mark[Int(c)] = Int32(v) }
            }
            var c = 0
            while mark[c] == Int32(v) { c += 1 }
            color[v] = Int32(c)
            colors = max(colors, c + 1)
        }
        var start = [Int32](repeating: 0, count: colors + 1)
        for v in 0..<n { start[Int(color[v]) + 1] += 1 }
        for c in 0..<colors { start[c + 1] += start[c] }
        var fill = start
        var order = [Int32](repeating: 0, count: n)
        for v in 0..<n {
            let c = Int(color[v])
            order[Int(fill[c])] = Int32(v)
            fill[c] += 1
        }
        level.colorOrder = order
        level.colorStart = start
    }

    // MARK: coarsening

    /// Instant Meshes downsample_graph. Returns nil when the new level has more than 0.9 x the vertices (no progress).
    private static func coarsen(_ L: FieldLevel) -> (FieldLevel, [Int32])? {
        let n = L.count
        var ei = [Int32](), ej = [Int32](), score = [Float]()
        ei.reserveCapacity(L.adj.count / 2); ej.reserveCapacity(L.adj.count / 2); score.reserveCapacity(L.adj.count / 2)
        for i in 0..<n {
            let ni = SIMD3<Float>(L.normals[i * 3], L.normals[i * 3 + 1], L.normals[i * 3 + 2])
            let ai = L.areas[i]
            for k in Int(L.adjStart[i])..<Int(L.adjStart[i + 1]) {
                let j = Int(L.adj[k])
                if j <= i { continue }
                let nj = SIMD3<Float>(L.normals[j * 3], L.normals[j * 3 + 1], L.normals[j * 3 + 2])
                let aj = L.areas[j]
                let ratio = max(ai, aj) / max(min(ai, aj), 1e-30)
                ei.append(Int32(i)); ej.append(Int32(j)); score.append(dot(ni, nj) * ratio)
            }
        }
        // Edges were generated in (i, j) ascending order, so the index breaks ties.
        var order = [Int32](0..<Int32(ei.count))
        score.withUnsafeBufferPointer { s in
            order.sort { s[Int($0)] != s[Int($1)] ? s[Int($0)] > s[Int($1)] : $0 < $1 }
        }
        var toCoarse = [Int32](repeating: -1, count: n)
        var toFine = [Int32]()
        toFine.reserveCapacity(n * 2)
        var nc: Int32 = 0
        for e in order {
            let i = Int(ei[Int(e)]), j = Int(ej[Int(e)])
            if toCoarse[i] >= 0 || toCoarse[j] >= 0 { continue }
            toCoarse[i] = nc; toCoarse[j] = nc
            toFine.append(Int32(i)); toFine.append(Int32(j))
            nc += 1
        }
        for i in 0..<n where toCoarse[i] < 0 {
            toCoarse[i] = nc
            toFine.append(Int32(i)); toFine.append(-1)
            nc += 1
        }
        let m = Int(nc)
        if Double(m) > 0.9 * Double(n) { return nil }

        var positions = [Float](repeating: 0, count: m * 3)
        var normals = [Float](repeating: 0, count: m * 3)
        var areas = [Float](repeating: 0, count: m)
        var constraint = [Float](repeating: 0, count: m * 3)
        var guide = [Float](repeating: 0, count: m * 3)
        var guideWeight = [Float](repeating: 0, count: m)
        var adjStart = [Int32](repeating: 0, count: m + 1)
        var adj = [Int32](), adjWeight = [Float]()
        adj.reserveCapacity(L.adj.count); adjWeight.reserveCapacity(L.adj.count)
        var acc = [Float](repeating: 0, count: m)
        var stamp = [Int32](repeating: -1, count: m)
        var touched = [Int32]()
        for c in 0..<m {
            var area: Float = 0
            var p = SIMD3<Float>(repeating: 0), nsum = SIMD3<Float>(repeating: 0)
            var firstN = SIMD3<Float>(0, 0, 1)
            var cons0: SIMD3<Float>? = nil, cons1: SIMD3<Float>? = nil
            var gd = (SIMD3<Float>(repeating: 0), SIMD3<Float>(repeating: 0))
            var mass: (Float, Float) = (0, 0)
            touched.removeAll(keepingCapacity: true)
            for s in 0..<2 {
                let f = Int(toFine[c * 2 + s])
                if f < 0 { continue }
                let a = L.areas[f]
                let nf = SIMD3<Float>(L.normals[f * 3], L.normals[f * 3 + 1], L.normals[f * 3 + 2])
                if s == 0 { firstN = nf }
                area += a
                p += SIMD3(L.positions[f * 3], L.positions[f * 3 + 1], L.positions[f * 3 + 2]) * a
                nsum += nf * a
                let cf = SIMD3<Float>(L.constraint[f * 3], L.constraint[f * 3 + 1], L.constraint[f * 3 + 2])
                let gw = L.guideWeight[f]
                if gw > 0 {
                    let gf = SIMD3<Float>(L.guide[f * 3], L.guide[f * 3 + 1], L.guide[f * 3 + 2])
                    if s == 0 { gd.0 = gf; mass.0 = gw * a } else { gd.1 = gf; mass.1 = gw * a }
                }
                if cf != .zero { if cons0 == nil { cons0 = cf } else { cons1 = cf } }
                for k in Int(L.adjStart[f])..<Int(L.adjStart[f + 1]) {
                    let cj = toCoarse[Int(L.adj[k])]
                    if cj == Int32(c) { continue }
                    if stamp[Int(cj)] != Int32(c) { stamp[Int(cj)] = Int32(c); acc[Int(cj)] = 0; touched.append(cj) }
                    acc[Int(cj)] += L.adjWeight[k]
                }
            }
            if area > 0 { p /= area } else {
                let f = Int(toFine[c * 2])
                p = SIMD3(L.positions[f * 3], L.positions[f * 3 + 1], L.positions[f * 3 + 2])
            }
            let nl = length(nsum)
            let nCoarse = nl > 1e-20 ? nsum / nl : firstN
            areas[c] = area
            positions[c * 3] = p.x; positions[c * 3 + 1] = p.y; positions[c * 3 + 2] = p.z
            normals[c * 3] = nCoarse.x; normals[c * 3 + 1] = nCoarse.y; normals[c * 3 + 2] = nCoarse.z
            if let c0 = cons0 {
                var t = c0
                if let c1 = cons1 {
                    let (a, b) = RoSy.compat4(c0, nCoarse, c1, nCoarse)
                    t = a + b
                }
                if let u = RoSy.tangent(t, nCoarse) {
                    constraint[c * 3] = u.x; constraint[c * 3 + 1] = u.y; constraint[c * 3 + 2] = u.z
                }
            }
            var g = SIMD3<Float>(repeating: 0)
            if mass.0 > 0 && mass.1 > 0 {
                let (a, b) = RoSy.compat4(gd.0, nCoarse, gd.1, nCoarse)
                g = a * mass.0 + b * mass.1
            } else if mass.0 > 0 { g = gd.0 } else if mass.1 > 0 { g = gd.1 }
            if mass.0 + mass.1 > 0, let u = RoSy.tangent(g, nCoarse) {
                guide[c * 3] = u.x; guide[c * 3 + 1] = u.y; guide[c * 3 + 2] = u.z
                guideWeight[c] = area > 0 ? (mass.0 + mass.1) / area : 0
            }
            touched.sort()
            for cj in touched { adj.append(cj); adjWeight.append(acc[Int(cj)]) }
            adjStart[c + 1] = Int32(adj.count)
        }
        var level = FieldLevel(count: m, positions: positions, normals: normals, areas: areas,
                               adjStart: adjStart, adj: adj, adjWeight: adjWeight, constraint: constraint,
                               guide: guide, guideWeight: guideWeight,
                               colorOrder: [], colorStart: [], toCoarse: [], toFine: toFine)
        colorize(&level)
        return (level, toCoarse)
    }
}
