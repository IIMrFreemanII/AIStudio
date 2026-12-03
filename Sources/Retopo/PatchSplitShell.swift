import Foundation
import simd

extension PatchPartitioner {
    mutating func cutShell(_ r: Int) {
        // closed shell (a whole component with no walls): cut it along the boundary of the set of
        // triangles within half the largest distance of a seed. The seed is one vertex for a sphere-like
        // shell, and the shortest non-separating cycle (tree-cotree) for a torus-like one; the two curves
        // of the level set split a torus into two annuli, a sphere into two disks.
        let tA = Int(rtStart[r]), tB = Int(rtStart[r + 1])
        if tB - tA < 8 { return }
        posN += 1
        var vCount = 0
        for ti in tA..<tB {
            let t = Int(rtList[ti])
            for kk in 0..<3 { let v = Int(tris[3 * t + kk]); if posSeen[v] != posN { posSeen[v] = posN; vCount += 1 } }
        }
        let g4 = 4 - 2 * vCount + (tB - tA)          // 4 × genus
        if g4 < 0 || g4 % 4 != 0 { fails["shell genus", default: 0] += 1; return }
        let genus = g4 / 4
        boundN += 1
        var seeds = [Int32]()
        let firstV = tris[3 * Int(rtList[tA])]
        if genus == 0 {
            seeds = [firstV]
        } else {
            // shortest fundamental cycle of a shortest-path tree + dual cotree, over a few roots
            var roots = [firstV]
            var bestCycle = [Int32](), bestLen = Float.infinity
            var rootIndex = 0
            while rootIndex < roots.count {
                let root = roots[rootIndex]; rootIndex += 1
                blockN += 1; targetN += 1
                _ = dijkstra(Int32(r), [root], stopAtTarget: false)
                let dN0 = dN
                if rootIndex <= 2 {       // next root: the farthest vertex from this one
                    var far = root, fd: Float = -1
                    for ti in tA..<tB {
                        let t = Int(rtList[ti])
                        for kk in 0..<3 {
                            let v = tris[3 * t + kk]
                            if dseen[Int(v)] == dN0 && (dist[Int(v)] > fd || (dist[Int(v)] == fd && v < far)) { fd = dist[Int(v)]; far = v }
                        }
                    }
                    roots.append(far)
                }
                var treeList = [Int32](), coList = [Int32]()
                for ti in tA..<tB {
                    let t = Int(rtList[ti])
                    for kk in 0..<3 {
                        let v = tris[3 * t + kk]
                        let pv = prevV[Int(v)]
                        if v == root || pv < 0 || dseen[Int(v)] != dN0 { continue }
                        let c = edgeCorner(v, pv)
                        if c >= 0 && edgeTree[Int(c)] == 0 {
                            edgeTree[Int(c)] = 1; treeList.append(c)
                            let o = opp[Int(c)]
                            if o >= 0 { edgeTree[Int(o)] = 1; treeList.append(o) }
                        }
                    }
                }
                cN += 1
                let t0 = rtList[tA]
                cseen[Int(t0)] = cN
                stack.removeAll(keepingCapacity: true)
                stack.append(t0)
                while let t32 = stack.popLast() {
                    let t = Int(t32)
                    for kk in 0..<3 {
                        let c = 3 * t + kk
                        let o = opp[c]
                        if o < 0 || edgeTree[c] != 0 { continue }
                        let gt = Int(o) / 3
                        if cseen[gt] != cN { cseen[gt] = cN; edgeCo[c] = 1; edgeCo[Int(o)] = 1; coList.append(Int32(c)); coList.append(o); stack.append(Int32(gt)) }
                    }
                }
                for ti in tA..<tB {
                    let t = Int(rtList[ti])
                    for kk in 0..<3 {
                        let c = 3 * t + kk
                        let o = opp[c]
                        if o < 0 || c > Int(o) || edgeTree[c] != 0 || edgeCo[c] != 0 { continue }
                        let u = tris[Int(TriMesh.next(Int32(c)))], w = tris[Int(TriMesh.prev(Int32(c)))]
                        ancN += 1
                        var x = u
                        vAnc[Int(x)] = ancN
                        while prevV[Int(x)] >= 0 { x = prevV[Int(x)]; vAnc[Int(x)] = ancN }
                        var y = w
                        var pathW = [w]
                        while vAnc[Int(y)] != ancN && prevV[Int(y)] >= 0 { y = prevV[Int(y)]; pathW.append(y) }
                        if vAnc[Int(y)] != ancN { continue }
                        let lca = y
                        var cyc = [Int32]()
                        var z = u
                        cyc.append(z)
                        while z != lca { z = prevV[Int(z)]; cyc.append(z) }
                        for v in pathW.dropLast().reversed() { cyc.append(v) }
                        var len = length(S.pos[Int(u)] - S.pos[Int(w)])
                        for i in 1..<cyc.count { len += length(S.pos[Int(cyc[i])] - S.pos[Int(cyc[i - 1])]) }
                        if len < bestLen { bestLen = len; bestCycle = cyc }
                    }
                }
                for c in treeList { edgeTree[Int(c)] = 0 }
                for c in coList { edgeCo[Int(c)] = 0 }
            }
            seeds = bestCycle
        }
        if seeds.isEmpty { fails["shell cycle", default: 0] += 1; return }
        blockN += 1; targetN += 1
        _ = dijkstra(Int32(r), seeds, stopAtTarget: false)
        var dmax: Float = 0
        for ti in tA..<tB {
            let t = Int(rtList[ti])
            for kk in 0..<3 { let v = Int(tris[3 * t + kk]); if dseen[v] == dN && dist[v] > dmax { dmax = dist[v] } }
        }
        if dmax <= 0 { fails["shell flat", default: 0] += 1; return }
        let level = dmax / 2
        for ti in tA..<tB {
            let t = Int(rtList[ti])
            var inside: UInt8 = 1
            for kk in 0..<3 { let v = Int(tris[3 * t + kk]); if dseen[v] != dN || dist[v] > level { inside = 0 } }
            tflag[t] = inside
        }
        wallC.removeAll(keepingCapacity: true); wallOldC.removeAll(keepingCapacity: true); wallOldO.removeAll(keepingCapacity: true)
        for ti in tA..<tB {
            let t = Int(rtList[ti])
            for kk in 0..<3 {
                let c = 3 * t + kk
                let o = opp[c]
                if o < 0 || c > Int(o) || tflag[t] == tflag[Int(o) / 3] { continue }
                wallC.append(Int32(c)); wallOldC.append(owner[c]); wallOldO.append(owner[Int(o)])
                owner[c] = wallMark; owner[Int(o)] = wallMark
            }
        }
        if labelComponents(r) != 2 { fails["shell comps", default: 0] += 1; liftWalls(); return }
        handled[r] = true; progressed = true
        cutShellCount += 1
    }

    mutating func cutAnnulus(_ r: Int) {
        // two or more loops: two cuts from the longest loop to one other loop separate the region in two
        // (an annulus gives two disks; a region with more holes gives a disk and a region with fewer)
        var loopsHE = [[Int32]](), loopsV = [[Int32]]()
        var vis = Set<Int32>()
        for bi in Int(bStartG[r])..<Int(bStartG[r + 1]) {
            let h = bCornerG[bi]
            if vis.contains(h) { continue }
            var he = [Int32]()
            var c = h
            repeat { vis.insert(c); he.append(c); c = succ(c, Int32(r)) } while c != h && he.count <= bCornerG.count
            loopsHE.append(he); loopsV.append(he.map { tris[Int(TriMesh.next($0))] })
        }
        if loopsHE.count < 2 || loopsHE.contains(where: { $0.count < 3 }) { fails["ann loops", default: 0] += 1; return }
        func perimeter(_ V: [Int32]) -> Float {
            var s: Float = 0
            for i in 0..<V.count { s += length(S.pos[Int(V[(i + 1) % V.count])] - S.pos[Int(V[i])]) }
            return s
        }
        var ai = 0
        var bestPer: Float = -1
        for (li, lv) in loopsV.enumerated() { let pr = perimeter(lv); if pr > bestPer { bestPer = pr; ai = li } }
        let A = loopsV[ai], HEA = loopsHE[ai]
        boundN += 1
        for lv in loopsV { stampLoop(lv) }
        blockN += 1; targetN += 1
        for (li, lv) in loopsV.enumerated() where li != ai { for v in lv { vTarget[Int(v)] = targetN } }
        let hit1 = dijkstra(Int32(r), A, stopAtTarget: true)
        if hit1 < 0 { fails["ann cut1", default: 0] += 1; return }
        let cut1 = pathBack(hit1)
        var bi0 = 0
        for (li, lv) in loopsV.enumerated() where li != ai && lv.contains(hit1) { bi0 = li }
        let B = loopsV[bi0]
        let aS = cut1.first!, bS = cut1.last!
        guard let aSi = A.firstIndex(of: aS) else { return }
        // vertex on A half the loop's arc length away from aS
        var cumA = [Float](repeating: 0, count: A.count + 1)
        for i in 0..<A.count { cumA[i + 1] = cumA[i] + length(S.pos[Int(A[(i + 1) % A.count])] - S.pos[Int(A[i])]) }
        var cands = [(Float, Int)]()
        for j in 1..<A.count {
            let jj = (aSi + j) % A.count
            let arc = jj >= aSi ? cumA[jj] - cumA[aSi] : cumA[A.count] - cumA[aSi] + cumA[jj]
            cands.append((abs(arc - cumA[A.count] / 2), jj))
        }
        cands.sort { $0.0 != $1.0 ? $0.0 < $1.0 : $0.1 < $1.1 }
        var cutDone = false
        for (_, a2i) in cands.prefix(12) where !cutDone {
            let a2 = A[a2i]
            blockN += 1
            for v in cut1 { vBlock[Int(v)] = blockN }
            if vBlock[Int(a2)] == blockN { continue }
            targetN += 1
            for v in B where v != bS { vTarget[Int(v)] = targetN }
            let hit2 = dijkstra(Int32(r), [a2], stopAtTarget: true)
            if hit2 < 0 { continue }
            let cut2 = pathBack(hit2)
            let b2 = cut2.last!
            wallC.removeAll(keepingCapacity: true); wallOldC.removeAll(keepingCapacity: true); wallOldO.removeAll(keepingCapacity: true)
            var ok = true
            for j in 0..<(cut1.count - 1) where ok { ok = placeWall(cut1[j], cut1[j + 1]) }
            for j in 0..<(cut2.count - 1) where ok { ok = placeWall(cut2[j], cut2[j + 1]) }
            if !ok { liftWalls(); continue }
            if labelComponents(r) != 2 { liftWalls(); continue }
            // the corners already on the loops go to the piece their half-edge lies in
            var lists = [[Int32]](repeating: [aS, a2, bS, b2], count: 2)
            var seeds = [Int32](repeating: -1, count: 2)
            for ti in Int(rtStart[r])..<Int(rtStart[r + 1]) {
                let t = Int(rtList[ti])
                if seeds[Int(ltag[t])] < 0 { seeds[Int(ltag[t])] = Int32(t) }
            }
            var lab = [UInt8]()
            for (V, HE) in zip(loopsV, loopsHE) where V.count >= 4 {
                let cs = detectCorners(HE, V, fixed: nil, label: &lab).corners
                for ci in cs {
                    let comp = Int(ltag[Int(HE[ci]) / 3])
                    lists[comp].append(V[ci])
                }
            }
            if seeds[0] < 0 || seeds[1] < 0 { liftWalls(); continue }
            pending.append((seeds[0], lists[0])); pending.append((seeds[1], lists[1]))
            handled[r] = true; progressed = true
            annulusCount += 1
            cutDone = true
        }
        if !cutDone { fails["ann cut2", default: 0] += 1 }
    }
}
