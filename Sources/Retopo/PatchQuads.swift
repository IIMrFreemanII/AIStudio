import Foundation
import simd

public struct PatchQuadsReport: Sendable, Codable, Equatable {
    public var layout = LayoutReport()
    public var quads = 0
    public var quantizeSteps = 0         // repair steps the side-count balancing took
    public var gridFailures = 0          // regions PatchGrid could not map
    public var collapsedRegions = 0      // zero-width regions glued shut
    /// How far the quad counts are from the segments' lengths in quads: the worst ratio (≥ 1, segments ≥ 1 quad long)
    /// and the length-weighted mean ratio.
    public var worstStretch: Float = 1, meanStretch: Float = 1
    public var demotedRegions = 0        // regions left out of the grid (not four-sided, too stretched, or no grid)
    public var holes = 0                 // connected groups of left-out regions, each filled by PatchFill
    public var holeArea: Float = 0       // their share of the surface area
    public var fill = PatchFillReport()
    public var debug: PatchDebug? = nil  // the layout on its dense mesh, only when asked for (RemeshOptions.patchDebug)
    public var failure: String? = nil    // why the patch layout was not used (nil = used)
    public var seconds = 0.0
    public init() {}
}

/// A patch layout for pictures: the dense mesh it was traced on, each triangle's region, which regions were gridded.
public struct PatchDebug: Sendable, Codable, Equatable {
    public var positions: [Float] = []      // xyz per dense vertex
    public var tris: [Int32] = []           // 3 per triangle slot, -1 = deleted
    public var triRegion: [Int32] = []
    public var regionUsed: [UInt8] = []     // 1 = gridded, 0 = left out (not four-sided, stretched, or no grid)
    public init() {}
}

/// Quad counts per segment and the stitched quad mesh of a patch layout.
public enum PatchQuads {
    /// Segment lengths in quads: arc length ÷ (h × the local relative size, when `sizes` are given per dense vertex).
    static func targets(_ mesh: TriMesh, layout: PatchLayout, h: Float, sizes: [Float]?) -> [Float] {
        var t = [Float](repeating: 0, count: layout.segmentCount)
        for s in 0..<layout.segmentCount {
            let chain = layout.segment(s)
            var sum: Float = 0
            var prev = chain.first!
            for v in chain.dropFirst() {
                let len = distance(mesh.position(prev), mesh.position(v))
                let rel = sizes.map { 0.5 * ($0[Int(prev)] + $0[Int(v)]) } ?? 1
                sum += len / (h * max(rel, 1e-3))
                prev = v
            }
            t[s] = sum
        }
        return t
    }

    /// Integer counts per segment, ≥ 1, close to `targets`, with every valid region's opposite sides equal.
    ///
    /// The side constraints can't be oriented as one flow (strips twist around odd singularities; QuadWild uses a
    /// bidirected flow), so: iterative rounding of the equality-constrained least squares. Minimise
    /// Σ w (x − t)², w = 1 / max(t, 1), subject to Σ side a − Σ side a+2 = 0 per valid region (dense normal equations
    /// on the constraints, solved by Cholesky with a tiny ridge), then fix every variable near an integer (or below 1)
    /// and re-solve the rest, until all are fixed. nil when the final counts break a constraint.
    static func quantize(_ layout: PatchLayout, use: [UInt8], targets: [Float], maxSteps: Int = 400, zeroable: Bool = false,
                         failure: inout String) -> (counts: [Int32], steps: Int)? {
        let S = layout.segmentCount
        // constraint rows: (segment, coefficient) lists, CSR
        var rowStart: [Int32] = [0], rowSeg = [Int32](), rowCoef = [Double]()
        var constrained = [Bool](repeating: false, count: S)
        for r in 0..<layout.regionCount where use[r] != 0 {
            for axis in 0..<2 {
                var coef = [Int32: Double]()
                for k in layout.regionRange(r) {
                    let side = Int(layout.regionSegSide[k])
                    guard side % 2 == axis else { continue }
                    coef[layout.regionSeg[k], default: 0] += side < 2 ? 1 : -1
                }
                for (sg, c) in coef.sorted(by: { $0.key < $1.key }) where c != 0 {
                    rowSeg.append(sg); rowCoef.append(c); constrained[Int(sg)] = true
                }
                if rowSeg.count > Int(rowStart.last!) { rowStart.append(Int32(rowSeg.count)) }
            }
        }
        let m = rowStart.count - 1
        // micro segments (≤ 2 mesh edges and under ¾ of a quad: the node clusters around a singularity) may vanish
        var lb = [Double](repeating: 1, count: S)
        for sg in 0..<S where layout.segment(sg).count <= 3 && targets[sg] < 0.75 { lb[sg] = 0 }
        // a segment may also vanish when every side it lies on has other segments (so no side becomes empty): some
        // layouts have no solution with every segment ≥ 1 (e.g. x1 = x2 + x3 and x2 = x1 + x3 force x3 = 0)
        if zeroable {
            var sideSegs = [Int32](repeating: 0, count: layout.regionCount * 4)
            for r in 0..<layout.regionCount where use[r] != 0 {
                for k in layout.regionRange(r) { sideSegs[r * 4 + Int(layout.regionSegSide[k])] += 1 }
            }
            var shared = [Bool](repeating: true, count: S)
            for r in 0..<layout.regionCount where use[r] != 0 {
                for k in layout.regionRange(r) where sideSegs[r * 4 + Int(layout.regionSegSide[k])] < 2 {
                    shared[Int(layout.regionSeg[k])] = false
                }
            }
            for sg in 0..<S where shared[sg] { lb[sg] = 0 }
        }
        var x = (0..<S).map { max(lb[$0], Double(targets[$0]).rounded()) }
        if m == 0 { return (x.map { Int32($0) }, 0) }
        var fixed = [Bool](repeating: false, count: S)
        for sg in 0..<S where !constrained[sg] { fixed[sg] = true }
        let t = targets.map(Double.init)
        let w = targets.map { 1 / Double(max($0, 1)) }
        var steps = 0
        var M = [Double](repeating: 0, count: m * m)
        var rhs = [Double](repeating: 0, count: m)
        // segment → rows it appears in (for the normal matrix)
        var segRows = [[Int32]](repeating: [], count: S)
        for i in 0..<m { for k in Int(rowStart[i])..<Int(rowStart[i + 1]) { segRows[Int(rowSeg[k])].append(Int32(i)) } }
        while fixed.contains(false) {
            steps += 1
            if steps > maxSteps { failure = "steps"; return nil }
            // M = A_F W⁻¹ A_Fᵀ, rhs = A_F t_F + A_Z x_Z
            for i in 0..<(m * m) { M[i] = 0 }
            for i in 0..<m { rhs[i] = 0; M[i * m + i] = 1e-9 }
            for i in 0..<m {
                for k in Int(rowStart[i])..<Int(rowStart[i + 1]) {
                    let sg = Int(rowSeg[k]), c = rowCoef[k]
                    if fixed[sg] { rhs[i] += c * x[sg]; continue }
                    rhs[i] += c * t[sg]
                    // contributions to row i × every row j containing sg
                    for j32 in segRows[sg] {
                        let j = Int(j32)
                        var cj = 0.0
                        for kk in Int(rowStart[j])..<Int(rowStart[j + 1]) where Int(rowSeg[kk]) == sg { cj = rowCoef[kk] }
                        M[i * m + j] += c * cj / w[sg]
                    }
                }
            }
            guard let lambda = Self.choleskySolve(&M, rhs, m) else { failure = "chol"; return nil }
            // x_F = t_F − W⁻¹ A_Fᵀ λ
            var best = -1, bestFrac = Double.infinity
            var fixedAny = false
            var xf = [Double](repeating: 0, count: S)
            for sg in 0..<S where !fixed[sg] {
                var v = t[sg]
                for j32 in segRows[sg] {
                    let j = Int(j32)
                    for kk in Int(rowStart[j])..<Int(rowStart[j + 1]) where Int(rowSeg[kk]) == sg { v -= rowCoef[kk] * lambda[j] / w[sg] }
                }
                xf[sg] = v
                if v < lb[sg] + 0.5 && v < 1 { x[sg] = v < 0.5 ? lb[sg] : 1; fixed[sg] = true; fixedAny = true; continue }
                let frac = abs(v - v.rounded())
                if frac < 0.02 { x[sg] = v.rounded(); fixed[sg] = true; fixedAny = true }
                else if frac < bestFrac { bestFrac = frac; best = sg }
            }
            if !fixedAny && best >= 0 { x[best] = max(lb[best], xf[best].rounded()); fixed[best] = true }
        }
        // repair what rounding broke: push each row's ±1 along a cheapest walk of segments (each sits in at most two
        // rows) until a row with the opposite error, or a segment in one row only, absorbs it. The search state is
        // (row, sign of the change the row still needs): strips twist around odd singularities, so a walk may have to
        // pass a row twice with opposite signs (the bidirected case) — a plain path over rows can't do that.
        var viol = [Double](repeating: 0, count: m)
        for i in 0..<m { for k in Int(rowStart[i])..<Int(rowStart[i + 1]) { viol[i] += rowCoef[k] * x[Int(rowSeg[k])] } }
        let ns = 2 * m
        var dist = [Double](repeating: 0, count: ns)
        var prevSeg = [Int32](repeating: -1, count: ns), prevDX = [Double](repeating: 0, count: ns)
        var prevState = [Int32](repeating: -1, count: ns)
        var frontier = [Int](), nextFrontier = [Int]()
        var touched = [Int]()
        @inline(__always) func state(_ r: Int, _ need: Double) -> Int { r * 2 + (need > 0 ? 1 : 0) }
        func otherRow(_ sg: Int, _ r: Int) -> (row: Int, coef: Double) {
            for j32 in segRows[sg] where Int(j32) != r {
                let o = Int(j32)
                for kk in Int(rowStart[o])..<Int(rowStart[o + 1]) where Int(rowSeg[kk]) == sg { return (o, rowCoef[kk]) }
            }
            return (-1, 0)
        }
        func apply(_ sg: Int, _ dx: Double) {
            x[sg] += dx
            for j32 in segRows[sg] {
                for kk in Int(rowStart[Int(j32)])..<Int(rowStart[Int(j32) + 1]) where Int(rowSeg[kk]) == sg { viol[Int(j32)] += rowCoef[kk] * dx }
            }
        }
        var repairs = 0
        while let start = (0..<m).first(where: { abs(viol[$0]) > 0.5 }) {
            repairs += 1
            if repairs > 20 * m + 100 { failure = "repair"; return nil }
            for i in 0..<ns { dist[i] = .infinity; prevSeg[i] = -1; prevState[i] = -1 }
            let need0: Double = viol[start] > 0 ? -1 : 1
            let s0 = state(start, need0)
            dist[s0] = 0
            frontier.removeAll(keepingCapacity: true); frontier.append(s0)
            var bestEnd: (state: Int, seg: Int, dx: Double, cost: Double)? = nil
            var rounds = 0
            while !frontier.isEmpty && rounds < ns + 2 {
                rounds += 1
                nextFrontier.removeAll(keepingCapacity: true)
                for st in frontier {
                    let r = st >> 1
                    let need: Double = (st & 1) == 1 ? 1 : -1
                    for k in Int(rowStart[r])..<Int(rowStart[r + 1]) {
                        let sg = Int(rowSeg[k]), c = rowCoef[k]
                        guard abs(c) == 1 else { continue }   // a segment twice on one side would move by half a quad
                        let dx = need / c
                        if x[sg] + dx < lb[sg] { continue }
                        // every step costs at least 1 (no negative cycles); the squared-deviation change only ranks
                        // the steps (|change| ≤ 3 since w ≤ 1 and |dx| = 1)
                        let cost = dist[st] + 4 + w[sg] * ((x[sg] + dx - t[sg]) * (x[sg] + dx - t[sg]) - (x[sg] - t[sg]) * (x[sg] - t[sg]))
                        if let b = bestEnd, cost >= b.cost { continue }
                        let (other, c2) = otherRow(sg, r)
                        if other < 0 { bestEnd = (st, sg, dx, cost); continue }
                        let change = c2 * dx
                        // the start row's own error is already fixed by the walk's first step
                        let v = other == start ? viol[other] + need0 : viol[other]
                        if v * change < -0.5 { bestEnd = (st, sg, dx, cost); continue }
                        let ns2 = state(other, -change)
                        if cost < dist[ns2] - 1e-9 {
                            dist[ns2] = cost; prevSeg[ns2] = Int32(sg); prevDX[ns2] = dx; prevState[ns2] = Int32(st)
                            nextFrontier.append(ns2)
                        }
                    }
                }
                swap(&frontier, &nextFrontier)
            }
            guard let end = bestEnd else {
                failure = "no repair path (\((0..<m).filter { abs(viol[$0]) > 0.5 }.count) rows off)"; return nil
            }
            // apply: the end segment, then back along the predecessors (a walk may move one segment twice)
            touched.removeAll(keepingCapacity: true)
            apply(end.seg, end.dx); touched.append(end.seg)
            var st = end.state
            var guardSteps = 0
            while st != s0 {
                guard prevSeg[st] >= 0 else { failure = "broken path"; return nil }
                apply(Int(prevSeg[st]), prevDX[st]); touched.append(Int(prevSeg[st]))
                st = Int(prevState[st])
                guardSteps += 1
                if guardSteps > ns + 2 { failure = "loop"; return nil }
            }
            for sg in touched where x[sg] < lb[sg] { failure = "walk went under a bound"; return nil }
        }
        steps += repairs
        return (x.map { Int32($0) }, steps)
    }

    /// Solves the symmetric positive (semi)definite system M λ = b in place (dense Cholesky). nil when it breaks down.
    static func choleskySolve(_ M: inout [Double], _ b: [Double], _ n: Int) -> [Double]? {
        for j in 0..<n {
            var d = M[j * n + j]
            for k in 0..<j { d -= M[j * n + k] * M[j * n + k] }
            if d <= 1e-14 { d = 1e-14 }
            let l = d.squareRoot()
            M[j * n + j] = l
            for i in (j + 1)..<max(j + 1, n) {
                var v = M[i * n + j]
                for k in 0..<j { v -= M[i * n + k] * M[j * n + k] }
                M[i * n + j] = v / l
            }
        }
        var y = b
        for i in 0..<n { var v = y[i]; for k in 0..<i { v -= M[i * n + k] * y[k] }; y[i] = v / M[i * n + i] }
        for i in stride(from: n - 1, through: 0, by: -1) { var v = y[i]; for k in (i + 1)..<max(i + 1, n) { v -= M[k * n + i] * y[k] }; y[i] = v / M[i * n + i] }
        return y.allSatisfy(\.isFinite) ? y : nil
    }

    /// The quad mesh: every segment sampled once (count + 1 points by arc length), every valid region gridded by
    /// PatchGrid and stitched through the shared samples. nil (with a reason) when a region can't be gridded.
    /// Grids the regions in `use` and fills what is left (holes between them) with PatchFill; the mesh border stays open.
    /// `failed` lists regions PatchGrid could not map (then no mesh).
    static func build(_ mesh: TriMesh, layout: PatchLayout, counts: [Int32], use: [UInt8])
        -> (mesh: PolyMesh?, failed: [Int32], collapsed: Int, fill: PatchFillReport) {
        let nodeCount = layout.nodeVertex.count
        // global vertex ids: nodes first, then segment interiors
        var segBase = [Int32](repeating: 0, count: layout.segmentCount)
        var next = Int32(nodeCount)
        for s in 0..<layout.segmentCount { segBase[s] = next; next += max(counts[s] - 1, 0) }
        var positions = [Float](repeating: 0, count: Int(next) * 3)
        @inline(__always) func put(_ id: Int32, _ p: SIMD3<Float>) {
            positions[Int(id) * 3] = p.x; positions[Int(id) * 3 + 1] = p.y; positions[Int(id) * 3 + 2] = p.z
        }
        // nodes joined by vanished (count 0) segments become one vertex (a singularity's cluster → one pole)
        var nodeRoot = [Int32](0..<Int32(nodeCount))
        func root(_ a: Int32) -> Int32 { var a = a; while nodeRoot[Int(a)] != a { a = nodeRoot[Int(a)] }; return a }
        for sg in 0..<layout.segmentCount where counts[sg] == 0 {
            let a = root(layout.segNodes[sg * 2]), b = root(layout.segNodes[sg * 2 + 1])
            if a != b { nodeRoot[Int(max(a, b))] = min(a, b) }
        }
        var nodeSum = [SIMD3<Float>](repeating: .zero, count: nodeCount), nodeN = [Float](repeating: 0, count: nodeCount)
        for k in 0..<nodeCount { let r = Int(root(Int32(k))); nodeSum[r] += mesh.position(layout.nodeVertex[k]); nodeN[r] += 1 }
        for k in 0..<nodeCount where nodeN[k] > 0 { put(Int32(k), nodeSum[k] / nodeN[k]) }
        // samples per segment in stored direction
        var samples = [[SIMD3<Float>]](repeating: [], count: layout.segmentCount)
        for s in 0..<layout.segmentCount {
            let chain = Array(layout.segment(s))
            let c = Int(counts[s])
            if c == 0 { continue }
            var cum = [Float](repeating: 0, count: chain.count)
            for i in 1..<chain.count { cum[i] = cum[i - 1] + distance(mesh.position(chain[i - 1]), mesh.position(chain[i])) }
            let total = cum.last ?? 0
            var pts = [SIMD3<Float>]()
            pts.reserveCapacity(c + 1)
            var j = 0
            for k in 0...c {
                if k == 0 { pts.append(mesh.position(chain.first!)); continue }
                if k == c { pts.append(mesh.position(chain.last!)); continue }
                let target = total * Float(k) / Float(c)
                while j + 1 < chain.count - 1 && cum[j + 1] < target { j += 1 }
                let span = cum[j + 1] - cum[j]
                let f = span > 0 ? (target - cum[j]) / span : 0
                pts.append(mesh.position(chain[j]) + (mesh.position(chain[j + 1]) - mesh.position(chain[j])) * f)
            }
            samples[s] = pts
            for k in 1..<c { put(segBase[s] + Int32(k - 1), pts[k]) }
        }
        @inline(__always) func sampleID(_ s: Int, _ k: Int) -> Int32 {   // k in stored direction
            let c = Int(counts[s])
            if k == 0 { return root(layout.segNodes[s * 2]) }
            if k == c { return root(layout.segNodes[s * 2 + 1]) }
            return segBase[s] + Int32(k - 1)
        }

        var faceVerts = [Int32](), faceStart: [Int32] = [0]
        var failures = 0
        var glue = [Int32]()   // id pairs to weld (collapsed regions)
        var collapsed = 0
        var failedRegions = [Int32]()
        for r in 0..<layout.regionCount where use[r] != 0 {
            let range = layout.regionRange(r)
            var rc = [Int](), bnd = [[SIMD3<Float>]](), ids = [[Int32]]()
            for k in range {
                let s = Int(layout.regionSeg[k]), rev = layout.regionSegReversed[k] != 0
                let c = Int(counts[s])
                rc.append(c)
                if c == 0 {   // vanished: one point, the merged node
                    let id = root(layout.segNodes[s * 2])
                    bnd.append([SIMD3(positions[Int(id) * 3], positions[Int(id) * 3 + 1], positions[Int(id) * 3 + 2])])
                    ids.append([id]); continue
                }
                bnd.append(rev ? samples[s].reversed() : samples[s])
                ids.append((0...c).map { sampleID(s, rev ? c - $0 : $0) })
            }
            // a region whose two opposite sides both vanished is a zero-width strip: glue its other two sides together
            var tot = [0, 0, 0, 0]
            for (i, k) in range.enumerated() { tot[Int(layout.regionSegSide[k])] += rc[i] }
            if tot[0] == 0 || tot[1] == 0 {
                let a = tot[0] == 0 ? 1 : 0   // the sides that still have length: a and a + 2
                var sideA = [Int32](), sideB = [Int32]()
                for (i, k) in range.enumerated() {
                    let side = Int(layout.regionSegSide[k])
                    if side == a { sideA.append(contentsOf: sideA.isEmpty ? ids[i][...] : ids[i].dropFirst()) }
                    if side == a + 2 { sideB.append(contentsOf: sideB.isEmpty ? ids[i][...] : ids[i].dropFirst()) }
                }
                if sideA.count == sideB.count {
                    for (u, v) in zip(sideA, sideB.reversed()) { glue.append(u); glue.append(v) }
                    collapsed += 1
                    continue
                }
            }
            guard let g = PatchGrid.grid(mesh, layout: layout, region: r, counts: rc, boundary: bnd) else {
                failures += 1
                failedRegions.append(Int32(r))
                continue
            }
            let nu = g.nu, nv = g.nv
            // global id per grid point: boundary from the segment samples, interior new
            var gid = [Int32](repeating: -1, count: (nu + 1) * (nv + 1))
            var pos = [Int](repeating: 0, count: 4)   // running parameter per side
            for (idx, k) in range.enumerated() {
                let side = Int(layout.regionSegSide[k])
                let list = ids[idx]
                for (m, id) in list.enumerated() {
                    let t = pos[side] + m
                    let (i, j): (Int, Int)
                    switch side {
                    case 0: (i, j) = (t, 0)
                    case 1: (i, j) = (nu, t)
                    case 2: (i, j) = (nu - t, nv)
                    default: (i, j) = (0, nv - t)
                    }
                    if i >= 0 && i <= nu && j >= 0 && j <= nv { gid[j * (nu + 1) + i] = id }
                }
                pos[side] += list.count - 1
            }
            for j in 0...nv {
                for i in 0...nu where gid[j * (nu + 1) + i] < 0 {
                    let id = Int32(positions.count / 3)
                    let p = g.points[j * (nu + 1) + i]
                    positions.append(p.x); positions.append(p.y); positions.append(p.z)
                    gid[j * (nu + 1) + i] = id
                }
            }
            for j in 0..<nv {
                for i in 0..<nu {
                    faceVerts.append(gid[j * (nu + 1) + i]); faceVerts.append(gid[j * (nu + 1) + i + 1])
                    faceVerts.append(gid[(j + 1) * (nu + 1) + i + 1]); faceVerts.append(gid[(j + 1) * (nu + 1) + i])
                    faceStart.append(Int32(faceVerts.count))
                }
            }
        }
        if failures > 0 { return (nil, failedRegions, collapsed, PatchFillReport()) }
        var canon = [Int32](0..<Int32(positions.count / 3))   // weld classes (identity without glue)
        if !glue.isEmpty {
            // weld: union-find over all ids, positions averaged per class, faces remapped (a face left with a repeated
            // corner is dropped)
            let nIDs = positions.count / 3
            var parent = [Int32](0..<Int32(nIDs))
            func find(_ a: Int32) -> Int32 { var a = a; while parent[Int(a)] != a { parent[Int(a)] = parent[Int(parent[Int(a)])]; a = parent[Int(a)] }; return a }
            for i in stride(from: 0, to: glue.count, by: 2) {
                let a = find(glue[i]), b = find(glue[i + 1])
                if a != b { parent[Int(max(a, b))] = min(a, b) }
            }
            var sum = [SIMD3<Float>](repeating: .zero, count: nIDs), n = [Float](repeating: 0, count: nIDs)
            for v in 0..<nIDs {
                let r = Int(find(Int32(v)))
                sum[r] += SIMD3(positions[v * 3], positions[v * 3 + 1], positions[v * 3 + 2]); n[r] += 1
            }
            for v in 0..<nIDs where n[v] > 1 { put(Int32(v), sum[v] / n[v]) }
            for v in 0..<nIDs { canon[v] = find(Int32(v)) }
            var fv = [Int32](), fs: [Int32] = [0]
            fv.reserveCapacity(faceVerts.count)
            for f in 0..<(faceStart.count - 1) {
                let s0 = Int(faceStart[f]), e0 = Int(faceStart[f + 1])
                let mark = fv.count
                for k in s0..<e0 { fv.append(find(faceVerts[k])) }
                if Set(fv[mark...]).count != e0 - s0 { fv.removeSubrange(mark...); continue }
                fs.append(Int32(fv.count))
            }
            faceVerts = fv; faceStart = fs
        }
        var out = PolyMesh(positions: positions, faceStart: faceStart, faceVerts: faceVerts)
        // the mesh border's samples keep their loops open; every other loop is a hole left by regions not in `use`
        var keepOpen = [Bool](repeating: false, count: positions.count / 3)
        for sg in 0..<layout.segmentCount where layout.segRegions[2 * sg] < 0 || layout.segRegions[2 * sg + 1] < 0 {
            let c = Int(counts[sg])
            for k in 0...max(c, 0) { keepOpen[Int(canon[Int(sampleID(sg, min(k, c)))])] = true }
        }
        let fr = PatchFill.fill(&out, keepOpen: keepOpen)
        QuadExtract.compact(&out)   // merged nodes and unused segment samples leave empty vertex slots
        return (out, [], collapsed, fr)
    }

    /// Layout → counts → quads. Quality first: regions that are not four-sided, that the counts stretch past
    /// `maxWorstStretch` (count ÷ length in quads, or its inverse, on any of their segments) or that can't be gridded are
    /// left out one round at a time and the counts solved again without them; the holes they leave are filled with
    /// quad patterns (PatchFill). The quad size is calibrated once toward `targetFaces`, a hint, not a limit. nil (with
    /// the reason in the report) when a hole is not a disk, touches the mesh border, or covers more than
    /// `maxHoleArea` of the surface.
    public static func remesh(_ mesh: TriMesh, normals: [Float], field: OrientationField, h: Float, targetFaces: Int,
                              sizes: [Float]?, options: LayoutOptions = .init(), maxMeanStretch: Float = 1.5,
                              maxWorstStretch: Float = 2.5, maxHoleArea: Float = 0.35,
                              debug: Bool = false) -> (mesh: PolyMesh?, report: PatchQuadsReport) {
        let t0 = Date()
        var report = PatchQuadsReport()
        let (layout, lr) = PatchTracer.layout(mesh, normals: normals, field: field, options: options)
        report.layout = lr
        var use = layout.regionValid
        func done(_ m: PolyMesh?, _ why: String?) -> (PolyMesh?, PatchQuadsReport) {
            if debug {
                var d = PatchDebug()
                d.positions = mesh.positions; d.tris = mesh.tris; d.triRegion = layout.triRegion; d.regionUsed = use
                report.debug = d
            }
            report.failure = why
            report.quads = m?.faceCount ?? 0
            report.seconds = Date().timeIntervalSince(t0)
            return (m, report)
        }
        let R = layout.regionCount
        guard R > 0 else { return done(nil, "no regions") }
        var hh = h
        var calibrated = false
        for _ in 0..<16 {
            report.demotedRegions = use.filter { $0 == 0 }.count
            if let why = holeCheck(mesh, layout: layout, use: use, report: &report) { return done(nil, why) }
            if report.holeArea > maxHoleArea {
                return done(nil, String(format: "%d of %d regions left out (%.0f %% of the surface)", report.demotedRegions, R, report.holeArea * 100))
            }
            if !use.contains(where: { $0 != 0 }) { return done(nil, "no four-sided regions") }
            let t = targets(mesh, layout: layout, h: hh, sizes: sizes)
            var why = ""
            // first with every segment ≥ 1 quad; if that has no solution, let segments on multi-segment sides vanish
            guard let q = quantize(layout, use: use, targets: t, failure: &why)
                    ?? quantize(layout, use: use, targets: t, zeroable: true, failure: &why)
            else { return done(nil, "side counts did not balance (\(why))") }
            let counts = q.counts
            report.quantizeSteps += q.steps
            if !calibrated {
                calibrated = true
                // faces = Σ used regions (side 0 total × side 1 total); holes add a few more
                var faces = 0
                for r in 0..<R where use[r] != 0 {
                    var a = 0, b = 0
                    for k in layout.regionRange(r) {
                        let side = layout.regionSegSide[k]
                        if side == 0 { a += Int(counts[Int(layout.regionSeg[k])]) } else if side == 1 { b += Int(counts[Int(layout.regionSeg[k])]) }
                    }
                    faces += a * b
                }
                let ratio = Float(faces) / Float(max(targetFaces, 1))
                if abs(ratio - 1) > 0.05 && faces > 0 { hh *= ratio.squareRoot(); continue }
            }
            // stretch per segment (segments of used regions only), worst per region
            var regionWorst = [Float](repeating: 1, count: R)
            var worst: Float = 1, sumW: Float = 0, sumR: Float = 0
            for sg in 0..<layout.segmentCount where t[sg] >= 1 {
                let r0 = Int(layout.segRegions[2 * sg]), r1 = Int(layout.segRegions[2 * sg + 1])
                let in0 = r0 >= 0 && use[r0] != 0, in1 = r1 >= 0 && use[r1] != 0
                if !in0 && !in1 { continue }
                let x = max(Float(counts[sg]), 0.5)
                let st = max(x / t[sg], t[sg] / x)
                worst = max(worst, st); sumW += t[sg]; sumR += t[sg] * st
                if in0 { regionWorst[r0] = max(regionWorst[r0], st) }
                if in1 { regionWorst[r1] = max(regionWorst[r1], st) }
            }
            report.worstStretch = worst; report.meanStretch = sumW > 0 ? sumR / sumW : 1
            var demoted = 0
            for r in 0..<R where use[r] != 0 && regionWorst[r] > maxWorstStretch { use[r] = 0; demoted += 1 }
            if demoted == 0 && report.meanStretch > maxMeanStretch {
                // still too stretched overall: leave out the worst tenth
                let order = (0..<R).filter { use[$0] != 0 }.sorted { regionWorst[$0] != regionWorst[$1] ? regionWorst[$0] > regionWorst[$1] : $0 < $1 }
                for r in order.prefix(max(1, order.count / 10)) where regionWorst[r] > 1 { use[r] = 0; demoted += 1 }
            }
            if demoted > 0 { continue }
            let built = build(mesh, layout: layout, counts: counts, use: use)
            report.collapsedRegions = built.collapsed
            if !built.failed.isEmpty {
                report.gridFailures += built.failed.count
                for r in built.failed { use[Int(r)] = 0 }
                continue
            }
            report.fill = built.fill
            report.demotedRegions = use.filter { $0 == 0 }.count
            guard let m = built.mesh, m.faceCount > 0 else { return done(nil, "no quads") }
            if built.fill.open > 0 { return done(nil, "\(built.fill.open) holes could not be filled") }
            return done(m, nil)
        }
        return done(nil, "regions kept failing (\(report.demotedRegions) of \(R) left out)")
    }

    /// Groups the regions not in `use` into holes (connected through shared edges) and checks each is a disk away from
    /// the mesh border (Euler characteristic 1, no border edge). Sets report.holes / holeArea; returns why not.
    static func holeCheck(_ mesh: TriMesh, layout: PatchLayout, use: [UInt8], report: inout PatchQuadsReport) -> String? {
        let nT = mesh.triangleSlots, tris = mesh.tris, opp = mesh.opposite
        var comp = [Int32](repeating: -1, count: nT)
        var vstamp = [Int32](repeating: -1, count: mesh.vertexCount)
        var stack = [Int32]()
        var holes: Int32 = 0
        var holeA: Double = 0, totalA: Double = 0
        for t in 0..<nT where tris[3 * t] >= 0 {
            let a = mesh.position(tris[3 * t]), b = mesh.position(tris[3 * t + 1]), c = mesh.position(tris[3 * t + 2])
            totalA += Double(length(cross(b - a, c - a)))
        }
        for t0 in 0..<nT where tris[3 * t0] >= 0 && comp[t0] < 0 {
            let r0 = layout.triRegion[t0]
            if r0 < 0 || use[Int(r0)] != 0 { continue }
            let id = holes; holes += 1
            comp[t0] = id; stack.removeAll(keepingCapacity: true); stack.append(Int32(t0))
            var F = 0, halfOut = 0, V = 0, border = false
            while let t32 = stack.popLast() {
                let t = Int(t32)
                F += 1
                let a = mesh.position(tris[3 * t]), b = mesh.position(tris[3 * t + 1]), c = mesh.position(tris[3 * t + 2])
                holeA += Double(length(cross(b - a, c - a)))
                for k in 0..<3 {
                    let v = Int(tris[3 * t + k])
                    if vstamp[v] != id { vstamp[v] = id; V += 1 }
                    let o = opp[3 * t + k]
                    if o < 0 { border = true; halfOut += 1; continue }
                    let g = Int(o) / 3
                    let rg = layout.triRegion[g]
                    if rg >= 0 && use[Int(rg)] == 0 {
                        if comp[g] < 0 { comp[g] = id; stack.append(Int32(g)) }
                    } else { halfOut += 1 }
                }
            }
            let E = (3 * F + halfOut) / 2
            if border { report.holes = Int(holes); return "a left-out region touches the mesh border" }
            if V - E + F != 1 { report.holes = Int(holes); return "a left-out region is not a disk (χ \(V - E + F))" }
        }
        report.holes = Int(holes)
        report.holeArea = totalA > 0 ? Float(holeA / totalA) : 0
        return nil
    }
}
