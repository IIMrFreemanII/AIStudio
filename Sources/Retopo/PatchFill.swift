import Foundation
import simd

/// What `PatchFill.fill` did.
public struct PatchFillReport: Sendable, Codable, Equatable {
    public var patterned = 0   // holes filled with the k-grid pattern
    public var fallback = 0    // holes filled with QuadExtract.splitFace (no pattern fitted)
    public var open = 0        // loops left open (touch a keepOpen vertex, or fewer than 3 edges)
    public var poles = [Int](repeating: 0, count: 9)  // pattern centres by k (index min(k, 8))
    public init() {}
}

/// What `PatchFill.fillLoop` did.
public struct PatchFillResult: Sendable, Equatable {
    public var faces = 0          // faces added
    public var corners = 0        // k of the k-grid pattern; 0 when the fallback split was used
    public var newVertices = 0
    public init() {}
}

/// Pure-quad filler for holes in a quad mesh: k sub-grids meeting at one centre vertex.
public enum PatchFill {
    @inline(__always) private static func contains(_ keys: [UInt64], _ key: UInt64) -> Bool {
        var lo = 0, hi = keys.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if keys[mid] < key { lo = mid + 1 } else { hi = mid }
        }
        return lo < keys.count && keys[lo] == key
    }

    /// Fills every boundary loop of `mesh` that has no vertex flagged in `keepOpen` (indexed by vertex; nil = none flagged).
    public static func fill(_ mesh: inout PolyMesh, keepOpen: [Bool]?) -> PatchFillReport {
        var report = PatchFillReport()
        let vcount0 = mesh.vertexCount
        let dkeys = QuadExtract.directedKeys(mesh)

        var bd = [UInt64]()
        for k in dkeys {
            let a = k >> 32, b = k & 0xFFFF_FFFF
            if !contains(dkeys, b << 32 | a) { bd.append(k) }
        }
        if bd.isEmpty { return report }

        // Faces per vertex, one pass.
        var faceCountOf = [Int32](repeating: 0, count: vcount0)
        for f in 0..<mesh.faceCount {
            let s = Int(mesh.faceStart[f]), e = Int(mesh.faceStart[f + 1])
            for i in s..<e { faceCountOf[Int(mesh.faceVerts[i])] += 1 }
        }

        @inline(__always) func firstFrom(_ v: UInt64) -> Int {
            var lo = 0, hi = bd.count
            let key = v << 32
            while lo < hi {
                let mid = (lo + hi) >> 1
                if bd[mid] < key { lo = mid + 1 } else { hi = mid }
            }
            return lo
        }

        var used = [Bool](repeating: false, count: bd.count)
        var stamp = [Int32](repeating: -1, count: vcount0)   // duplicate-vertex check, stamped by loop number
        var loopNo: Int32 = 0
        var loop = [Int32](), R = [Int32](), cidx = [Int](), sides = [Int]()

        for e0 in 0..<bd.count where !used[e0] {
            // Chain boundary edges into one loop.
            loop.removeAll(keepingCapacity: true)
            let a0 = bd[e0] >> 32
            used[e0] = true
            loop.append(Int32(truncatingIfNeeded: a0))
            var cur = bd[e0] & 0xFFFF_FFFF
            while cur != a0 {
                var j = firstFrom(cur)
                while j < bd.count && bd[j] >> 32 == cur && used[j] { j += 1 }
                if j >= bd.count || bd[j] >> 32 != cur { break }
                used[j] = true
                loop.append(Int32(truncatingIfNeeded: cur))
                cur = bd[j] & 0xFFFF_FFFF
            }
            let n = loop.count
            if n < 3 { report.open += 1; continue }
            var blocked = false
            if let ko = keepOpen {
                for v in loop where Int(v) < ko.count && ko[Int(v)] { blocked = true; break }
            }
            if blocked { report.open += 1; continue }

            // Face order = reversed boundary order.
            R.removeAll(keepingCapacity: true)
            for i in 0..<n { R.append(loop[n - 1 - i]) }

            var ok = true
            cidx.removeAll(keepingCapacity: true)
            for i in 0..<n {
                let v = Int(R[i])
                if stamp[v] == loopNo { ok = false; break }
                stamp[v] = loopNo
                let f = faceCountOf[v]
                if f == 3 { cidx.append(i) } else if f != 2 { ok = false; break }
            }
            loopNo += 1
            let k = cidx.count
            if ok && (k < 3 || k > 8) { ok = false }
            var s: [Int]? = nil
            if ok {
                cornerSides(cidx, n, &sides)
                s = spokes(sides)
            }
            guard ok, let sp = s else {
                QuadExtract.splitFace(&R, positions: mesh.positions, faceStart: &mesh.faceStart, faceVerts: &mesh.faceVerts)
                report.fallback += 1
                continue
            }
            _ = fillPattern(&mesh, R, corners: cidx, sides: sides, spokes: sp)
            report.patterned += 1
            report.poles[min(k, 8)] += 1
        }
        return report
    }

    /// Side lengths (cyclic index distances) between consecutive corners of an n-loop.
    @inline(__always) private static func cornerSides(_ cidx: [Int], _ n: Int, _ sides: inout [Int]) {
        let k = cidx.count
        sides.removeAll(keepingCapacity: true)
        for i in 0..<k {
            let d = cidx[(i + 1) % k] - cidx[i]
            sides.append(d > 0 ? d : d + n)
        }
    }

    /// Fills the loop `R` (face order) with the k-grid pattern: a centre, spokes from the corner-side midpoints and one
    /// sub-grid per corner. `cidx` are the corner indices into R, `sides` the side lengths, `sp` the spoke counts.
    /// Returns the faces made.
    private static func fillPattern(_ mesh: inout PolyMesh, _ R: [Int32], corners cidx: [Int], sides: [Int], spokes sp: [Int]) -> Int {
        let n = R.count, k = cidx.count
        let faces0 = mesh.faceCount

        // Centre.
        var sum = SIMD3<Float>(repeating: 0)
        for v in R { sum += mesh.position(Int(v)) }
        sum /= Float(n)
        let C = Int32(mesh.vertexCount)
        mesh.positions.append(sum.x); mesh.positions.append(sum.y); mesh.positions.append(sum.z)

        @inline(__always) func sideV(_ i: Int, _ t: Int) -> Int32 { R[(cidx[i] + t) % n] }

        // Spokes m_i -> C.
        var spokeIdx = [Int32](), spokeOff = [Int](), grid = [Int32]()
        for i in 0..<k {
            spokeOff.append(spokeIdx.count)
            let prev = sp[(i - 1 + k) % k]
            let m = sideV(i, prev)
            spokeIdx.append(m)
            let pm = mesh.position(Int(m))
            let si = sp[i]
            if si > 1 {
                for t in 1..<si {
                    let p = pm + (sum - pm) * (Float(t) / Float(si))
                    spokeIdx.append(Int32(mesh.vertexCount))
                    mesh.positions.append(p.x); mesh.positions.append(p.y); mesh.positions.append(p.z)
                }
            }
            spokeIdx.append(C)
        }

        // Sub-patches.
        for i in 0..<k {
            let im = (i - 1 + k) % k
            let a = sp[im], b = sp[i]
            let w = a + 1
            grid.removeAll(keepingCapacity: true)
            grid.append(contentsOf: repeatElement(-1, count: w * (b + 1)))
            for u in 0...a { grid[u] = sideV(i, u) }                                  // bottom, v = 0
            for v in 0...b { grid[v * w + a] = spokeIdx[spokeOff[i] + v] }              // right, u = a
            for u in 0...a { grid[b * w + u] = spokeIdx[spokeOff[im] + u] }             // top, v = b
            for v in 0...b { grid[v * w] = sideV(im, sides[im] - v) }                   // left, u = 0
            if a > 1 && b > 1 {
                let c00 = mesh.position(Int(grid[0])), c10 = mesh.position(Int(grid[a]))
                let c11 = mesh.position(Int(grid[b * w + a])), c01 = mesh.position(Int(grid[b * w]))
                for v in 1..<b {
                    let fv = Float(v) / Float(b)
                    let lv = mesh.position(Int(grid[v * w])), rv = mesh.position(Int(grid[v * w + a]))
                    for u in 1..<a {
                        let fu = Float(u) / Float(a)
                        let bu = mesh.position(Int(grid[u])), tu = mesh.position(Int(grid[b * w + u]))
                        let p = (1 - fv) * bu + fv * tu + (1 - fu) * lv + fu * rv
                            - ((1 - fu) * (1 - fv) * c00 + fu * (1 - fv) * c10 + fu * fv * c11 + (1 - fu) * fv * c01)
                        grid[v * w + u] = Int32(mesh.vertexCount)
                        mesh.positions.append(p.x); mesh.positions.append(p.y); mesh.positions.append(p.z)
                    }
                }
            }
            for v in 0..<b {
                for u in 0..<a {
                    mesh.faceVerts.append(grid[v * w + u]); mesh.faceVerts.append(grid[v * w + u + 1])
                    mesh.faceVerts.append(grid[(v + 1) * w + u + 1]); mesh.faceVerts.append(grid[(v + 1) * w + u])
                    mesh.faceStart.append(Int32(mesh.faceVerts.count))
                }
            }
        }
        return mesh.faceCount - faces0
    }

    /// Newell normal (unnormalised, counter-clockwise gives the facing direction) of the polygon `ids` in order.
    @inline(__always) private static func newell(_ m: PolyMesh, _ ids: UnsafeBufferPointer<Int32>) -> SIMD3<Float> {
        var nrm = SIMD3<Float>.zero
        let n = ids.count
        for i in 0..<n {
            let p = m.position(Int(ids[i])), q = m.position(Int(ids[i + 1 < n ? i + 1 : 0]))
            nrm += SIMD3((p.y - q.y) * (p.z + q.z), (p.z - q.z) * (p.x + q.x), (p.x - q.x) * (p.y + q.y))
        }
        return nrm
    }

    /// Fills one closed boundary loop. `loop`: the loop's vertices in the direction of the existing faces' boundary
    /// edges (as `CageStrokes.boundaryLoop` returns them). New faces use the reversed order. nil (mesh unchanged) when
    /// loop.count < 3, a vertex repeats, or the loop is the outside of a patch rather than a hole.
    public static func fillLoop(_ mesh: inout PolyMesh, loop: [Int32], surface: SurfaceIndex?, relaxIterations: Int = 10) -> PatchFillResult? {
        let n = loop.count
        let vcount0 = mesh.vertexCount
        guard n >= 3 else { return nil }
        // valid ids, no repeats
        var sorted = loop
        sorted.sort()
        for i in 0..<n {
            if sorted[i] < 0 || Int(sorted[i]) >= vcount0 { return nil }
            if i > 0 && sorted[i] == sorted[i - 1] { return nil }
        }
        let R = Array(loop.reversed())

        // Hole test: the loop (reversed) must face the same way as the faces along it.
        let nR = R.withUnsafeBufferPointer { newell(mesh, $0) }
        var loopKeys = [UInt64](); loopKeys.reserveCapacity(n)
        for i in 0..<n { loopKeys.append(CageLoops.dkey(loop[i], loop[(i + 1) % n])) }
        loopKeys.sort()
        var nF = SIMD3<Float>.zero
        var sumArea: Float = 0   // sum of the face normal lengths, to tell a cancelling sum from noise
        var faceCountOf = [Int32](repeating: 0, count: vcount0)
        mesh.faceVerts.withUnsafeBufferPointer { fv in
            for f in 0..<mesh.faceCount {
                let s = Int(mesh.faceStart[f]), e = Int(mesh.faceStart[f + 1])
                if e - s < 3 { continue }
                var touches = false
                for i in s..<e {
                    faceCountOf[Int(fv[i])] += 1
                    if !touches && contains(loopKeys, CageLoops.dkey(fv[i], fv[i + 1 < e ? i + 1 : s])) { touches = true }
                }
                if touches {
                    let nn = newell(mesh, UnsafeBufferPointer(rebasing: fv[s..<e]))
                    nF += nn
                    sumArea += simd_length(nn)
                }
            }
        }
        let lR = simd_length(nR), lF = simd_length(nF)
        if lR > 1e-12 && lF > 1e-3 * sumArea && lF > 1e-12 && simd_dot(nR / lR, nF / lF) < -0.3 { return nil }

        var cidx = [Int](), sides = [Int](), sp: [Int]?

        // a. topological corners
        for i in 0..<n {
            let f = faceCountOf[Int(R[i])]
            if f == 3 { cidx.append(i) } else if f != 2 { cidx.removeAll(); break }
        }
        if cidx.count >= 3 && cidx.count <= 8 {
            cornerSides(cidx, n, &sides)
            sp = spokes(sides)
        }
        if sp == nil { cidx.removeAll(keepingCapacity: true) }

        // b. geometric corners from the turning angles
        if sp == nil && lR > 1e-12 {
            let nh = nR / lR
            var theta = [Float](repeating: 0, count: n)
            for i in 0..<n {
                let p0 = mesh.position(Int(R[(i + n - 1) % n])), p1 = mesh.position(Int(R[i])), p2 = mesh.position(Int(R[(i + 1) % n]))
                var e0 = p1 - p0, e1 = p2 - p1
                e0 -= nh * simd_dot(e0, nh); e1 -= nh * simd_dot(e1, nh)
                theta[i] = atan2(simd_dot(nh, simd_cross(e0, e1)), simd_dot(e0, e1))
            }
            var order = Array(0..<n)
            order.sort { theta[$0] != theta[$1] ? theta[$0] > theta[$1] : $0 < $1 }
            var cand = Array(order[0..<min(n, 10)])
            cand.sort()
            let c = cand.count
            var pick = [Int](), trial = [Int]()
            kLoop: for k in [4, 3, 5, 6] where k <= c {
                var found = false
                var bestScore = -Float.infinity
                var idx = Array(0..<k)
                while true {
                    trial.removeAll(keepingCapacity: true)
                    for j in 0..<k { trial.append(cand[idx[j]]) }
                    cornerSides(trial, n, &sides)
                    if spokes(sides) != nil {
                        var score: Float = 0
                        let ideal = Float(n) / Float(k)
                        for j in 0..<k { score += theta[trial[j]] - 0.05 * abs(Float(sides[j]) - ideal) }
                        if !found || score > bestScore + 1e-5 { found = true; bestScore = score; pick = trial }
                    }
                    // next combination in lexicographic order
                    var j = k - 1
                    while j >= 0 && idx[j] == c - k + j { j -= 1 }
                    if j < 0 { break }
                    idx[j] += 1
                    for t in (j + 1)..<k { idx[t] = idx[t - 1] + 1 }
                }
                // Evenly spaced corners at every start: a round hole (a tube's end) has no sharp vertices, so the
                // top-angle candidates bunch at one end and rarely fit; spread corners give balanced sides.
                if n >= k {
                    for s in 0..<n {
                        trial.removeAll(keepingCapacity: true)
                        for j in 0..<k { trial.append((s + Int((Float(j) * Float(n) / Float(k)).rounded())) % n) }
                        trial.sort()
                        var distinct = true
                        for j in 1..<k where trial[j] == trial[j - 1] { distinct = false; break }
                        if !distinct { continue }
                        cornerSides(trial, n, &sides)
                        if spokes(sides) == nil { continue }
                        var score: Float = 0
                        let ideal = Float(n) / Float(k)
                        for j in 0..<k { score += theta[trial[j]] - 0.05 * abs(Float(sides[j]) - ideal) }
                        if !found || score > bestScore + 1e-5 { found = true; bestScore = score; pick = trial }
                    }
                }
                if found {
                    cidx = pick
                    cornerSides(cidx, n, &sides)
                    sp = spokes(sides)
                    break kLoop
                }
            }
        }

        let faces0 = mesh.faceCount
        var result = PatchFillResult()
        if let sp {
            _ = fillPattern(&mesh, R, corners: cidx, sides: sides, spokes: sp)
            result.corners = cidx.count
        } else {
            // c. fallback split
            var work = R
            QuadExtract.splitFace(&work, positions: mesh.positions, faceStart: &mesh.faceStart, faceVerts: &mesh.faceVerts)
        }
        result.faces = mesh.faceCount - faces0
        let vcount1 = mesh.vertexCount
        result.newVertices = vcount1 - vcount0
        if result.newVertices > 0 {
            var ids = [Int32](); ids.reserveCapacity(result.newVertices)
            for v in vcount0..<vcount1 { ids.append(Int32(v)) }
            let weights = [Float](repeating: 1, count: ids.count)
            if let surface { CageEdit.snap(&mesh, ids, to: surface) }
            for _ in 0..<max(0, relaxIterations) {
                let pos = CageRelax.relax(mesh, ids: ids, weights: weights, strength: 0.5)
                CageEdit.move(&mesh, ids, to: pos)
                if let surface { CageEdit.snap(&mesh, ids, to: surface) }
            }
        }
        return result
    }

    /// Spoke counts s[0..<k] (each >= 1) with n[i] == s[(i-1+k)%k] + s[(i+1)%k] for every side i, or nil when none exists.
    static func spokes(_ n: [Int]) -> [Int]? {
        let k = n.count
        if k == 0 { return nil }
        let cycles = k % 2 == 1 ? 1 : 2
        let len = k / cycles
        var result = [Int](repeating: 0, count: k)
        var ca = [Int](repeating: 0, count: k), cb = [Int](repeating: 0, count: k)
        for start in 0..<cycles {
            var j = start, a = 0, b = 1
            for _ in 0..<len {
                ca[j] = a; cb[j] = b
                a = n[(j + 1) % k] - a
                b = -b
                j = (j + 2) % k
            }
            // After closing, s_start = a + b*v must equal v.
            var lo = Int.min, hi = Int.max
            var j2 = start
            for _ in 0..<len {                       // bounds from s >= 1 (only used for the free case)
                if cb[j2] == 1 { lo = max(lo, 1 - ca[j2]) } else { hi = min(hi, ca[j2] - 1) }
                j2 = (j2 + 2) % k
            }
            var v = 0
            if b == 1 {
                if a != 0 { return nil }
                if lo > hi { return nil }
                if lo == Int.min || hi == Int.max { return nil }   // cannot happen: a cycle has both signs
                var best = Int.min
                v = lo
                for c in lo...hi {
                    var m = Int.max
                    var jj = start
                    for _ in 0..<len { m = min(m, ca[jj] + cb[jj] * c); jj = (jj + 2) % k }
                    if m > best { best = m; v = c }
                }
            } else {
                if a % 2 != 0 { return nil }
                v = a / 2
            }
            var jj = start
            for _ in 0..<len {
                let sv = ca[jj] + cb[jj] * v
                if sv < 1 { return nil }
                result[jj] = sv
                jj = (jj + 2) % k
            }
        }
        return result
    }
}
