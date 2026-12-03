import Foundation
import Accelerate
import simd

/// Gridding of one four-sided region: a harmonic (cotangent) map of the region's triangles onto the rectangle
/// [0, nu] × [0, nv] whose boundary is fixed by the quantized segment counts, then the integer lattice is pulled back
/// to the surface. Flat arrays only; no per-point allocation.
extension PatchGrid {
    static func gridImpl(_ mesh: TriMesh, layout: PatchLayout, region r: Int, counts: [Int],
                         boundary: [[SIMD3<Float>]]) -> (points: [SIMD3<Float>], nu: Int, nv: Int)? {
        guard r >= 0, r < layout.regionCount, r + 1 < layout.regionSegStart.count else { return nil }
        if r < layout.regionValid.count, layout.regionValid[r] == 0 { return nil }
        let range = layout.regionRange(r)
        let K = range.count
        guard K >= 4, counts.count == K, boundary.count == K, layout.triRegion.count * 3 <= mesh.tris.count else { return nil }
        var total = [Int](repeating: 0, count: 4)
        for k in 0..<K {
            let side = Int(layout.regionSegSide[range.lowerBound + k])
            guard side < 4, counts[k] >= 0, boundary[k].count == counts[k] + 1 else { return nil }   // 0 = a vanished stretch
            total[side] += counts[k]
        }
        guard total[0] == total[2], total[1] == total[3], total[0] >= 1, total[1] >= 1 else { return nil }
        let nu = total[0], nv = total[1]

        // 1. region triangles and vertices (local ids)
        let nvert = mesh.vertexCount
        var local = [Int32](repeating: -1, count: nvert)
        var lverts = [Int32]()
        var lt = [Int32]()
        for t in 0..<layout.triRegion.count where Int(layout.triRegion[t]) == r {
            for c in 0..<3 {
                let v = mesh.tris[3 * t + c]
                if v < 0 { break }
                if local[Int(v)] < 0 { local[Int(v)] = Int32(lverts.count); lverts.append(v) }
                lt.append(local[Int(v)])
            }
        }
        let n = lverts.count, ntri = lt.count / 3
        guard ntri > 0, lt.count == ntri * 3 else { return nil }
        var pos = [Double](repeating: 0, count: 3 * n)
        for i in 0..<n {
            let v = 3 * Int(lverts[i])
            pos[3 * i] = Double(mesh.positions[v]); pos[3 * i + 1] = Double(mesh.positions[v + 1]); pos[3 * i + 2] = Double(mesh.positions[v + 2])
        }

        // 2. boundary parameters
        var U = [Double](repeating: 0, count: n), V = [Double](repeating: 0, count: n)
        var fixed = [Bool](repeating: false, count: n)
        var running = [Int](repeating: 0, count: 4)
        var chain = [Int]()
        var arc = [Double]()
        for k in 0..<K {
            let rs = range.lowerBound + k
            let s = Int(layout.regionSeg[rs])
            let seg = layout.segment(s)
            chain.removeAll(keepingCapacity: true)
            if layout.regionSegReversed[rs] != 0 { for v in seg.reversed() { chain.append(Int(local[Int(v)])) } }
            else { for v in seg { chain.append(Int(local[Int(v)])) } }
            guard chain.count >= 2, !chain.contains(-1) else { return nil }
            arc.removeAll(keepingCapacity: true)
            arc.append(0)
            for m in 1..<chain.count {
                let a = chain[m - 1], b = chain[m]
                let dx = pos[3 * a] - pos[3 * b], dy = pos[3 * a + 1] - pos[3 * b + 1], dz = pos[3 * a + 2] - pos[3 * b + 2]
                arc.append(arc[m - 1] + (dx * dx + dy * dy + dz * dz).squareRoot())
            }
            let L = arc[arc.count - 1]
            let side = Int(layout.regionSegSide[rs])
            let c = counts[k], t0 = running[side]
            for m in 0..<chain.count {
                let t: Double
                if m == chain.count - 1 { t = Double(t0 + c) }
                else { t = Double(t0) + Double(c) * (L > 0 ? arc[m] / L : Double(m) / Double(chain.count - 1)) }
                let (pu, pv): (Double, Double)
                switch side {
                case 0: (pu, pv) = (t, 0)
                case 1: (pu, pv) = (Double(nu), t)
                case 2: (pu, pv) = (Double(nu) - t, Double(nv))
                default: (pu, pv) = (0, Double(nv) - t)
                }
                let i = chain[m]
                U[i] = pu; V[i] = pv; fixed[i] = true
            }
            running[side] += c
        }

        // 3. harmonic map of the interior
        var freeIdx = [Int32](repeating: -1, count: n)
        var m = 0
        for i in 0..<n where !fixed[i] { freeIdx[i] = Int32(m); m += 1 }
        if m > 0 {
            var ok = harmonic(n: n, lt: lt, pos: pos, freeIdx: freeIdx, m: m, cot: true, U: &U, V: &V)
            if ok { ok = noFlips(lt, U, V, pos) }
            if !ok {
                ok = harmonic(n: n, lt: lt, pos: pos, freeIdx: freeIdx, m: m, cot: false, U: &U, V: &V)
                if ok { ok = noFlips(lt, U, V, pos) }
            }
            // still folded: keep the cotangent map anyway (better than losing the whole layout; the final smoothing
            // and projection usually untangle a few folded quads); only a failed solve gives up
            if !ok && !harmonic(n: n, lt: lt, pos: pos, freeIdx: freeIdx, m: m, cot: true, U: &U, V: &V) { return nil }
        }

        // 4. lattice → surface
        let W = nu + 1, H = nv + 1
        var out = [SIMD3<Float>](repeating: .zero, count: W * H)
        // boundary: copy the samples
        running = [0, 0, 0, 0]
        for k in 0..<K {
            let side = Int(layout.regionSegSide[range.lowerBound + k])
            let c = counts[k], t0 = running[side]
            let b = boundary[k]
            for mm in 0...c {
                let t = t0 + mm
                switch side {
                case 0: out[t] = b[mm]
                case 1: out[t * W + nu] = b[mm]
                case 2: out[nv * W + (nu - t)] = b[mm]
                default: out[(nv - t) * W + 0] = b[mm]
                }
            }
            running[side] += c
        }
        if nu < 2 || nv < 2 { return (out, nu, nv) }

        // bucket grid over the parameter rectangle
        let cells = max(1, ntri / 2)
        let gx = max(1, min(1024, Int((Double(cells) * Double(nu) / Double(nv)).squareRoot())))
        let gy = max(1, min(1024, cells / gx))
        let cw = Double(nu) / Double(gx), ch = Double(nv) / Double(gy)
        var cellStart = [Int32](repeating: 0, count: gx * gy + 1)
        @inline(__always) func cellRange(_ t: Int) -> (Int, Int, Int, Int) {
            let a = 3 * t
            let i0 = Int(lt[a]), i1 = Int(lt[a + 1]), i2 = Int(lt[a + 2])
            let x0 = min(U[i0], U[i1], U[i2]), x1 = max(U[i0], U[i1], U[i2])
            let y0 = min(V[i0], V[i1], V[i2]), y1 = max(V[i0], V[i1], V[i2])
            return (max(0, min(gx - 1, Int(x0 / cw))), max(0, min(gx - 1, Int(x1 / cw))),
                    max(0, min(gy - 1, Int(y0 / ch))), max(0, min(gy - 1, Int(y1 / ch))))
        }
        for t in 0..<ntri {
            let (a, b, c, d) = cellRange(t)
            for cy in c...d { for cx in a...b { cellStart[cy * gx + cx + 1] += 1 } }
        }
        for i in 0..<(gx * gy) { cellStart[i + 1] += cellStart[i] }
        var cellTris = [Int32](repeating: 0, count: Int(cellStart[gx * gy]))
        var fill = cellStart
        for t in 0..<ntri {
            let (a, b, c, d) = cellRange(t)
            for cy in c...d { for cx in a...b { cellTris[Int(fill[cy * gx + cx])] = Int32(t); fill[cy * gx + cx] += 1 } }
        }

        @inline(__always) func bary(_ t: Int, _ px: Double, _ py: Double) -> (Double, Double, Double) {
            let a = Int(lt[3 * t]), b = Int(lt[3 * t + 1]), c = Int(lt[3 * t + 2])
            let ax = U[a], ay = V[a]
            let d = (U[b] - ax) * (V[c] - ay) - (V[b] - ay) * (U[c] - ax)
            if abs(d) < 1e-300 { return (1, 0, 0) }
            let w1 = ((px - ax) * (V[c] - ay) - (py - ay) * (U[c] - ax)) / d
            let w2 = ((U[b] - ax) * (py - ay) - (V[b] - ay) * (px - ax)) / d
            return (1 - w1 - w2, w1, w2)
        }
        @inline(__always) func eval(_ t: Int, _ w0: Double, _ w1: Double, _ w2: Double) -> SIMD3<Float> {
            let a = 3 * Int(lt[3 * t]), b = 3 * Int(lt[3 * t + 1]), c = 3 * Int(lt[3 * t + 2])
            return SIMD3(Float(w0 * pos[a] + w1 * pos[b] + w2 * pos[c]),
                         Float(w0 * pos[a + 1] + w1 * pos[b + 1] + w2 * pos[c + 1]),
                         Float(w0 * pos[a + 2] + w1 * pos[b + 2] + w2 * pos[c + 2]))
        }
        let eps = -1e-9
        for j in 1..<nv {
            for i in 1..<nu {
                let px = Double(i), py = Double(j)
                let cx = min(gx - 1, Int(px / cw)), cy = min(gy - 1, Int(py / ch))
                var found = false
                var q = Int(cellStart[cy * gx + cx])
                let qe = Int(cellStart[cy * gx + cx + 1])
                while q < qe {
                    let t = Int(cellTris[q]); q += 1
                    let (w0, w1, w2) = bary(t, px, py)
                    if w0 >= eps && w1 >= eps && w2 >= eps {
                        out[j * W + i] = eval(t, w0, w1, w2); found = true; break
                    }
                }
                if !found {
                    // nearest triangle by clamped barycentrics
                    var best = Double.infinity
                    var bt = 0, bw = (1.0, 0.0, 0.0)
                    for t in 0..<ntri {
                        var (w0, w1, w2) = bary(t, px, py)
                        w0 = max(0, w0); w1 = max(0, w1); w2 = max(0, w2)
                        let s = w0 + w1 + w2
                        if s <= 0 { continue }
                        w0 /= s; w1 /= s; w2 /= s
                        let a = Int(lt[3 * t]), b = Int(lt[3 * t + 1]), c = Int(lt[3 * t + 2])
                        let qx = w0 * U[a] + w1 * U[b] + w2 * U[c] - px, qy = w0 * V[a] + w1 * V[b] + w2 * V[c] - py
                        let dd = qx * qx + qy * qy
                        if dd < best { best = dd; bt = t; bw = (w0, w1, w2) }
                    }
                    out[j * W + i] = eval(bt, bw.0, bw.1, bw.2)
                }
            }
        }
        return (out, nu, nv)
    }

    /// Solves the Laplace equation for the free vertices (cotangent weights clamped positive, or uniform).
    private static func harmonic(n: Int, lt: [Int32], pos: [Double], freeIdx: [Int32], m: Int, cot: Bool,
                                 U: inout [Double], V: inout [Double]) -> Bool {
        var rows = [Int32](), cols = [Int32](), vals = [Double]()
        var diag = [Double](repeating: 0, count: m)
        var rhsU = [Double](repeating: 0, count: m), rhsV = [Double](repeating: 0, count: m)
        let u0 = U, v0 = V
        @inline(__always) func add(_ a: Int, _ b: Int, _ w: Double) {
            let fa = Int(freeIdx[a]), fb = Int(freeIdx[b])
            if fa < 0 { return }
            diag[fa] += w
            if fb >= 0 {
                if fa > fb { rows.append(Int32(fa)); cols.append(Int32(fb)); vals.append(-w) }
            } else { rhsU[fa] += w * u0[b]; rhsV[fa] += w * v0[b] }
        }
        for t in 0..<(lt.count / 3) {
            for c in 0..<3 {
                let a = Int(lt[3 * t + c]), b = Int(lt[3 * t + (c + 1) % 3]), o = Int(lt[3 * t + (c + 2) % 3])
                var w = 0.5
                if cot {
                    let e1 = SIMD3(pos[3 * a] - pos[3 * o], pos[3 * a + 1] - pos[3 * o + 1], pos[3 * a + 2] - pos[3 * o + 2])
                    let e2 = SIMD3(pos[3 * b] - pos[3 * o], pos[3 * b + 1] - pos[3 * o + 1], pos[3 * b + 2] - pos[3 * o + 2])
                    let cl = simd_length(simd_cross(e1, e2))
                    var cv = cl > 1e-30 ? simd_dot(e1, e2) / cl : 1e-3
                    if !cv.isFinite || cv < 1e-3 { cv = 1e-3 }
                    w = 0.5 * cv
                }
                add(a, b, w); add(b, a, w)
            }
        }
        for i in 0..<m {
            if !(diag[i] > 0) { return false }
            rows.append(Int32(i)); cols.append(Int32(i)); vals.append(diag[i])
        }
        var attrs = SparseAttributes_t()
        attrs.kind = SparseSymmetric
        attrs.triangle = SparseLowerTriangle
        let nnz = vals.count
        let mat = rows.withUnsafeBufferPointer { r in
            cols.withUnsafeBufferPointer { c in
                vals.withUnsafeBufferPointer { v in
                    SparseConvertFromCoordinate(Int32(m), Int32(m), nnz, 1, attrs, r.baseAddress!, c.baseAddress!, v.baseAddress!)
                }
            }
        }
        let fac = SparseFactor(SparseFactorizationCholesky, mat)
        defer { SparseCleanup(fac); SparseCleanup(mat) }
        if fac.status != SparseStatusOK { return false }
        rhsU.withUnsafeMutableBufferPointer { b in SparseSolve(fac, DenseVector_Double(count: Int32(m), data: b.baseAddress!)) }
        rhsV.withUnsafeMutableBufferPointer { b in SparseSolve(fac, DenseVector_Double(count: Int32(m), data: b.baseAddress!)) }
        for i in 0..<n where freeIdx[i] >= 0 {
            let f = Int(freeIdx[i])
            if !rhsU[f].isFinite || !rhsV[f].isFinite { return false }
            U[i] = rhsU[f]; V[i] = rhsV[f]
        }
        return true
    }

    /// True when no region triangle with a real 3D area has a non-positive area in the parameter domain.
    private static func noFlips(_ lt: [Int32], _ U: [Double], _ V: [Double], _ pos: [Double]) -> Bool {
        for t in 0..<(lt.count / 3) {
            let a = Int(lt[3 * t]), b = Int(lt[3 * t + 1]), c = Int(lt[3 * t + 2])
            let e1 = SIMD3(pos[3 * b] - pos[3 * a], pos[3 * b + 1] - pos[3 * a + 1], pos[3 * b + 2] - pos[3 * a + 2])
            let e2 = SIMD3(pos[3 * c] - pos[3 * a], pos[3 * c + 1] - pos[3 * a + 1], pos[3 * c + 2] - pos[3 * a + 2])
            if simd_length(simd_cross(e1, e2)) < 1e-20 { continue }
            let a2 = (U[b] - U[a]) * (V[c] - V[a]) - (U[c] - U[a]) * (V[b] - V[a])
            if !(a2 > -1e-12) { return false }   // 0 where a vanished boundary stretch collapses
        }
        return true
    }
}
