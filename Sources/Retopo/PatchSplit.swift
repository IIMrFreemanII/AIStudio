import Foundation
import simd

// Patch layout, the split pass: regions that are not four-sided get walls (edge paths inside them) or forced
// corners, then everything is flood-filled and analysed again with the forced corners. A failed region is left as
// it is. One region's work: PatchSplitRegion.swift (disks), PatchSplitShell.swift (closed shells, annuli).

extension PatchPartitioner {
    func heapLess(_ a: Int, _ b: Int) -> Bool {
        heapD[a] != heapD[b] ? heapD[a] < heapD[b] : heapV[a] < heapV[b]
    }
    mutating func heapPush(_ d: Float, _ v: Int32) {
        heapD.append(d); heapV.append(v)
        var i = heapD.count - 1
        while i > 0 {
            let p = (i - 1) / 2
            if !heapLess(i, p) { break }
            heapD.swapAt(i, p); heapV.swapAt(i, p)
            i = p
        }
    }
    mutating func heapPop() -> (Float, Int32) {
        let top = (heapD[0], heapV[0])
        let last = heapD.count - 1
        heapD[0] = heapD[last]; heapV[0] = heapV[last]
        heapD.removeLast(); heapV.removeLast()
        var i = 0
        let n = heapD.count
        while true {
            let l = 2 * i + 1, rr = l + 1
            var m = i
            if l < n && heapLess(l, m) { m = l }
            if rr < n && heapLess(rr, m) { m = rr }
            if m == i { break }
            heapD.swapAt(i, m); heapV.swapAt(i, m)
            i = m
        }
        return top
    }
    /// Appends the neighbours of v along edges of triangles of region r to `nbuf` (duplicates possible).
    mutating func regionNeighbors(_ v: Int, _ r: Int32) {
        let c0 = vcorner[v]
        if c0 < 0 { return }
        var c = c0
        var open = false
        var n = 0
        while n < 256 {
            if triRegion[Int(c) / 3] == r { nbuf.append(tris[Int(TriMesh.next(c))]); nbuf.append(tris[Int(TriMesh.prev(c))]) }
            let o = opp[Int(TriMesh.next(c))]
            if o < 0 { open = true; break }
            c = TriMesh.next(o)
            if c == c0 { break }
            n += 1
        }
        if open {
            var u = c0
            n = 0
            while n < 256 {
                let o = opp[Int(TriMesh.prev(u))]
                if o < 0 { break }
                u = TriMesh.prev(o)
                if triRegion[Int(u) / 3] == r { nbuf.append(tris[Int(TriMesh.next(u))]); nbuf.append(tris[Int(TriMesh.prev(u))]) }
                n += 1
            }
        }
    }
    /// Dijkstra over region r's edges. Boundary vertices (stamped `vBound`) and blocked ones (`vBlock`) are not
    /// entered, except targets (`vTarget`). Stops at the first target popped (returned); -1 = none reached.
    mutating func dijkstra(_ r: Int32, _ sources: [Int32], stopAtTarget: Bool) -> Int32 {
        dN += 1
        heapD.removeAll(keepingCapacity: true); heapV.removeAll(keepingCapacity: true)
        for s in sources { dist[Int(s)] = 0; dseen[Int(s)] = dN; prevV[Int(s)] = -1; heapPush(0, s) }
        while !heapD.isEmpty {
            let (d, v) = heapPop()
            if d > dist[Int(v)] { continue }
            if stopAtTarget && vTarget[Int(v)] == targetN { return v }
            nbuf.removeAll(keepingCapacity: true)
            regionNeighbors(Int(v), r)
            let pv = S.pos[Int(v)]
            for w32 in nbuf {
                let w = Int(w32)
                if vBlock[w] == blockN { continue }
                if vBound[w] == boundN && vTarget[w] != targetN { continue }
                let nd = d + length(S.pos[w] - pv)
                if dseen[w] != dN || nd < dist[w] { dist[w] = nd; dseen[w] = dN; prevV[w] = v; heapPush(nd, w32) }
            }
        }
        return -1
    }
    /// The corner whose opposite edge is (a, b), -1 if they share no edge.
    func edgeCorner(_ a: Int32, _ b: Int32) -> Int32 {
        let c0 = vcorner[Int(a)]
        if c0 < 0 { return -1 }
        var c = c0
        var n = 0
        var open = false
        while n < 256 {
            if tris[Int(TriMesh.next(c))] == b { return TriMesh.prev(c) }
            if tris[Int(TriMesh.prev(c))] == b { return TriMesh.next(c) }
            let o = opp[Int(TriMesh.next(c))]
            if o < 0 { open = true; break }
            c = TriMesh.next(o)
            if c == c0 { break }
            n += 1
        }
        if open {
            var u = c0
            n = 0
            while n < 256 {
                let o = opp[Int(TriMesh.prev(u))]
                if o < 0 { break }
                u = TriMesh.prev(o)
                if tris[Int(TriMesh.next(u))] == b { return TriMesh.prev(u) }
                if tris[Int(TriMesh.prev(u))] == b { return TriMesh.next(u) }
                n += 1
            }
        }
        return -1
    }
    // walls placed for the region being worked on, so a failure can lift them again
    mutating func placeWall(_ a: Int32, _ b: Int32) -> Bool {
        let c = edgeCorner(a, b)
        if c < 0 { return false }
        let o = opp[Int(c)]
        wallC.append(c); wallOldC.append(owner[Int(c)]); wallOldO.append(o >= 0 ? owner[Int(o)] : -1)
        owner[Int(c)] = wallMark
        if o >= 0 { owner[Int(o)] = wallMark }
        return true
    }
    mutating func liftWalls() {
        for i in stride(from: wallC.count - 1, through: 0, by: -1) {
            let c = wallC[i]
            owner[Int(c)] = wallOldC[i]
            let o = opp[Int(c)]
            if o >= 0 { owner[Int(o)] = wallOldO[i] }
        }
        wallC.removeAll(keepingCapacity: true); wallOldC.removeAll(keepingCapacity: true); wallOldO.removeAll(keepingCapacity: true)
    }
    /// Labels region r's triangles by connected component through uncrossed edges (ltag); returns the count.
    mutating func labelComponents(_ r: Int) -> Int {
        lN += 1
        var comps = 0
        for ti in Int(rtStart[r])..<Int(rtStart[r + 1]) {
            let t0 = Int(rtList[ti])
            if lseen[t0] == lN { continue }
            lseen[t0] = lN; ltag[t0] = Int32(comps)
            stack.append(Int32(t0))
            while let t32 = stack.popLast() {
                let t = Int(t32)
                for k in 0..<3 {
                    let c = 3 * t + k
                    let o = opp[c]
                    if o < 0 || owner[c] >= 0 { continue }
                    let g = Int(o) / 3
                    if lseen[g] != lN && triRegion[g] == Int32(r) { lseen[g] = lN; ltag[g] = Int32(comps); stack.append(Int32(g)) }
                }
            }
            comps += 1
        }
        return comps
    }
    func pathBack(_ end: Int32) -> [Int32] {
        var p = [end]
        var v = end
        while prevV[Int(v)] >= 0 { v = prevV[Int(v)]; p.append(v) }
        p.reverse()
        return p       // from the source to `end`
    }
    mutating func stampLoop(_ V: [Int32]) { for v in V { vBound[Int(v)] = boundN } }

    /// Longer ÷ shorter opposite side, the worse axis, of a four-cornered loop (positions in `cum`).
    func loopImbalance(_ a: Int, _ m: Int, _ cs: [Int]) -> Float {
        if cs.count != 4 { return 1 }
        var cumL = [Float](repeating: 0, count: m + 1)
        for i in 0..<m { cumL[i + 1] = cumL[i] + length(S.pos[Int(loopVerts[a + (i + 1) % m])] - S.pos[Int(loopVerts[a + i])]) }
        var side = [Float](repeating: 0, count: 4)
        for q in 0..<4 {
            let s0 = cs[q], e0 = cs[(q + 1) % 4] + (q == 3 ? m : 0)
            side[q] = e0 <= m ? cumL[e0] - cumL[s0] : cumL[m] - cumL[s0] + cumL[e0 - m]
        }
        func ratio(_ x: Float, _ y: Float) -> Float { max(x, y) / max(min(x, y), 1e-12) }
        return max(ratio(side[0], side[2]), ratio(side[1], side[3]))
    }

    mutating func splitPass() {
        for phase in 0..<2 {
        balancePass = phase == 1
        for outer in 0..<(phase == 0 ? 5 : 1) {
        for _ in 0..<(phase == 0 ? 4 : 1) {
            let Rn = Int(count)
            // region triangle lists
            rtStart = [Int32](repeating: 0, count: Rn + 1)
            for t in 0..<nT { rtStart[Int(triRegion[t]) + 1] += 1 }
            for r in 0..<Rn { rtStart[r + 1] += rtStart[r] }
            rtList = [Int32](repeating: 0, count: nT)
            var rfill = Array(rtStart[0..<Rn])
            for t in 0..<nT { let r = Int(triRegion[t]); rtList[Int(rfill[r])] = Int32(t); rfill[r] += 1 }

            pending.removeAll(keepingCapacity: true)
            handled = [Bool](repeating: false, count: Rn)
            progressed = false

            for r in 0..<Rn where valid[r] == 0 || (balancePass && loopsOf[r] == 1 && loopStart[r + 1] > loopStart[r]
                                                   && loopImbalance(Int(loopStart[r]), Int(loopStart[r + 1] - loopStart[r]),
                                                                    cornIdx[Int(cornStart[r])..<Int(cornStart[r + 1])].map { Int($0) }) > PatchTracer.splitImbalance) {
                splitRegion(r)
            }
            if !progressed { break }
            // carry the forced corners of regions that were not touched
            for r in 0..<Rn where !handled[r] && r < fixedByRegion.count {
                if let f = fixedByRegion[r] { pending.append((rtList[Int(rtStart[r])], f)) }
            }
            floodFill()
            fixedByRegion = [[Int32]?](repeating: nil, count: Int(count))
            for p in pending { fixedByRegion[Int(triRegion[Int(p.seed)])] = p.corners }
            analyze()
        }
        // A small region that still is no quad (a thin leftover no split can reach) is merged into the neighbour it
        // shares most boundary with, and the split runs again.
        do {
            let Rn = Int(count)
            var small = [Bool](repeating: false, count: Rn)
            var anySmall = false
            for r in 0..<Rn {
                // invalid regions, and valid ones too lopsided to grid well (slivers a split left behind)
                if valid[r] == 0 && loopsOf[r] != 0 {
                    small[r] = true; anySmall = true
                } else if outer < 3 && valid[r] != 0 && loopsOf[r] == 1 && loopStart[r + 1] > loopStart[r]
                            && loopImbalance(Int(loopStart[r]), Int(loopStart[r + 1] - loopStart[r]),
                                             cornIdx[Int(cornStart[r])..<Int(cornStart[r + 1])].map { Int($0) }) > PatchTracer.mergeImbalance {
                    small[r] = true; anySmall = true
                }
            }
            if !anySmall || outer == 4 || phase == 1 { break }
            var shared = [UInt64: Int32]()
            var firstTri = [Int32](repeating: -1, count: Rn)
            for t in 0..<nT {
                let r = Int(triRegion[t])
                if firstTri[r] < 0 { firstTri[r] = Int32(t) }
                if !small[r] { continue }
                for k in 0..<3 {
                    let o = opp[3 * t + k]
                    if o < 0 { continue }
                    let n = Int(triRegion[Int(o) / 3])
                    if n != r { shared[UInt64(r) << 32 | UInt64(n), default: 0] += 1 }
                }
            }
            var bestN = [Int32](repeating: -1, count: Rn), bestC = [Int32](repeating: 0, count: Rn)
            for (key, c) in shared.sorted(by: { $0.key < $1.key }) {
                let r = Int(key >> 32), n = Int32(key & 0xFFFF_FFFF)
                if c > bestC[r] { bestC[r] = c; bestN[r] = n }
            }
            var dropFixed = [Bool](repeating: false, count: Rn)
            var any = false
            for t in 0..<nT {
                let r = Int(triRegion[t])
                if !small[r] || bestN[r] < 0 { continue }
                for k in 0..<3 {
                    let c = 3 * t + k
                    let o = opp[c]
                    if o >= 0 && triRegion[Int(o) / 3] == bestN[r] && owner[c] >= 0 {
                        owner[c] = -1; owner[Int(o)] = -1; any = true
                        if !dropFixed[r] { mergedLeftoverCount += 1 }
                        dropFixed[r] = true; dropFixed[Int(bestN[r])] = true
                    }
                }
            }
            if !any { break }
            pending.removeAll(keepingCapacity: true)
            for r in 0..<Rn where !dropFixed[r] && r < fixedByRegion.count {
                if let f = fixedByRegion[r] { pending.append((firstTri[r], f)) }
            }
            floodFill()
            fixedByRegion = [[Int32]?](repeating: nil, count: Int(count))
            for p in pending { fixedByRegion[Int(triRegion[Int(p.seed)])] = p.corners }
            analyze()
        }
        }
        }
        report.splitRegions = splitCount
        report.cutAnnuli = annulusCount
        report.cutShells = cutShellCount
        report.mergedLeftovers = mergedLeftoverCount
        report.paddedCorners = padded
        report.droppedCorners = dropped
    }

    /// One region that is not four-sided (or, in the balance pass, a lopsided quad): queue its pieces' corners in
    /// `pending` and mark it handled, or leave it as it is.
    mutating func splitRegion(_ r: Int) {
        if loopsOf[r] == 1 && loopStart[r + 1] > loopStart[r] {
            splitDisk(r)
        } else if loopsOf[r] == 0 {
            cutShell(r)
        } else if loopsOf[r] >= 2 && loopsOf[r] <= 8 {
            cutAnnulus(r)
        }
    }
}
