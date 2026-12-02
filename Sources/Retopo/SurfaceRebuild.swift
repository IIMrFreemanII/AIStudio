import Foundation
import simd

public struct RebuildOptions: Sendable, Equatable {
    public var resolution = 128      // grid cells along the longest side of the bounding box
    public var coarseStep = 4        // the coarse pass samples every 4th grid point
    public var snap = true           // move vertices within one voxel of the original surface onto it
    public var beta: Float = 2       // WindingIndex accuracy
    public var closeRadius: Float = 3   // voxels: gaps and tunnels up to 2 × this fuse shut (0 = off)
    /// Voxels: spikes and sheets thinner than 2 × this vanish (0 = off). Off by default: on the bench it split the
    /// knight and lantern into pieces (worst error 8–12 %) for no gain on the fox.
    public var openRadius: Float = 0
    public init() {}
}

public struct RebuildReport: Sendable, Codable, Equatable {
    public var resolution = 0
    public var voxelSize: Float = 0
    public var coarsePoints = 0, finePoints = 0      // winding numbers evaluated in each pass
    public var genusBefore = 0, genusAfter = 0
    public var boundaryLoopsBefore = 0, boundaryLoopsAfter = 0
    public var componentsAfter = 0
    public var snapped = 0, snapReverted = 0
    public var closeRadius: Float = 0, openRadius: Float = 0
    public var solidChanged = 0          // grid points whose inside value solidify changed
    public var smoothed = 0              // vertices smoothed
    public var outputVertices = 0, outputTriangles = 0
    public var seconds = 0.0
    public init() {}
}

/// Rebuilds a closed, manifold solid from a messy surface: generalized winding number on a grid, a morphological close
/// and open of the inside grid (exact Euclidean distance transform), marching tetrahedra, cleanup, snapping back onto the
/// original where solidify changed nothing, and Taubin smoothing of the rest.
public enum SurfaceRebuild {
    public static func rebuild(_ mesh: TriMesh, options: RebuildOptions = .init()) -> (mesh: TriMesh, report: RebuildReport) {
        let t0 = Date()
        var rep = RebuildReport()
        var lapT = t0
        var laps = [String]()
        func lap(_ name: String) { let n = Date(); laps.append(String(format: "%@ %.1f", name, n.timeIntervalSince(lapT))); lapT = n }
        rep.genusBefore = genus(mesh)
        rep.boundaryLoopsBefore = MeshCleanup.countBoundaryLoops(mesh)
        let src = mesh.compacted()
        guard src.liveTriangleCount > 0 else {
            rep.seconds = Date().timeIntervalSince(t0)
            return (src, rep)
        }

        // grid
        var lo = SIMD3<Float>(repeating: .infinity), hi = SIMD3<Float>(repeating: -.infinity)
        for v in 0..<src.vertexCount {
            let p = src.position(Int32(v))
            lo = pointwiseMin(lo, p); hi = pointwiseMax(hi, p)
        }
        let ext0 = hi - lo
        let h = max(ext0.x, max(ext0.y, ext0.z)) / Float(max(1, options.resolution))
        // padding: 2 voxels, plus room for the morphology to grow into
        let pad = 2 + Int(max(options.closeRadius, options.openRadius).rounded(.up))
        let origin = lo - SIMD3<Float>(repeating: Float(pad) * h)
        let ext = ext0 + SIMD3<Float>(repeating: Float(2 * pad) * h)
        let nx = Int((ext.x / h).rounded(.up)) + 1, ny = Int((ext.y / h).rounded(.up)) + 1, nz = Int((ext.z / h).rounded(.up)) + 1
        rep.resolution = options.resolution
        rep.voxelSize = h
        let total = nx * ny * nz
        var w = [Float](repeating: 0, count: total)
        var state = [UInt8](repeating: 0, count: total)   // 0 unknown, 1 evaluated, 2 queued for the fine pass

        let winding = WindingIndex(positions: src.positions, triangles: src.tris)
        let surface = SurfaceIndex(positions: src.positions, triangles: src.tris)

        lap("setup")
        // 1. coarse points: multiples of coarseStep plus the last index on each axis
        let cs = max(1, options.coarseStep)
        func axisList(_ n: Int) -> [Int] {
            var l = Array(stride(from: 0, to: n, by: cs))
            if l.last != n - 1 { l.append(n - 1) }
            return l
        }
        let cx = axisList(nx), cy = axisList(ny), cz = axisList(nz)
        let ncx = cx.count, ncy = cy.count, ncz = cz.count
        @inline(__always) func world(_ i: Int, _ j: Int, _ k: Int) -> SIMD3<Float> {
            origin + h * SIMD3<Float>(Float(i), Float(j), Float(k))
        }
        var coarseIdx = [Int](); coarseIdx.reserveCapacity(ncx * ncy * ncz)
        var pts = [Float](); pts.reserveCapacity(ncx * ncy * ncz * 3)
        for k in cz { for j in cy { for i in cx {
            coarseIdx.append(i + nx * (j + ny * k))
            let p = world(i, j, k)
            pts.append(p.x); pts.append(p.y); pts.append(p.z)
        } } }
        let cw = winding.windingNumbers(pts, beta: options.beta)
        for (n, gi) in coarseIdx.enumerated() { w[gi] = cw[n]; state[gi] = 1 }
        rep.coarsePoints = coarseIdx.count
        @inline(__always) func cwAt(_ a: Int, _ b: Int, _ c: Int) -> Float { cw[a + ncx * (b + ncy * c)] }

        lap("coarse")
        // 2. coarse cells: active when the corners disagree or the centre is within one cell diagonal of the surface
        let ncells = (ncx - 1) * (ncy - 1) * (ncz - 1)
        var centres = [Float](); centres.reserveCapacity(ncells * 3)
        var diags = [Float](); diags.reserveCapacity(ncells)
        var active = [Bool](repeating: false, count: ncells)
        for c in 0..<(ncz - 1) { for b in 0..<(ncy - 1) { for a in 0..<(ncx - 1) {
            let sx = Float(cx[a + 1] - cx[a]), sy = Float(cy[b + 1] - cy[b]), sz = Float(cz[c + 1] - cz[c])
            let ctr = world(0, 0, 0) + h * SIMD3<Float>(Float(cx[a] + cx[a + 1]) * 0.5, Float(cy[b] + cy[b + 1]) * 0.5, Float(cz[c] + cz[c + 1]) * 0.5)
            centres.append(ctr.x); centres.append(ctr.y); centres.append(ctr.z)
            diags.append(h * (sx * sx + sy * sy + sz * sz).squareRoot())
        } } }
        let dist = surface.closestDistances(centres)
        var cell = 0
        var fineList = [Int](); fineList.reserveCapacity(1 << 16)
        for c in 0..<(ncz - 1) { for b in 0..<(ncy - 1) { for a in 0..<(ncx - 1) {
            var inside = 0
            for dz in 0...1 { for dy in 0...1 { for dx in 0...1 where cwAt(a + dx, b + dy, c + dz) > 0.5 { inside += 1 } } }
            // surface can only be inside a cell whose centre is within half its diagonal; corner signs catch the rest
            let on = inside != 0 && inside != 8 || dist[cell] < 0.5 * diags[cell]
            if on {
                active[cell] = true
                // 3. every grid point on or inside this coarse cell that nobody evaluated yet
                for k in cz[c]...cz[c + 1] { for j in cy[b]...cy[b + 1] {
                    var gi = cx[a] + nx * (j + ny * k)
                    for _ in cx[a]...cx[a + 1] {
                        if state[gi] == 0 { state[gi] = 2; fineList.append(gi) }
                        gi += 1
                    }
                } }
            }
            cell += 1
        } } }
        var fpts = [Float](); fpts.reserveCapacity(fineList.count * 3)
        for gi in fineList {
            let i = gi % nx, j = (gi / nx) % ny, k = gi / (nx * ny)
            let p = world(i, j, k)
            fpts.append(p.x); fpts.append(p.y); fpts.append(p.z)
        }
        let fw = winding.windingNumbers(fpts, beta: options.beta)
        for (n, gi) in fineList.enumerated() { w[gi] = fw[n]; state[gi] = 1 }
        rep.finePoints = fineList.count
        lap("fine")
        fpts = []; centres = []

        // inside grid: w > 0.5 where evaluated, the coarse cell's sign elsewhere
        fillInactive(&w, &state, nx, ny, cx, cy, cz, active, cw)
        lap("fill")
        var raw = [UInt8](repeating: 0, count: total)
        for i in 0..<total where w[i] > 0.5 { raw[i] = 1 }
        w = []; state = []
        var solid = raw
        if options.closeRadius > 0 || options.openRadius > 0 {
            var dist2 = [Float](repeating: 0, count: total)
            if options.closeRadius > 0 {
                morph(&solid, &dist2, nx, ny, nz, radius: options.closeRadius, dilate: true)
                morph(&solid, &dist2, nx, ny, nz, radius: options.closeRadius, dilate: false)
            }
            if options.openRadius > 0 {
                morph(&solid, &dist2, nx, ny, nz, radius: options.openRadius, dilate: false)
                morph(&solid, &dist2, nx, ny, nz, radius: options.openRadius, dilate: true)
            }
        }
        for i in 0..<total where solid[i] != raw[i] { rep.solidChanged += 1 }
        rep.closeRadius = options.closeRadius; rep.openRadius = options.openRadius
        lap("solidify")

        // marching tetrahedra over every cell whose corners disagree
        // cube corner code: bit 0 = +x, bit 1 = +y, bit 2 = +z (the same code names an edge direction)
        let cornerOff: [Int] = (0..<8).map { ($0 & 1) + nx * ((($0 >> 1) & 1) + ny * (($0 >> 2) & 1)) }
        // Kuhn tetrahedra: 0, e_i, e_i + e_j, 7 for each permutation (i, j, k)
        let perms: [(Int, Int)] = [(0, 1), (0, 2), (1, 0), (1, 2), (2, 0), (2, 1)]
        var tets = [Int](); tets.reserveCapacity(24)
        for (i, j) in perms { tets += [0, 1 << i, (1 << i) | (1 << j), 7] }

        var triKeys = [UInt64]()
        triKeys.reserveCapacity(1 << 18)
        for k in 0..<(nz - 1) { for j in 0..<(ny - 1) { for i in 0..<(nx - 1) {
            let base = i + nx * (j + ny * k)
            var mask = 0
            for q in 0..<8 where solid[base + cornerOff[q]] != 0 { mask |= 1 << q }
            if mask == 0 || mask == 255 { continue }
            for t in 0..<6 {
                let c0 = tets[t * 4], c1 = tets[t * 4 + 1], c2 = tets[t * 4 + 2], c3 = tets[t * 4 + 3]
                let in0 = (mask >> c0) & 1, in1 = (mask >> c1) & 1, in2 = (mask >> c2) & 1, in3 = (mask >> c3) & 1
                let nIn = in0 + in1 + in2 + in3
                if nIn == 0 || nIn == 4 { continue }
                @inline(__always) func edge(_ p: Int, _ q: Int) -> UInt64 {
                    let (lowC, highC) = p.nonzeroBitCount <= q.nonzeroBitCount ? (p, q) : (q, p)
                    return UInt64(base + cornerOff[lowC]) * 8 + UInt64(lowC ^ highC)
                }
                @inline(__always) func gp(_ code: Int) -> SIMD3<Float> {
                    SIMD3<Float>(Float(code & 1), Float((code >> 1) & 1), Float((code >> 2) & 1))
                }
                let codes = (c0, c1, c2, c3), ins = (in0, in1, in2, in3)
                @inline(__always) func code(_ n: Int) -> Int { n == 0 ? codes.0 : n == 1 ? codes.1 : n == 2 ? codes.2 : codes.3 }
                @inline(__always) func isIn(_ n: Int) -> Bool { (n == 0 ? ins.0 : n == 1 ? ins.1 : n == 2 ? ins.2 : ins.3) == 1 }
                var cin = SIMD3<Float>.zero, cout = SIMD3<Float>.zero
                for n in 0..<4 { if isIn(n) { cin += gp(code(n)) } else { cout += gp(code(n)) } }
                cin /= Float(nIn); cout /= Float(4 - nIn)
                let dir = cout - cin
                @inline(__always) func mid(_ p: Int, _ q: Int) -> SIMD3<Float> { (gp(p) + gp(q)) * 0.5 }
                @inline(__always) func emit(_ p1: Int, _ q1: Int, _ p2: Int, _ q2: Int, _ p3: Int, _ q3: Int) {
                    let m1 = mid(p1, q1), m2 = mid(p2, q2), m3 = mid(p3, q3)
                    let nrm = simd_cross(m2 - m1, m3 - m1)
                    if simd_dot(nrm, dir) >= 0 {
                        triKeys.append(edge(p1, q1)); triKeys.append(edge(p2, q2)); triKeys.append(edge(p3, q3))
                    } else {
                        triKeys.append(edge(p1, q1)); triKeys.append(edge(p3, q3)); triKeys.append(edge(p2, q2))
                    }
                }
                if nIn == 1 || nIn == 3 {
                    let loneIsIn = nIn == 1
                    var lone = 0
                    for n in 0..<4 where isIn(n) == loneIsIn { lone = n }
                    var others = (0, 0, 0), m = 0
                    for n in 0..<4 where n != lone {
                        if m == 0 { others.0 = n } else if m == 1 { others.1 = n } else { others.2 = n }
                        m += 1
                    }
                    let l = code(lone)
                    emit(l, code(others.0), l, code(others.1), l, code(others.2))
                } else {
                    var ia = 0, ib = 0, oc = 0, od = 0, ni = 0, no = 0
                    for n in 0..<4 {
                        if isIn(n) { if ni == 0 { ia = n } else { ib = n }; ni += 1 }
                        else { if no == 0 { oc = n } else { od = n }; no += 1 }
                    }
                    let A = code(ia), B = code(ib), C = code(oc), D = code(od)
                    // quad in cyclic order: AC, AD, BD, BC
                    emit(A, C, A, D, B, D)
                    emit(A, C, B, D, B, C)
                }
            }
        } } }
        lap("march")

        // vertex ids: sort the unique edge keys; binary field, so every vertex sits at its edge's midpoint
        var uniq = triKeys
        uniq.sort()
        var u = 0
        for i in 0..<uniq.count where i == 0 || uniq[i] != uniq[i - 1] { uniq[u] = uniq[i]; u += 1 }
        uniq.removeLast(uniq.count - u)
        var vpos = [Float](repeating: 0, count: uniq.count * 3)
        for (n, key) in uniq.enumerated() {
            let gi = Int(key >> 3), dcode = Int(key & 7)
            let i = gi % nx, j = (gi / nx) % ny, k = gi / (nx * ny)
            let p = world(i, j, k) + 0.5 * h * SIMD3<Float>(Float(dcode & 1), Float((dcode >> 1) & 1), Float((dcode >> 2) & 1))
            vpos[n * 3] = p.x; vpos[n * 3 + 1] = p.y; vpos[n * 3 + 2] = p.z
        }
        var tris = [Int32](repeating: 0, count: triKeys.count)
        uniq.withUnsafeBufferPointer { ub in
            for (n, key) in triKeys.enumerated() {
                var l = 0, r = ub.count
                while l < r { let m = (l + r) >> 1; if ub[m] < key { l = m + 1 } else { r = m } }
                tris[n] = Int32(l)
            }
        }
        triKeys = []; uniq = []

        guard !tris.isEmpty else {
            rep.seconds = Date().timeIntervalSince(t0)
            return (TriMesh(positions: [], tris: []), rep)
        }

        lap("vertices")
        // clean: slivers, islands, outward orientation
        let (cleaned, cr) = MeshCleanup.clean(PolyMesh(positions: vpos, triangles: tris))
        var out = cleaned
        rep.componentsAfter = max(0, cr.components - cr.removedComponents)

        lap("clean")
        // snap back onto the original surface, only where solidify changed nothing along the vertex's edge
        var movable = [Bool](repeating: true, count: out.vertexCount)
        if options.snap && out.vertexCount > 0 {
            let orig = out.positions
            let (cp, cd) = surface.closestPoints(orig)
            var cur = orig
            var moved = [Bool](repeating: false, count: out.vertexCount)
            for v in 0..<out.vertexCount where cd[v] < h {
                // recover the grid edge from the midpoint position
                var lo3 = SIMD3<Int>(0, 0, 0), bits = 0
                for a in 0..<3 {
                    let f = (orig[v * 3 + a] - origin[a]) / h
                    let r = f.rounded()
                    if abs(f - r) < 0.25 { lo3[a] = Int(r) } else { lo3[a] = Int(f.rounded(.down)); bits |= 1 << a }
                }
                let g0 = lo3.x + nx * (lo3.y + ny * lo3.z)
                let g1 = g0 + cornerOff[bits]
                if g0 < 0 || g1 >= total || solid[g0] != raw[g0] || solid[g1] != raw[g1] { continue }
                cur[v * 3] = cp[v * 3]; cur[v * 3 + 1] = cp[v * 3 + 1]; cur[v * 3 + 2] = cp[v * 3 + 2]
                moved[v] = true
            }
            var reverted = [Bool](repeating: false, count: out.vertexCount)
            let minLen = 1e-6 * h * h
            for round in 0..<4 {
                var changed = false
                var t = 0
                while t < out.tris.count {
                    defer { t += 3 }
                    let ia = Int(out.tris[t]) * 3, ib = Int(out.tris[t + 1]) * 3, ic = Int(out.tris[t + 2]) * 3
                    if !(moved[ia / 3] || moved[ib / 3] || moved[ic / 3]) { continue }
                    @inline(__always) func p(_ a: [Float], _ i: Int) -> SIMD3<Float> { SIMD3(a[i], a[i + 1], a[i + 2]) }
                    let nb = simd_cross(p(orig, ib) - p(orig, ia), p(orig, ic) - p(orig, ia))
                    let na = simd_cross(p(cur, ib) - p(cur, ia), p(cur, ic) - p(cur, ia))
                    let la = simd_length(na), lb = simd_length(nb)
                    if simd_dot(nb, na) < 0 || la < minLen || la < 0.01 * lb {
                        for i in [ia, ib, ic] where moved[i / 3] {
                            changed = true
                            if round < 2 {
                                // first pull the vertex back half way: most flips are slivers that only need a smaller move
                                for q in 0..<3 { cur[i + q] = orig[i + q] + 0.5 * (cur[i + q] - orig[i + q]) }
                            } else {
                                cur[i] = orig[i]; cur[i + 1] = orig[i + 1]; cur[i + 2] = orig[i + 2]
                                moved[i / 3] = false; reverted[i / 3] = true
                            }
                        }
                    }
                }
                if !changed { break }
            }
            for v in 0..<out.vertexCount {
                if moved[v] { rep.snapped += 1; movable[v] = false }
                if reverted[v] { rep.snapReverted += 1 }
            }
            out.positions = cur
        }
        lap("snap")

        // Taubin smoothing of the vertices that did not snap; snapped ones stay put as anchors
        rep.smoothed = taubin(&out, movable: movable, lambda: 0.5, mu: -0.53, iterations: 10)
        lap("smooth")
        rep.genusAfter = genus(out)
        rep.boundaryLoopsAfter = MeshCleanup.countBoundaryLoops(out)
        rep.outputVertices = out.vertexCount
        rep.outputTriangles = out.liveTriangleCount
        rep.seconds = Date().timeIntervalSince(t0)
        if ProcessInfo.processInfo.environment["RETOPO_TIMING"] != nil { print("[perf] rebuild stages: " + laps.joined(separator: ", ")) }
        return (out, rep)
    }

    /// Gives every still-unknown point (state 0) the sign (1 or 0) of its inactive coarse cell.
    @_optimize(speed)
    private static func fillInactive(_ w: inout [Float], _ state: inout [UInt8], _ nx: Int, _ ny: Int,
                                     _ cx: [Int], _ cy: [Int], _ cz: [Int], _ active: [Bool], _ cw: [Float]) {
        let ncx = cx.count, ncy = cy.count, ncz = cz.count
        w.withUnsafeMutableBufferPointer { w in
            state.withUnsafeMutableBufferPointer { state in
                var cell = 0
                for c in 0..<(ncz - 1) { for b in 0..<(ncy - 1) { for a in 0..<(ncx - 1) {
                    defer { cell += 1 }
                    if active[cell] { continue }
                    let v: Float = cw[a + ncx * (b + ncy * c)] > 0.5 ? 1 : 0
                    for k in cz[c]...cz[c + 1] { for j in cy[b]...cy[b + 1] {
                        var gi = cx[a] + nx * (j + ny * k)
                        for _ in cx[a]...cx[a + 1] {
                            if state[gi] == 0 { w[gi] = v; state[gi] = 3 }
                            gi += 1
                        }
                    } }
                } } }
            }
        }
    }

    /// Taubin smoothing (λ then μ steps, uniform one-ring weights) of the movable vertices. Returns how many moved.
    private static func taubin(_ m: inout TriMesh, movable: [Bool], lambda: Float, mu: Float, iterations: Int) -> Int {
        let nv = m.vertexCount
        var start = [Int32](repeating: 0, count: nv + 1)
        for c in 0..<m.tris.count where m.tris[c] >= 0 { start[Int(m.tris[c]) + 1] += 1 }
        for v in 0..<nv { start[v + 1] += start[v] }
        var fill = start
        var nbr = [Int32](repeating: 0, count: Int(start[nv]))
        for c in 0..<m.tris.count where m.tris[c] >= 0 {
            let v = Int(m.tris[c])
            nbr[Int(fill[v])] = m.tris[Int(TriMesh.next(Int32(c)))]; fill[v] += 1   // outgoing half-edges: one per neighbour
        }
        var count = 0
        for v in 0..<nv where movable[v] && start[v + 1] > start[v] { count += 1 }
        var a = m.positions, b = m.positions
        for _ in 0..<iterations {
            for factor in [lambda, mu] {
                for v in 0..<nv {
                    let s0 = Int(start[v]), s1 = Int(start[v + 1])
                    if !movable[v] || s1 == s0 { b[v * 3] = a[v * 3]; b[v * 3 + 1] = a[v * 3 + 1]; b[v * 3 + 2] = a[v * 3 + 2]; continue }
                    var sum = SIMD3<Float>.zero
                    for q in s0..<s1 { let n = Int(nbr[q]) * 3; sum += SIMD3(a[n], a[n + 1], a[n + 2]) }
                    sum /= Float(s1 - s0)
                    let p = SIMD3<Float>(a[v * 3], a[v * 3 + 1], a[v * 3 + 2])
                    let r = p + factor * (sum - p)
                    b[v * 3] = r.x; b[v * 3 + 1] = r.y; b[v * 3 + 2] = r.z
                }
                swap(&a, &b)
            }
        }
        m.positions = a
        return count
    }

    /// One morphology step on the inside grid with an exact squared Euclidean distance transform. Dilate: inside where the
    /// distance to the nearest inside point is at most `radius` voxels. Erode: inside where the distance to the nearest
    /// outside point is more than `radius`. The outermost layer of the grid always counts as outside.
    private static func morph(_ grid: inout [UInt8], _ dist2: inout [Float], _ nx: Int, _ ny: Int, _ nz: Int, radius: Float, dilate: Bool) {
        for k in 0..<nz { for j in 0..<ny { for i in 0..<nx where i == 0 || j == 0 || k == 0 || i == nx - 1 || j == ny - 1 || k == nz - 1 {
            grid[i + nx * (j + ny * k)] = 0
        } } }
        let want: UInt8 = dilate ? 1 : 0
        let big: Float = 1e20
        for i in 0..<grid.count { dist2[i] = grid[i] == want ? 0 : big }
        squaredDistanceTransform(&dist2, nx, ny, nz)
        let r2 = radius * radius
        for i in 0..<grid.count {
            grid[i] = dilate ? (dist2[i] <= r2 ? 1 : 0) : (dist2[i] > r2 ? 1 : 0)
        }
    }

    /// Felzenszwalb–Huttenlocher squared distance transform in place: x, then y, then z lines, in parallel.
    private static func squaredDistanceTransform(_ f: inout [Float], _ nx: Int, _ ny: Int, _ nz: Int) {
        f.withUnsafeMutableBufferPointer { buf in
            let base = SendableMutPtr(buf.baseAddress!)
            // axis 0: lines along x, one task per z plane (all j); axis 1: along y, per z plane (all i); axis 2: along z, per y row (all i)
            for axis in 0..<3 {
                let n = axis == 0 ? nx : (axis == 1 ? ny : nz)
                let stride = axis == 0 ? 1 : (axis == 1 ? nx : nx * ny)
                let tasks = axis == 2 ? ny : nz
                DispatchQueue.concurrentPerform(iterations: tasks) { t in
                    let lineN = n
                    withUnsafeTemporaryAllocation(of: Float.self, capacity: lineN * 3 + 2) { tmp in
                        withUnsafeTemporaryAllocation(of: Int32.self, capacity: lineN) { vv in
                            let line = tmp.baseAddress!, out = line + lineN, z = out + lineN
                            let p = base.p!
                            func run(_ start: Int) {
                                for q in 0..<lineN { line[q] = p[start + q * stride] }
                                edt1D(line, out, lineN, vv.baseAddress!, z)
                                for q in 0..<lineN { p[start + q * stride] = out[q] }
                            }
                            switch axis {
                            case 0: for j in 0..<ny { run(nx * (j + ny * t)) }
                            case 1: for i in 0..<nx { run(i + nx * ny * t) }
                            default: for i in 0..<nx { run(i + nx * t) }
                            }
                        }
                    }
                }
            }
        }
    }

    private static func edt1D(_ f: UnsafePointer<Float>, _ d: UnsafeMutablePointer<Float>, _ n: Int,
                              _ v: UnsafeMutablePointer<Int32>, _ z: UnsafeMutablePointer<Float>) {
        var k = 0
        v[0] = 0; z[0] = -.infinity; z[1] = .infinity
        @inline(__always) func isect(_ q: Int, _ p: Int) -> Float {
            ((f[q] + Float(q * q)) - (f[p] + Float(p * p))) / Float(2 * q - 2 * p)
        }
        if n > 1 {
            for q in 1..<n {
                var s = isect(q, Int(v[k]))
                while s <= z[k] { k -= 1; s = isect(q, Int(v[k])) }
                k += 1
                v[k] = Int32(q); z[k] = s; z[k + 1] = .infinity
            }
        }
        k = 0
        for q in 0..<n {
            while z[k + 1] < Float(q) { k += 1 }
            let dq = q - Int(v[k])
            d[q] = Float(dq * dq) + f[Int(v[k])]
        }
    }

    /// Genus from Euler: g = (2·components − boundaryLoops − χ) / 2, with χ = V − E + F over live triangles and used vertices.
    public static func genus(_ mesh: TriMesh) -> Int {
        let nt = mesh.triangleSlots
        var faces = 0, boundaryCorners = 0
        var used = [Bool](repeating: false, count: mesh.vertexCount)
        for t in 0..<nt where mesh.tris[t * 3] >= 0 {
            faces += 1
            for e in 0..<3 {
                used[Int(mesh.tris[t * 3 + e])] = true
                if mesh.opposite[t * 3 + e] < 0 { boundaryCorners += 1 }
            }
        }
        if faces == 0 { return 0 }
        var verts = 0
        for u in used where u { verts += 1 }
        let edges = (3 * faces + boundaryCorners) / 2
        let chi = verts - edges + faces
        // components by flood fill over shared edges
        var seen = [Bool](repeating: false, count: nt)
        var queue = [Int32](); queue.reserveCapacity(nt)
        var components = 0
        for seed in 0..<nt where mesh.tris[seed * 3] >= 0 && !seen[seed] {
            components += 1
            seen[seed] = true
            queue.removeAll(keepingCapacity: true)
            queue.append(Int32(seed))
            var head = 0
            while head < queue.count {
                let t = Int(queue[head]); head += 1
                for e in 0..<3 {
                    let o = mesh.opposite[t * 3 + e]
                    if o < 0 { continue }
                    let n = Int(o) / 3
                    if !seen[n] { seen[n] = true; queue.append(Int32(n)) }
                }
            }
        }
        let loops = MeshCleanup.countBoundaryLoops(mesh)
        return (2 * components - loops - chi) / 2
    }

    /// The `auto` rule: rebuild when the cleanup fixed non-manifold edges or fins, when boundary edges are more than
    /// 0.5 % of all edges, or when the genus is above 50.
    public static func needed(_ mesh: TriMesh, cleanup: CleanupReport) -> Bool {
        if cleanup.nonManifoldEdges > 0 || cleanup.removedNonManifoldTriangles > 0 { return true }
        var faces = 0, boundary = 0
        for t in 0..<mesh.triangleSlots where mesh.tris[t * 3] >= 0 {
            faces += 1
            for e in 0..<3 where mesh.opposite[t * 3 + e] < 0 { boundary += 1 }
        }
        if faces == 0 { return false }
        let edges = (3 * faces + boundary) / 2
        if Double(boundary) > 0.005 * Double(edges) { return true }
        // Above 50 handles it is noise (the fox had 903, the lantern 114); a few real handles (the chair's 12) are
        // kept, since closing can bridge near parts and add handles of its own (chair 12 → 35).
        return genus(mesh) > 50
    }
}
