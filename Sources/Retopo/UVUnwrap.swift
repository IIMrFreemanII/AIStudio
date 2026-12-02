import Accelerate
import Foundation
import simd

/// Own UV unwrap: region-growing charts, LSCM flattening (Accelerate sparse Cholesky), skyline atlas packing.
/// All streams are flat arrays with Int32 handles; scratch arrays are reused across charts.
public enum UVUnwrap {
    public static func unwrap(_ mesh: PolyMesh, options: UnwrapOptions = .init()) -> (layout: UVLayout, report: UnwrapReport) {
        let t0 = DispatchTime.now().uptimeNanoseconds
        var report = UnwrapReport()
        let F = mesh.faceCount
        var layout = UVLayout()
        layout.uvs = [Float](repeating: 0, count: mesh.faceVerts.count * 2)
        layout.chartOfFace = [Int32](repeating: 0, count: F)
        if F == 0 { return (layout, report) }

        let fd = FaceData(mesh)
        var (charts, lists) = growCharts(mesh, fd, options)
        mergeSmallCharts(mesh, fd, &charts, &lists, options)
        var C = charts.count

        // flatten every chart: chart-local coordinates (origin at the rect corner) per corner + rect size
        var cxy = [Float](repeating: 0, count: mesh.faceVerts.count * 2)
        var chartW = [Double](repeating: 0, count: C), chartH = [Double](repeating: 0, count: C)
        var chartArea = [Double](repeating: 0, count: C)
        flattenCharts(mesh, fd, &charts, &cxy, &chartW, &chartH, &chartArea, &report)
        C = charts.count
        layout.chartOfFace = charts.chartOfFace
        layout.chartCount = C
        report.charts = C

        // pack
        let pl = packAtlas(mesh, charts, cxy, chartW, chartH, chartArea, options)

        // final per-corner UVs
        let size = Double(options.size)
        let cellT = Double(packCell)
        let D = Double(pl.dilate)
        for c in 0..<C {
            let h = chartH[c]
            let dc = Double(Int(pl.cols0[c]) + 2 * pl.dilate), dr = Double(Int(pl.rows0[c]) + 2 * pl.dilate)
            let bw = dc * cellT, bh = dr * cellT
            let k = Int(pl.rot[c])
            let ox = Double(pl.cx[c]) * cellT, oy = Double(pl.cy[c]) * cellT
            for kk in Int(charts.chartStart[c])..<Int(charts.chartStart[c + 1]) {
                let f = Int(charts.chartFaces[kk])
                for i in Int(mesh.faceStart[f])..<Int(mesh.faceStart[f + 1]) {
                    let X = Double(cxy[2 * i]) * pl.scale + D * cellT
                    let Y = (h - Double(cxy[2 * i + 1])) * pl.scale + D * cellT
                    let rx: Double, ry: Double
                    switch k {
                    case 0: rx = X; ry = Y
                    case 1: rx = bh - Y; ry = X
                    case 2: rx = bw - X; ry = bh - Y
                    default: rx = Y; ry = bw - X
                    }
                    layout.uvs[2 * i] = Float(min(max((ox + rx) / size, 0), 1))
                    layout.uvs[2 * i + 1] = Float(min(max((oy + ry) / size, 0), 1))
                }
            }
        }

        measure(mesh, fd, layout, &report)
        report.seconds = Double(DispatchTime.now().uptimeNanoseconds - t0) * 1e-9
        return (layout, report)
    }

    // MARK: face data

    struct FaceData {
        var normal: [SIMD3<Float>]
        var area: [Float]
        var adjStart: [Int32]     // F + 1
        var adjFace: [Int32]      // neighbours across manifold edges
        var adjLen: [Float]       // shared edge length
        var minTriArea: Float = 0 // fan triangles below this (1e-6 x mean) are ignored by checks and the report

        init(_ m: PolyMesh) {
            let F = m.faceCount
            normal = [SIMD3<Float>](repeating: SIMD3(0, 0, 1), count: F)
            area = [Float](repeating: 0, count: F)
            var keys = [(UInt64, Int32)]()
            keys.reserveCapacity(m.faceVerts.count)
            for f in 0..<F {
                let s = Int(m.faceStart[f]), e = Int(m.faceStart[f + 1])
                if e - s < 3 { continue }
                var nw = SIMD3<Float>.zero
                for i in s..<e {
                    let a = Int(m.faceVerts[i]), b = Int(m.faceVerts[i + 1 < e ? i + 1 : s])
                    let pa = m.position(a), pb = m.position(b)
                    nw += SIMD3(
                        (pa.y - pb.y) * (pa.z + pb.z),
                        (pa.z - pb.z) * (pa.x + pb.x),
                        (pa.x - pb.x) * (pa.y + pb.y))
                    let lo = UInt64(min(a, b)), hi = UInt64(max(a, b))
                    keys.append((lo << 32 | hi, Int32(f)))
                }
                let p0 = m.position(Int(m.faceVerts[s]))
                var ar: Float = 0
                for i in (s + 1)..<(e - 1) {
                    let p1 = m.position(Int(m.faceVerts[i])), p2 = m.position(Int(m.faceVerts[i + 1]))
                    ar += 0.5 * simd_length(simd_cross(p1 - p0, p2 - p0))
                }
                area[f] = ar
                let l = simd_length(nw)
                if l > 1e-30 { normal[f] = nw / l }
            }
            var totalA: Float = 0, nT = 0
            for f in 0..<F { totalA += area[f]; nT += max(0, m.faceSize(f) - 2) }
            minTriArea = 1e-6 * totalA / Float(max(nT, 1))
            keys.sort { $0.0 != $1.0 ? $0.0 < $1.0 : $0.1 < $1.1 }
            var deg = [Int32](repeating: 0, count: F + 1)
            var i = 0
            let n = keys.count
            // pass 1: count manifold pairs
            while i < n {
                var j = i + 1
                while j < n && keys[j].0 == keys[i].0 { j += 1 }
                if j - i == 2 && keys[i].1 != keys[i + 1].1 { deg[Int(keys[i].1)] += 1; deg[Int(keys[i + 1].1)] += 1 }
                i = j
            }
            adjStart = [Int32](repeating: 0, count: F + 1)
            for f in 0..<F { adjStart[f + 1] = adjStart[f] + deg[f] }
            adjFace = [Int32](repeating: 0, count: Int(adjStart[F]))
            adjLen = [Float](repeating: 0, count: Int(adjStart[F]))
            var fill = [Int32](repeating: 0, count: F)
            i = 0
            while i < n {
                var j = i + 1
                while j < n && keys[j].0 == keys[i].0 { j += 1 }
                if j - i == 2 && keys[i].1 != keys[i + 1].1 {
                    let a = Int(keys[i].1), b = Int(keys[i + 1].1)
                    let va = Int(keys[i].0 >> 32), vb = Int(keys[i].0 & 0xFFFF_FFFF)
                    let len = simd_length(m.position(va) - m.position(vb))
                    let sa = Int(adjStart[a] + fill[a]); fill[a] += 1
                    let sb = Int(adjStart[b] + fill[b]); fill[b] += 1
                    adjFace[sa] = Int32(b); adjLen[sa] = len
                    adjFace[sb] = Int32(a); adjLen[sb] = len
                }
                i = j
            }
        }
    }

    // MARK: charts

    struct MinHeap {
        var cost = [Float]()
        var item = [Int32]()
        var isEmpty: Bool { cost.isEmpty }
        mutating func removeAll() { cost.removeAll(keepingCapacity: true); item.removeAll(keepingCapacity: true) }
        mutating func push(_ c: Float, _ it: Int32) {
            cost.append(c); item.append(it)
            var k = cost.count - 1
            while k > 0 {
                let p = (k - 1) / 2
                if cost[p] <= c { break }
                cost[k] = cost[p]; item[k] = item[p]; k = p
            }
            cost[k] = c; item[k] = it
        }
        mutating func pop() -> Int32 {
            let top = item[0]
            let lc = cost.removeLast(), li = item.removeLast()
            let n = cost.count
            if n > 0 {
                var k = 0
                while true {
                    var ch = 2 * k + 1
                    if ch >= n { break }
                    if ch + 1 < n && cost[ch + 1] < cost[ch] { ch += 1 }
                    if cost[ch] >= lc { break }
                    cost[k] = cost[ch]; item[k] = item[ch]; k = ch
                }
                cost[k] = lc; item[k] = li
            }
            return top
        }
    }

    /// Chart membership: per-face chart id, plus a CSR chart → faces table (after `compact`).
    struct Charts {
        var chartOfFace: [Int32]
        var count = 0
        var chartStart = [Int32]()
        var chartFaces = [Int32]()
    }

    // linked lists while growing/merging; compacted into CSR at the end
    struct ChartLists {
        var head = [Int32](), tail = [Int32](), faceCount = [Int32](), nsum = [SIMD3<Float>](), next = [Int32]()
    }

    static func growCharts(_ m: PolyMesh, _ fd: FaceData, _ o: UnwrapOptions) -> (Charts, ChartLists) {
        let F = m.faceCount
        let cosT = Float(cos(Double(o.maxChartAngle) * .pi / 180))
        var order = [Int32](0..<Int32(F))
        order.sort { fd.area[Int($0)] != fd.area[Int($1)] ? fd.area[Int($0)] > fd.area[Int($1)] : $0 < $1 }
        var ch = Charts(chartOfFace: [Int32](repeating: -1, count: F))
        var L = ChartLists()
        L.next = [Int32](repeating: -1, count: F)
        var heap = MinHeap()
        // face centres and the reach limit (maxChartSize)
        var cen = [SIMD3<Float>](repeating: .zero, count: F)
        var totalArea: Float = 0
        for f in 0..<F {
            let s = Int(m.faceStart[f]), e = Int(m.faceStart[f + 1])
            var c = SIMD3<Float>.zero
            for i in s..<e { c += m.position(Int(m.faceVerts[i])) }
            cen[f] = e > s ? c / Float(e - s) : c
            totalArea += fd.area[f]
        }
        let reach = o.maxChartSize > 0 ? o.maxChartSize * totalArea.squareRoot() : Float.infinity
        let reach2 = reach * reach
        for seed32 in order {
            let seed = Int(seed32)
            if ch.chartOfFace[seed] >= 0 { continue }
            let c = Int32(ch.count); ch.count += 1
            let nSeed = fd.normal[seed]
            var nsum = nSeed * fd.area[seed]
            var cnt: Int32 = 1
            ch.chartOfFace[seed] = c
            let head = Int32(seed); var tail = Int32(seed)
            heap.removeAll()
            @inline(__always) func pushNeighbours(_ f: Int, _ nc: SIMD3<Float>) {
                for k in Int(fd.adjStart[f])..<Int(fd.adjStart[f + 1]) {
                    let g = Int(fd.adjFace[k])
                    if ch.chartOfFace[g] < 0 { heap.push(1 - simd_dot(fd.normal[g], nc), Int32(g)) }
                }
            }
            var nc = nSeed
            pushNeighbours(seed, nc)
            while !heap.isEmpty {
                let g = Int(heap.pop())
                if ch.chartOfFace[g] >= 0 { continue }
                let ng = fd.normal[g]
                if simd_dot(ng, nc) < cosT || simd_dot(ng, nSeed) < cosT { continue }
                if simd_length_squared(cen[g] - cen[seed]) > reach2 { continue }
                ch.chartOfFace[g] = c
                L.next[Int(tail)] = Int32(g); tail = Int32(g)
                nsum += ng * fd.area[g]; cnt += 1
                let l = simd_length(nsum)
                nc = l > 1e-30 ? nsum / l : nSeed
                pushNeighbours(g, nc)
            }
            L.head.append(head); L.tail.append(tail); L.faceCount.append(cnt); L.nsum.append(nsum)
        }
        return (ch, L)
    }

    static func mergeSmallCharts(_ m: PolyMesh, _ fd: FaceData, _ ch: inout Charts, _ L: inout ChartLists, _ o: UnwrapOptions) {
        let F = m.faceCount
        let C = ch.count
        let cosMerge = Float(cos((Double(o.maxChartAngle) + 10) * .pi / 180))
        var accum = [Float](repeating: 0, count: C)
        var touched = [Int32]()
        for c in 0..<C {
            let cnt = Int(L.faceCount[c])
            if cnt == 0 || cnt >= o.minChartFaces { continue }
            touched.removeAll(keepingCapacity: true)
            var f = Int(L.head[c])
            while f >= 0 {
                for k in Int(fd.adjStart[f])..<Int(fd.adjStart[f + 1]) {
                    let g = Int(ch.chartOfFace[Int(fd.adjFace[k])])
                    if g == c { continue }
                    if accum[g] == 0 { touched.append(Int32(g)) }
                    accum[g] += fd.adjLen[k]
                }
                f = Int(L.next[f])
            }
            var best = -1; var bestLen: Float = 0
            for t in touched {
                if accum[Int(t)] > bestLen { bestLen = accum[Int(t)]; best = Int(t) }
                accum[Int(t)] = 0
            }
            if best < 0 { continue }
            let nl = simd_length(L.nsum[best])
            let tn = nl > 1e-30 ? L.nsum[best] / nl : SIMD3<Float>(0, 0, 1)
            var ok = true
            f = Int(L.head[c])
            while f >= 0 { if simd_dot(fd.normal[f], tn) < cosMerge { ok = false; break }; f = Int(L.next[f]) }
            if !ok { continue }
            f = Int(L.head[c])
            while f >= 0 { ch.chartOfFace[f] = Int32(best); f = Int(L.next[f]) }
            L.next[Int(L.tail[best])] = L.head[c]
            L.tail[best] = L.tail[c]
            L.faceCount[best] += L.faceCount[c]
            L.nsum[best] += L.nsum[c]
            L.faceCount[c] = 0
        }
        // compact ids and build the CSR
        var newId = [Int32](repeating: -1, count: C)
        var n = 0
        for c in 0..<C where L.faceCount[c] > 0 { newId[c] = Int32(n); n += 1 }
        ch.chartStart = [Int32](repeating: 0, count: n + 1)
        ch.chartFaces = [Int32](repeating: 0, count: F)
        var w = 0
        for c in 0..<C where L.faceCount[c] > 0 {
            let id = Int(newId[c])
            var f = Int(L.head[c])
            while f >= 0 { ch.chartFaces[w] = Int32(f); w += 1; f = Int(L.next[f]) }
            ch.chartStart[id + 1] = Int32(w)
        }
        for f in 0..<F { ch.chartOfFace[f] = newId[Int(ch.chartOfFace[f])] }
        ch.count = n
    }

    // MARK: flatten

    struct LSCMScratch {
        var rows = [Int32](), cols = [Int32](), vals = [Double]()
        var rhs = [Double](), fixedVal = [Double](), freeIdx = [Int32](), used = [Bool]()
        var rv = [Int](repeating: 0, count: 6), rc = [Double](repeating: 0, count: 6)
        var fi = [Int](repeating: 0, count: 6), fv = [Double](repeating: 0, count: 6)
    }

    /// Rotation (0°, 2°, … 88°) with the smallest bounding rectangle, and that area.
    static func minRect(_ ox: [Double], _ oy: [Double], _ n: Int) -> (angle: Double, area: Double) {
        var bestA = Double.infinity, bestAng = 0.0
        var ang = 0
        while ang < 90 {
            let a = Double(ang) * .pi / 180
            let cs = cos(a), sn = sin(a)
            var x0 = Double.infinity, x1 = -Double.infinity, y0 = Double.infinity, y1 = -Double.infinity
            for i in 0..<n {
                let x = cs * ox[i] + sn * oy[i], y = -sn * ox[i] + cs * oy[i]
                x0 = min(x0, x); x1 = max(x1, x); y0 = min(y0, y); y1 = max(y1, y)
            }
            let ar = (x1 - x0) * (y1 - y0)
            if ar < bestA * (1 - 1e-12) { bestA = ar; bestAng = a }
            ang += 2
        }
        return (bestAng, bestA)
    }

    /// Area-weighted max(r, 1/r) (capped at 10) of the triangles after scaling to the 3D area, and the scaled
    /// min-area bounding box.
    static func chartMetrics(_ tris: [Int32], _ u: [Double], _ v: [Double], _ pos: [Double], n: Int,
                             area3: Double, area2: Double) -> (dist: Double, bbox: Double) {
        let k2 = area3 / area2
        var sum = 0.0, wsum = 0.0
        var t = 0
        while t < tris.count {
            let a = Int(tris[t]), b = Int(tris[t + 1]), c = Int(tris[t + 2])
            t += 3
            let a2 = 0.5 * ((u[b] - u[a]) * (v[c] - v[a]) - (u[c] - u[a]) * (v[b] - v[a]))
            let e1 = SIMD3(pos[3 * b] - pos[3 * a], pos[3 * b + 1] - pos[3 * a + 1], pos[3 * b + 2] - pos[3 * a + 2])
            let e2 = SIMD3(pos[3 * c] - pos[3 * a], pos[3 * c + 1] - pos[3 * a + 1], pos[3 * c + 2] - pos[3 * a + 2])
            let a3 = 0.5 * simd_length(simd_cross(e1, e2))
            let r = a2 * k2 / a3
            sum += a3 * (r > 0 ? min(max(r, 1 / r), 10) : 10); wsum += a3
        }
        return (wsum > 0 ? sum / wsum : 1, minRect(u, v, n).area * k2)
    }

    static func flattenCharts(_ m: PolyMesh, _ fd: FaceData, _ ch: inout Charts, _ cxy: inout [Float],
                              _ chartW: inout [Double], _ chartH: inout [Double], _ chartArea: inout [Double],
                              _ report: inout UnwrapReport) {
        let V = m.vertexCount
        var localOf = [Int32](repeating: -1, count: V)
        var localVerts = [Int32]()
        var tris = [Int32]()
        var pos = [Double]()
        var prx = [Double](), pry = [Double]()      // projection
        var lu = [Double](), lv = [Double]()        // LSCM
        var ox = [Double](), oy = [Double]()        // chosen
        var ws = LSCMScratch()
        var usedLocal = [Bool]()
        var dead = [Bool](repeating: false, count: ch.count)
        var splitFaces = 0

        var c = 0
        while c < ch.count {
            defer { c += 1 }
            let fs = Int(ch.chartStart[c]), fe = Int(ch.chartStart[c + 1])
            localVerts.removeAll(keepingCapacity: true); tris.removeAll(keepingCapacity: true)
            var nsum = SIMD3<Double>.zero
            var area3 = 0.0, faceArea = 0.0
            for k in fs..<fe {
                let f = Int(ch.chartFaces[k])
                nsum += SIMD3<Double>(fd.normal[f]) * Double(fd.area[f])
                faceArea += Double(fd.area[f])
                let s = Int(m.faceStart[f]), e = Int(m.faceStart[f + 1])
                for i in s..<e {
                    let v = Int(m.faceVerts[i])
                    if localOf[v] < 0 { localOf[v] = Int32(localVerts.count); localVerts.append(Int32(v)) }
                }
                if e - s >= 3 {
                    let a = localOf[Int(m.faceVerts[s])]
                    let p0 = m.position(Int(m.faceVerts[s]))
                    for i in (s + 1)..<(e - 1) {
                        // fan triangles that are tiny or inverted against the face (non-convex quads) are not mapped
                        let tn = simd_cross(m.position(Int(m.faceVerts[i])) - p0, m.position(Int(m.faceVerts[i + 1])) - p0)
                        let ar = 0.5 * simd_length(tn)
                        if ar < fd.minTriArea || simd_dot(tn, fd.normal[f]) <= 0 { continue }
                        area3 += Double(ar)
                        tris.append(a); tris.append(localOf[Int(m.faceVerts[i])]); tris.append(localOf[Int(m.faceVerts[i + 1])])
                    }
                }
            }
            if tris.isEmpty { area3 = faceArea }
            let n = localVerts.count
            let nTri = tris.count / 3
            chartArea[c] = area3
            let nl = simd_length(nsum)
            let nc = nl > 1e-12 ? nsum / nl : SIMD3<Double>(0, 0, 1)

            pos.removeAll(keepingCapacity: true)
            for v in localVerts {
                pos.append(Double(m.positions[Int(v) * 3])); pos.append(Double(m.positions[Int(v) * 3 + 1])); pos.append(Double(m.positions[Int(v) * 3 + 2]))
            }

            // projection (fallback and pins)
            let ax = abs(nc.x), ay = abs(nc.y), az = abs(nc.z)
            let axis: SIMD3<Double> = (ax <= ay && ax <= az) ? SIMD3(1, 0, 0) : (ay <= az ? SIMD3(0, 1, 0) : SIMD3(0, 0, 1))
            let t1 = simd_normalize(simd_cross(nc, axis))
            let t2 = simd_cross(nc, t1)
            prx.removeAll(keepingCapacity: true); pry.removeAll(keepingCapacity: true)
            for i in 0..<n {
                let p = SIMD3<Double>(pos[3 * i], pos[3 * i + 1], pos[3 * i + 2])
                prx.append(simd_dot(p, t1)); pry.append(simd_dot(p, t2))
            }
            let projS2 = signedArea2D(tris, prx, pry)
            let projFlipFree = nTri == 0 || isFlipFree(tris, prx, pry, pos, area3: area3, area2: projS2, eps: 0)

            var solved = false
            if nTri >= 2 && n >= 3 {
                // pins: farthest from vertex 0, then farthest from that
                usedLocal.removeAll(keepingCapacity: true)
                for _ in 0..<n { usedLocal.append(false) }
                for t in tris { usedLocal[Int(t)] = true }
                func far(_ from: Int) -> Int {
                    var best = from; var bd = -1.0
                    for i in 0..<n where usedLocal[i] {
                        let dx = pos[3 * i] - pos[3 * from], dy = pos[3 * i + 1] - pos[3 * from + 1], dz = pos[3 * i + 2] - pos[3 * from + 2]
                        let d = dx * dx + dy * dy + dz * dz
                        if d > bd { bd = d; best = i }
                    }
                    return best
                }
                let pa = far(Int(tris[0])), pb = far(pa)
                if pa != pb {
                    solved = lscm(n: n, tris: tris, pos: pos, pinA: pa, pinB: pb,
                                  ax: prx[pa], ay: pry[pa], bx: prx[pb], by: pry[pb], projX: prx, projY: pry, ws: &ws, outU: &lu, outV: &lv)
                }
            }
            // LSCM wins when flip-free and no worse than 1.5x the projection in distortion and bounding box
            var useLSCM = false
            if solved {
                var s2 = signedArea2D(tris, lu, lv)
                if s2 < 0 { for i in 0..<n { lu[i] = -lu[i] }; s2 = -s2 }
                if isFlipFree(tris, lu, lv, pos, area3: area3, area2: s2) && !(projS2 > 0 && s2 < 1e-6 * projS2) {   // a collapsed solve is numerically unusable
                    if !projFlipFree || projS2 <= 0 { useLSCM = true } else {
                        let ml = chartMetrics(tris, lu, lv, pos, n: n, area3: area3, area2: s2)
                        let mp = chartMetrics(tris, prx, pry, pos, n: n, area3: area3, area2: projS2)
                        useLSCM = ml.dist <= 1.5 * mp.dist && ml.bbox <= 1.5 * mp.bbox
                    }
                }
            }
            if !useLSCM && !projFlipFree && fe - fs > 1 {
                // neither is flip-free: every face becomes its own chart
                for v in localVerts { localOf[Int(v)] = -1 }
                dead[c] = true
                chartW[c] = 0; chartH[c] = 0; chartArea[c] = 0
                splitFaces += fe - fs
                for k in fs..<fe {
                    let f = ch.chartFaces[k]
                    ch.chartOfFace[Int(f)] = Int32(ch.count)
                    let start = ch.chartFaces.count
                    ch.chartFaces.append(f)
                    ch.chartStart[ch.count] = Int32(start)
                    ch.chartStart.append(Int32(ch.chartFaces.count))
                    ch.count += 1
                    dead.append(false); chartW.append(0); chartH.append(0); chartArea.append(0)
                }
                continue
            }
            if useLSCM { ox = lu; oy = lv; report.lscmCharts += 1 }
            else { ox = prx; oy = pry; report.projectedCharts += 1 }

            // scale so the 2D area equals the 3D area
            let s2 = abs(signedArea2D(tris, ox, oy))
            if s2 > 1e-300 && area3 > 0 {
                let k = (area3 / s2).squareRoot()
                for i in 0..<n { ox[i] *= k; oy[i] *= k }
            }
            var bestAng = minRect(ox, oy, n).angle
            do {   // landscape (wider than tall) packs best in the skyline; a quarter turn keeps the orientation
                let cs = cos(bestAng), sn = sin(bestAng)
                var x0 = Double.infinity, x1 = -Double.infinity, y0 = Double.infinity, y1 = -Double.infinity
                for i in 0..<n {
                    let x = cs * ox[i] + sn * oy[i], y = -sn * ox[i] + cs * oy[i]
                    x0 = min(x0, x); x1 = max(x1, x); y0 = min(y0, y); y1 = max(y1, y)
                }
                if y1 - y0 > x1 - x0 { bestAng += .pi / 2 }
            }
            let cs = cos(bestAng), sn = sin(bestAng)
            var x0 = Double.infinity, x1 = -Double.infinity, y0 = Double.infinity, y1 = -Double.infinity
            for i in 0..<n {
                let x = cs * ox[i] + sn * oy[i], y = -sn * ox[i] + cs * oy[i]
                ox[i] = x; oy[i] = y
                x0 = min(x0, x); x1 = max(x1, x); y0 = min(y0, y); y1 = max(y1, y)
            }
            for i in 0..<n { ox[i] -= x0; oy[i] -= y0 }
            chartW[c] = max(x1 - x0, 1e-9); chartH[c] = max(y1 - y0, 1e-9)

            for k in fs..<fe {
                let f = Int(ch.chartFaces[k])
                for i in Int(m.faceStart[f])..<Int(m.faceStart[f + 1]) {
                    let l = Int(localOf[Int(m.faceVerts[i])])
                    cxy[2 * i] = Float(ox[l]); cxy[2 * i + 1] = Float(oy[l])
                }
            }
            for v in localVerts { localOf[Int(v)] = -1 }
        }
        if splitFaces > 0 {   // drop the dead charts
            var newId = [Int32](repeating: -1, count: ch.count)
            var n = 0
            for i in 0..<ch.count where !dead[i] { newId[i] = Int32(n); n += 1 }
            var start = [Int32](repeating: 0, count: n + 1), faces = [Int32](), w = [Double](), h = [Double](), a = [Double]()
            faces.reserveCapacity(m.faceCount)
            for i in 0..<ch.count where !dead[i] {
                for k in Int(ch.chartStart[i])..<Int(ch.chartStart[i + 1]) { faces.append(ch.chartFaces[k]) }
                start[Int(newId[i]) + 1] = Int32(faces.count)
                w.append(chartW[i]); h.append(chartH[i]); a.append(chartArea[i])
            }
            for f in 0..<m.faceCount { ch.chartOfFace[f] = newId[Int(ch.chartOfFace[f])] }
            ch.chartStart = start; ch.chartFaces = faces; ch.count = n
            chartW = w; chartH = h; chartArea = a
        }
    }

    static func signedArea2D(_ tris: [Int32], _ u: [Double], _ v: [Double]) -> Double {
        var s = 0.0
        var t = 0
        while t < tris.count {
            let a = Int(tris[t]), b = Int(tris[t + 1]), c = Int(tris[t + 2])
            s += 0.5 * ((u[b] - u[a]) * (v[c] - v[a]) - (u[c] - u[a]) * (v[b] - v[a]))
            t += 3
        }
        return s
    }

    /// True when every triangle keeps a positive area (after scaling the chart to its 3D area) and nothing is NaN.
    static func isFlipFree(_ tris: [Int32], _ u: [Double], _ v: [Double], _ pos: [Double], area3: Double, area2: Double, eps: Double = 1e-8) -> Bool {
        if !(area2 > 0) || !area2.isFinite { return false }
        let k2 = area3 / area2
        var t = 0
        while t < tris.count {
            let a = Int(tris[t]), b = Int(tris[t + 1]), c = Int(tris[t + 2])
            t += 3
            let a2 = 0.5 * ((u[b] - u[a]) * (v[c] - v[a]) - (u[c] - u[a]) * (v[b] - v[a]))
            if !a2.isFinite { return false }
            let e1 = SIMD3(pos[3 * b] - pos[3 * a], pos[3 * b + 1] - pos[3 * a + 1], pos[3 * b + 2] - pos[3 * a + 2])
            let e2 = SIMD3(pos[3 * c] - pos[3 * a], pos[3 * c + 1] - pos[3 * a + 1], pos[3 * c + 2] - pos[3 * a + 2])
            let a3 = 0.5 * simd_length(simd_cross(e1, e2))
            if a3 < 1e-20 { continue }
            if a2 * k2 <= eps * a3 { return false }
        }
        return true
    }

    /// LSCM with two pinned vertices; solves the normal equations with sparse Cholesky. false = failed.
    static func lscm(n: Int, tris: [Int32], pos: [Double], pinA: Int, pinB: Int,
                     ax: Double, ay: Double, bx: Double, by: Double, projX: [Double], projY: [Double],
                     ws: inout LSCMScratch, outU: inout [Double], outV: inout [Double]) -> Bool {
        // vertices that no mapped triangle touches (only skipped fan triangles) stay at their projection
        ws.used = [Bool](repeating: false, count: n)
        var q = 0
        while q < tris.count { ws.used[Int(tris[q])] = true; q += 1 }
        ws.fixedVal = [Double](repeating: 0, count: 2 * n)
        ws.freeIdx = [Int32](repeating: 0, count: 2 * n)
        var next: Int32 = 0
        for i in 0..<n {
            if i == pinA || i == pinB || !ws.used[i] {
                ws.freeIdx[2 * i] = -1; ws.freeIdx[2 * i + 1] = -1
                ws.fixedVal[2 * i] = projX[i]; ws.fixedVal[2 * i + 1] = projY[i]
            } else { ws.freeIdx[2 * i] = next; ws.freeIdx[2 * i + 1] = next + 1; next += 2 }
        }
        let m = Int(next)
        if m <= 0 { return false }
        ws.fixedVal[2 * pinA] = ax; ws.fixedVal[2 * pinA + 1] = ay
        ws.fixedVal[2 * pinB] = bx; ws.fixedVal[2 * pinB + 1] = by
        ws.rows.removeAll(keepingCapacity: true); ws.cols.removeAll(keepingCapacity: true); ws.vals.removeAll(keepingCapacity: true)
        ws.rhs = [Double](repeating: 0, count: m)

        var t = 0
        while t < tris.count {
            let ia = Int(tris[t]), ib = Int(tris[t + 1]), ic = Int(tris[t + 2])
            t += 3
            if ia == ib || ib == ic || ia == ic { continue }
            let p0 = SIMD3(pos[3 * ia], pos[3 * ia + 1], pos[3 * ia + 2])
            let p1 = SIMD3(pos[3 * ib], pos[3 * ib + 1], pos[3 * ib + 2])
            let p2 = SIMD3(pos[3 * ic], pos[3 * ic + 1], pos[3 * ic + 2])
            let e1 = p1 - p0, e2 = p2 - p0
            let nn = simd_cross(e1, e2)
            let nlen = simd_length(nn)
            let l1 = simd_length(e1)
            if nlen < 1e-18 || l1 < 1e-12 { continue }
            let ex = e1 / l1
            let ey = simd_cross(nn / nlen, ex)
            let x0 = 0.0, y0 = 0.0, x1 = l1, y1 = 0.0
            let x2 = simd_dot(e2, ex), y2 = simd_dot(e2, ey)
            let w = 1 / (2 * (0.5 * nlen).squareRoot())
            let al: [Double] = [y1 - y2, y2 - y0, y0 - y1]
            let be: [Double] = [x2 - x1, x0 - x2, x1 - x0]
            let vid = [ia, ib, ic]
            for row in 0..<2 {
                for j in 0..<3 {
                    let au = row == 0 ? w * al[j] : w * be[j]
                    let av = row == 0 ? -w * be[j] : w * al[j]
                    ws.rv[2 * j] = 2 * vid[j]; ws.rc[2 * j] = au
                    ws.rv[2 * j + 1] = 2 * vid[j] + 1; ws.rc[2 * j + 1] = av
                }
                var constant = 0.0
                var k = 0
                for q in 0..<6 {
                    let fidx = ws.freeIdx[ws.rv[q]]
                    if fidx < 0 { constant += ws.rc[q] * ws.fixedVal[ws.rv[q]] }
                    else { ws.fi[k] = Int(fidx); ws.fv[k] = ws.rc[q]; k += 1 }
                }
                for a in 0..<k {
                    ws.rhs[ws.fi[a]] -= ws.fv[a] * constant
                    for b in 0..<k where ws.fi[a] >= ws.fi[b] {
                        ws.rows.append(Int32(ws.fi[a])); ws.cols.append(Int32(ws.fi[b])); ws.vals.append(ws.fv[a] * ws.fv[b])
                    }
                }
            }
        }
        if ws.vals.isEmpty { return false }

        var attrs = SparseAttributes_t()
        attrs.kind = SparseSymmetric
        attrs.triangle = SparseLowerTriangle
        let nnz = ws.vals.count
        let mat = ws.rows.withUnsafeBufferPointer { r in
            ws.cols.withUnsafeBufferPointer { c in
                ws.vals.withUnsafeBufferPointer { v in
                    SparseConvertFromCoordinate(Int32(m), Int32(m), nnz, 1, attrs, r.baseAddress!, c.baseAddress!, v.baseAddress!)
                }
            }
        }
        let fac = SparseFactor(SparseFactorizationCholesky, mat)
        defer { SparseCleanup(fac); SparseCleanup(mat) }
        if fac.status != SparseStatusOK { return false }
        ws.rhs.withUnsafeMutableBufferPointer { b in
            SparseSolve(fac, DenseVector_Double(count: Int32(m), data: b.baseAddress!))
        }
        outU = [Double](repeating: 0, count: n); outV = [Double](repeating: 0, count: n)
        for i in 0..<n {
            let fu = ws.freeIdx[2 * i]
            if fu < 0 { outU[i] = ws.fixedVal[2 * i]; outV[i] = ws.fixedVal[2 * i + 1] }
            else { outU[i] = ws.rhs[Int(fu)]; outV[i] = ws.rhs[Int(fu) + 1] }
            if !outU[i].isFinite || !outV[i].isFinite { return false }
        }
        return true
    }

    // MARK: packing

    /// Profile ("tetris") skyline on a coarse cell grid. Charts are rasterised conservatively, dilated by the
    /// padding, and dropped in one of 4 rotations at the spot that ends lowest.
    static let packCell = 2

    struct Placement {
        var cx = [Int32](), cy = [Int32]()      // atlas cell of the dilated mask's top-left corner
        var rot = [UInt8]()                     // quarter turns
        var cols0 = [Int32](), rows0 = [Int32]() // un-dilated mask dims (cells), rotation 0
        var dilate = 0
        var scale = 1.0
    }

    struct PackScratch {
        var base = [UInt8](), tmp = [UInt8]()
        var bot = [Int32](), top = [Int32](), cmin = [Int32](), cmax = [Int32](), rmin = [Int32](), rmax = [Int32]()
        var sky = [Int32]()
    }

    static func packAtlas(_ mesh: PolyMesh, _ ch: Charts, _ cxy: [Float], _ cw: [Double], _ chh: [Double],
                          _ area: [Double], _ o: UnwrapOptions) -> Placement {
        let C = cw.count
        let cell = packCell
        let AC = max(1, o.size / cell), AR = AC
        let D = (o.padding + 2 * cell - 1) / (2 * cell)
        var order = [Int32](0..<Int32(C))
        order.sort { area[Int($0)] != area[Int($1)] ? area[Int($0)] > area[Int($1)] : $0 < $1 }
        var total = 0.0
        for a in area { total += a }
        var s = (0.7 * Double(o.size) * Double(o.size) / max(total, 1e-30)).squareRoot()
        var ws = PackScratch()
        ws.sky = [Int32](repeating: 0, count: AC)
        var cur = Placement()
        cur.cx = [Int32](repeating: 0, count: C); cur.cy = cur.cx
        cur.rot = [UInt8](repeating: 0, count: C)
        cur.cols0 = cur.cx; cur.rows0 = cur.cx; cur.dilate = D
        var best = cur
        var haveBest = false

        func tryPack(_ s: Double) -> Bool {
            for i in 0..<AC { ws.sky[i] = 0 }
            cur.scale = s
            let inv = s / Double(cell)
            for id in order {
                let c = Int(id)
                let cols0 = Int(cw[c] * inv) + 1, rows0 = Int(chh[c] * inv) + 1
                let dc = cols0 + 2 * D, dr = rows0 + 2 * D
                if (dc > AC || dr > AC) { return false }
                cur.cols0[c] = Int32(cols0); cur.rows0[c] = Int32(rows0)
                // rasterise
                let n = dc * dr
                if ws.base.count < n { ws.base = [UInt8](repeating: 0, count: n); ws.tmp = ws.base }
                // swap the scratch out of `ws`: two simultaneous mutable accesses to one struct break exclusivity
                var baseArr = [UInt8](), tmpArr = [UInt8]()
                swap(&baseArr, &ws.base); swap(&tmpArr, &ws.tmp)
                baseArr.withUnsafeMutableBufferPointer { baseBuf in
                tmpArr.withUnsafeMutableBufferPointer { tmpBuf in
                let base = baseBuf.baseAddress!, tmp = tmpBuf.baseAddress!
                for i in 0..<n { base[i] = 0 }
                let h = chh[c]
                let off = Double(D)
                for k in Int(ch.chartStart[c])..<Int(ch.chartStart[c + 1]) {
                    let f = Int(ch.chartFaces[k])
                    let fs = Int(mesh.faceStart[f]), fe = Int(mesh.faceStart[f + 1])
                    @inline(__always) func pt(_ i: Int) -> (Double, Double) {
                        (Double(cxy[2 * i]) * inv + off, (h - Double(cxy[2 * i + 1])) * inv + off)
                    }
                    for i in fs..<fe {
                        let p = pt(i)
                        let ix = min(max(Int(p.0), 0), dc - 1), iy = min(max(Int(p.1), 0), dr - 1)
                        base[iy * dc + ix] = 1
                    }
                    if fe - fs < 3 { continue }
                    let a = pt(fs)
                    for i in (fs + 1)..<(fe - 1) {
                        let b = pt(i), cc = pt(i + 1)
                        let det = (b.0 - a.0) * (cc.1 - a.1) - (b.1 - a.1) * (cc.0 - a.0)
                        let sg = det >= 0 ? 1.0 : -1.0
                        let x0 = min(max(Int(min(a.0, b.0, cc.0)), 0), dc - 1), x1 = min(max(Int(max(a.0, b.0, cc.0)), 0), dc - 1)
                        let y0 = min(max(Int(min(a.1, b.1, cc.1)), 0), dr - 1), y1 = min(max(Int(max(a.1, b.1, cc.1)), 0), dr - 1)
                        // edge half-planes e(x, y) = A x + B y + C >= 0 inside
                        let ea = -sg * (b.1 - a.1), eb = sg * (b.0 - a.0), ec = -(ea * a.0 + eb * a.1)
                        let fa = -sg * (cc.1 - b.1), fb = sg * (cc.0 - b.0), fc = -(fa * b.0 + fb * b.1)
                        let ga = -sg * (a.1 - cc.1), gb = sg * (a.0 - cc.0), gc = -(ga * cc.0 + gb * cc.1)
                        for y in y0...y1 {
                            for x in x0...x1 {
                                let fx = Double(x), fy = Double(y)
                                if ea * (ea > 0 ? fx + 1 : fx) + eb * (eb > 0 ? fy + 1 : fy) + ec < -1e-9 { continue }
                                if fa * (fa > 0 ? fx + 1 : fx) + fb * (fb > 0 ? fy + 1 : fy) + fc < -1e-9 { continue }
                                if ga * (ga > 0 ? fx + 1 : fx) + gb * (gb > 0 ? fy + 1 : fy) + gc < -1e-9 { continue }
                                base[y * dc + x] = 1
                            }
                        }
                    }
                }
                // dilate by D (separable): base -> tmp (horizontal) -> base (vertical)
                if D > 0 {
                    for y in 0..<dr {
                        for x in 0..<dc {
                            var v: UInt8 = 0
                            for xx in max(0, x - D)...min(dc - 1, x + D) where base[y * dc + xx] != 0 { v = 1; break }
                            tmp[y * dc + x] = v
                        }
                    }
                    for y in 0..<dr {
                        for x in 0..<dc {
                            var v: UInt8 = 0
                            for yy in max(0, y - D)...min(dr - 1, y + D) where tmp[yy * dc + x] != 0 { v = 1; break }
                            base[y * dc + x] = v
                        }
                    }
                }
                }}
                swap(&baseArr, &ws.base); swap(&tmpArr, &ws.tmp)
                // profiles of the 4 rotations
                let stride = max(dc, dr)
                if ws.bot.count < 4 * stride { ws.bot = [Int32](repeating: 0, count: 4 * stride); ws.top = ws.bot; ws.cmin = ws.bot; ws.cmax = ws.bot; ws.rmin = ws.bot; ws.rmax = ws.bot }
                // one pass for column and row extents; the 4 rotated profiles follow from them
                for i in 0..<dc { ws.cmin[i] = Int32.max; ws.cmax[i] = -1 }
                for j in 0..<dr { ws.rmin[j] = Int32.max; ws.rmax[j] = -1 }
                for j in 0..<dr {
                    for i in 0..<dc where ws.base[j * dc + i] != 0 {
                        if Int32(j) < ws.cmin[i] { ws.cmin[i] = Int32(j) }
                        ws.cmax[i] = Int32(j)
                        if Int32(i) < ws.rmin[j] { ws.rmin[j] = Int32(i) }
                        ws.rmax[j] = Int32(i)
                    }
                }
                for i in 0..<dc {
                    let lo = ws.cmin[i], hi = ws.cmax[i]
                    if hi < 0 {
                        ws.bot[i] = Int32.max; ws.top[i] = 0
                        ws.bot[2 * stride + dc - 1 - i] = Int32.max; ws.top[2 * stride + dc - 1 - i] = 0
                    } else {
                        ws.bot[i] = lo; ws.top[i] = hi + 1
                        ws.bot[2 * stride + dc - 1 - i] = Int32(dr) - (hi + 1); ws.top[2 * stride + dc - 1 - i] = Int32(dr) - lo
                    }
                }
                for j in 0..<dr {
                    let lo = ws.rmin[j], hi = ws.rmax[j]
                    let c1 = stride + dr - 1 - j, c3 = 3 * stride + j
                    if hi < 0 {
                        ws.bot[c1] = Int32.max; ws.top[c1] = 0; ws.bot[c3] = Int32.max; ws.top[c3] = 0
                    } else {
                        ws.bot[c1] = lo; ws.top[c1] = hi + 1
                        ws.bot[c3] = Int32(dc) - (hi + 1); ws.top[c3] = Int32(dc) - lo
                    }
                }
                // placement: lowest (y + rows), then y, then x (raw pointers: this scan is the packer's hot loop)
                var bk = -1, bx = 0, by = 0, bscore = Int.max
                ws.sky.withUnsafeBufferPointer { sky in
                ws.bot.withUnsafeBufferPointer { bot in
                    for k in 0..<4 {
                        let pc = k & 1 == 0 ? dc : dr, pr = k & 1 == 0 ? dr : dc
                        if pc > AC || pr > AR { continue }
                        let pb = bot.baseAddress! + k * stride
                        for x in 0...(AC - pc) {
                            var y = 0
                            var j = 0
                            let ps = sky.baseAddress! + x
                            while j < pc {
                                let bj = pb[j]
                                if bj != Int32.max {
                                    let v = Int(ps[j]) - Int(bj)
                                    if v > y { y = v; if y + pr > bscore { break } }
                                }
                                j += 1
                            }
                            let score = y + pr
                            if score > AR { continue }
                            if score < bscore || (score == bscore && (y < by || (y == by && x < bx))) {
                                bscore = score; bk = k; bx = x; by = y
                            }
                        }
                    }
                }}
                if bk < 0 { return false }
                let pc = bk & 1 == 0 ? dc : dr
                for j in 0..<pc {
                    let b = ws.bot[bk * stride + j]
                    if b == Int32.max { continue }
                    let t = Int32(by) + ws.top[bk * stride + j]
                    if t > ws.sky[bx + j] { ws.sky[bx + j] = t }
                }
                cur.cx[c] = Int32(bx); cur.cy[c] = Int32(by); cur.rot[c] = UInt8(bk)
            }
            return true
        }

        // shrink (x0.9) until it fits or grow (x1.15) until it misses, then bisect to 1.5 %
        var lo = 0.0, hi = 0.0
        for _ in 0..<60 {
            if tryPack(s) {
                best = cur; haveBest = true; lo = s
                if hi > 0 { if hi / lo < 1.015 { break }; s = (lo * hi).squareRoot() } else { s *= 1.15 }
            } else {
                hi = s
                if lo > 0 { if hi / lo < 1.015 { break }; s = (lo * hi).squareRoot() } else { s *= 0.9 }
            }
        }
        if !haveBest { best.scale = s }
        return best
    }

    // MARK: measure

    static func measure(_ m: PolyMesh, _ fd: FaceData, _ layout: UVLayout, _ report: inout UnwrapReport) {
        var a3 = [Double](), auv = [Double](), sig = [Double]()
        a3.reserveCapacity(m.faceVerts.count); auv.reserveCapacity(m.faceVerts.count); sig.reserveCapacity(m.faceVerts.count)
        var flipped = 0
        for f in 0..<m.faceCount {
            let s = Int(m.faceStart[f]), e = Int(m.faceStart[f + 1])
            if e - s < 3 { continue }
            let p0 = SIMD3<Double>(SIMD3<Float>(m.position(Int(m.faceVerts[s]))))
            let q0 = SIMD2<Double>(Double(layout.uvs[2 * s]), 1 - Double(layout.uvs[2 * s + 1]))
            for i in (s + 1)..<(e - 1) {
                let p1 = SIMD3<Double>(SIMD3<Float>(m.position(Int(m.faceVerts[i]))))
                let p2 = SIMD3<Double>(SIMD3<Float>(m.position(Int(m.faceVerts[i + 1]))))
                let q1 = SIMD2<Double>(Double(layout.uvs[2 * i]), 1 - Double(layout.uvs[2 * i + 1]))
                let q2 = SIMD2<Double>(Double(layout.uvs[2 * i + 2]), 1 - Double(layout.uvs[2 * i + 3]))
                let e1 = p1 - p0, e2 = p2 - p0
                let nn = simd_cross(e1, e2)
                let nlen = simd_length(nn)
                let ar3 = 0.5 * nlen
                let d1 = q1 - q0, d2 = q2 - q0
                let det = d1.x * d2.y - d1.y * d2.x
                // tiny and inverted (non-convex quad) fan triangles are excluded, as in the chart flip check
                if Float(ar3) < fd.minTriArea || simd_dot(nn, SIMD3<Double>(fd.normal[f])) <= 0 { continue }
                if det <= 0 { flipped += 1 }
                let l1 = simd_length(e1)
                if l1 < 1e-18 { continue }
                let ex = e1 / l1
                let ey = simd_cross(nn / nlen, ex)
                let x2 = simd_dot(e2, ex), y2 = simd_dot(e2, ey)
                if abs(y2) < 1e-18 { continue }
                let j00 = d1.x / l1, j10 = d1.y / l1
                let j01 = (-d1.x * x2 + d2.x * l1) / (l1 * y2), j11 = (-d1.y * x2 + d2.y * l1) / (l1 * y2)
                let S = ((j00 + j11) * (j00 + j11) + (j10 - j01) * (j10 - j01)).squareRoot()
                let D = ((j00 - j11) * (j00 - j11) + (j10 + j01) * (j10 + j01)).squareRoot()
                let smax = (S + D) / 2, smin = abs(S - D) / 2
                a3.append(ar3); auv.append(abs(det) / 2)
                sig.append(smin > 1e-12 ? smax / smin : 1e6)
            }
        }
        var t3 = 0.0, tuv = 0.0
        for i in 0..<a3.count { t3 += a3[i]; tuv += auv[i] }
        var ang = 0.0, ard = 0.0
        if t3 > 0 && tuv > 0 {
            let ratio = tuv / t3
            for i in 0..<a3.count {
                ang += a3[i] * sig[i]
                let r = auv[i] / a3[i] / ratio
                ard += a3[i] * (r > 0 ? min(max(r, 1 / r), 10) : 10)
            }
            ang /= t3; ard /= t3
        }
        report.flippedTriangles = flipped
        report.fill = tuv
        report.angleDistortion = ang
        report.areaDistortion = ard
    }
}
