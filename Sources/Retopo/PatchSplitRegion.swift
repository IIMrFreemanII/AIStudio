import Foundation
import simd

extension PatchPartitioner {
    /// A disk region (one boundary loop) that is not four-sided, or a forced split of a lopsided quad: accept or fix
    /// its corners (drop, pad), cut a four-cornered piece off, or split it at a centre into k four-sided pieces.
    mutating func splitDisk(_ r: Int) {
        let forced = valid[r] != 0
        let a = Int(loopStart[r]), m = Int(loopStart[r + 1]) - a
        let V = Array(loopVerts[a..<(a + m)]), HE = Array(loopHE[a..<(a + m)])
        var corners = cornIdx[Int(cornStart[r])..<Int(cornStart[r + 1])].map { Int($0) }
        var k = corners.count
        // cumulative arc length along the loop (cum[i] = length from V[0] to V[i])
        var cum = [Float](repeating: 0, count: m + 1)
        for i in 0..<m { cum[i + 1] = cum[i] + length(S.pos[Int(V[(i + 1) % m])] - S.pos[Int(V[i])]) }
        let perim = cum[m]
        func isPole(_ i: Int) -> Bool {
            for d in -3...3 where singVertex[Int(V[(i + d + m) % m])] >= 0 { return true }
            return false
        }
        func imbalance(_ cs: [Int]) -> Float { loopImbalance(a, m, cs) }
        if k == 4 && !forced && imbalance(corners) <= PatchTracer.acceptImbalance {
            // four corners that failed the turn test: accept them as they are
            pending.append((HE[0] / 3, corners.map { V[$0] }))
            handled[r] = true; progressed = true
            fails["k4 accepted", default: 0] += 1
            return
        }
        // two corners one edge apart leave no room for a midpoint: keep the pole one (or the first)
        var cleanDrops = 0
        if !forced {
            var pole = corners.map { isPole($0) }
            var ci = 0
            while corners.count > 1 && ci < corners.count {
                let nx = (ci + 1) % corners.count
                let gap = (corners[nx] - corners[ci] + m) % m
                if gap < 2 {
                    let drop = (pole[ci] && !pole[nx]) ? nx : ci
                    corners.remove(at: drop); pole.remove(at: drop)
                    cleanDrops += 1
                    ci = 0
                } else { ci += 1 }
            }
            k = corners.count
        }
        if k == 4 && !forced && imbalance(corners) <= PatchTracer.acceptImbalance {
            pending.append((HE[0] / 3, corners.map { V[$0] }))
            dropped += cleanDrops
            handled[r] = true; progressed = true
            return
        }
        if k <= 2 {
            // pad to four: halve the longest arc until there are four corners
            var cs = corners
            if cs.isEmpty { cs = [0] }
            var failed = false
            while cs.count < 4 && !failed {
                var bestA = -1, bestLen: Float = -1
                for j in 0..<cs.count {
                    let s0 = cs[j], e0 = cs[(j + 1) % cs.count] + (j + 1 == cs.count ? m : 0)
                    let len = cum[min(e0, m)] + (e0 > m ? perim + cum[e0 - m] - perim : 0) - cum[s0]
                    let l2 = e0 <= m ? cum[e0] - cum[s0] : perim - cum[s0] + cum[e0 - m]
                    _ = len
                    if l2 > bestLen { bestLen = l2; bestA = j }
                }
                let s0 = cs[bestA]
                let e0 = cs[(bestA + 1) % cs.count] + (bestA + 1 == cs.count ? m : 0)
                let target = (e0 <= m ? (cum[s0] + cum[e0]) / 2 : (cum[s0] + perim + cum[e0 - m]) / 2)
                var bi = -1, bd = Float.infinity
                for i in (s0 + 1)..<max(e0, s0 + 2) {
                    let ii = i % m
                    let pos = i >= m ? cum[ii] + perim : cum[ii]
                    let d = abs(pos - target)
                    if d < bd { bd = d; bi = ii }
                }
                if e0 - s0 < 2 || bi < 0 { failed = true; break }
                cs.append(bi); cs.sort()
            }
            if failed || cs.count != 4 { fails["pad", default: 0] += 1; return }
            pending.append((HE[0] / 3, cs.map { V[$0] }))
            padded += 4 - k; dropped += cleanDrops
            handled[r] = true; progressed = true
            return
        }
        func turnAt(_ ce: Int) -> Float {
            let p0 = S.pos[Int(V[(ce - 3 + 3 * m) % m])], p1 = S.pos[Int(V[ce])], p2 = S.pos[Int(V[(ce + 3) % m])]
            let u = p1 - p0, w = p2 - p1
            let lu = length(u), lw = length(w)
            return lu > 0 && lw > 0 ? acos(min(1, max(-1, dot(u, w) / (lu * lw)))) : 0
        }
        /// Drops the flattest non-pole corners until `target` are left (or only poles remain).
        func dropFlattest(_ cs: inout [Int], to target: Int, poles: Bool = false) -> Int {
            var pole = cs.map { isPole($0) && !poles }
            var n = 0
            while cs.count > target {
                var bi = -1, ba = Float.infinity
                for (ci, ce) in cs.enumerated() where !pole[ci] {
                    let t = turnAt(ce)
                    if t < ba { ba = t; bi = ci }
                }
                if bi < 0 { break }
                cs.remove(at: bi); pole.remove(at: bi)
                n += 1
            }
            return n
        }
        // a thin region (mean width under 2.5 quads) cannot take a centre split: go straight to four corners
        if k > 4 && (regionArea[r] / max(perim * 0.5, 1e-20)) < 2.5 * quad {
            var cs = corners
            let n = dropFlattest(&cs, to: 4)
            if cs.count == 4 && imbalance(cs) <= PatchTracer.acceptImbalance {
                pending.append((HE[0] / 3, cs.map { V[$0] }))
                dropped += cleanDrops + n
                handled[r] = true; progressed = true
                return
            }
        }
        // too many corners: drop the flattest non-pole ones down to six
        var dropCount = cleanDrops
        if k > 6 {
            var pole = corners.map { isPole($0) }
            while corners.count > 6 {
                var bi = -1, ba = Float.infinity
                for (ci, ce) in corners.enumerated() where !pole[ci] {
                    let p0 = S.pos[Int(V[(ce - 3 + 3 * m) % m])], p1 = S.pos[Int(V[ce])], p2 = S.pos[Int(V[(ce + 3) % m])]
                    let u = p1 - p0, w = p2 - p1
                    let lu = length(u), lw = length(w)
                    let turn = lu > 0 && lw > 0 ? acos(min(1, max(-1, dot(u, w) / (lu * lw)))) : 0
                    if turn < ba { ba = turn; bi = ci }
                }
                if bi < 0 { break }
                corners.remove(at: bi); pole.remove(at: bi)
                dropCount += 1
            }
            k = corners.count
        }
        if k > 6 {
            // too many poles to drop: cut a four-cornered piece off along a corner-to-corner path
            var order = Array(0..<k)
            order.sort {
                let d0 = length(S.pos[Int(V[corners[$0]])] - S.pos[Int(V[corners[($0 + 3) % k]])])
                let d1 = length(S.pos[Int(V[corners[$1]])] - S.pos[Int(V[corners[($1 + 3) % k]])])
                return d0 != d1 ? d0 < d1 : $0 < $1
            }
            var done = false
            for i in order.prefix(4) where !done {
                let j = (i + 3) % k
                boundN += 1; stampLoop(V)
                blockN += 1; targetN += 1
                vTarget[Int(V[corners[j]])] = targetN
                let hit = dijkstra(Int32(r), [V[corners[i]]], stopAtTarget: true)
                if hit < 0 { fails["diag nopath", default: 0] += 1; continue }
                let path = pathBack(hit)
                wallC.removeAll(keepingCapacity: true); wallOldC.removeAll(keepingCapacity: true); wallOldO.removeAll(keepingCapacity: true)
                var placed = true
                for q in 0..<(path.count - 1) where placed { placed = placeWall(path[q], path[q + 1]) }
                if !placed { fails["diag wall", default: 0] += 1; liftWalls(); continue }
                let nc = labelComponents(r)
                if nc != 2 { fails["diag comps \(nc)", default: 0] += 1; liftWalls(); continue }
                let seedA = HE[corners[i]] / 3, seedB = HE[corners[j]] / 3
                if ltag[Int(seedA)] == ltag[Int(seedB)] { fails["diag seeds", default: 0] += 1; liftWalls(); continue }
                var la = [Int32](), lb = [Int32]()
                for q in 0..<4 { la.append(V[corners[(i + q) % k]]) }
                for q in 0..<(k - 2) { lb.append(V[corners[(j + q) % k]]) }
                pending.append((seedA, la)); pending.append((seedB, lb))
                handled[r] = true; progressed = true; done = true
                splitCount += 1; dropped += dropCount
            }
            if done { return }
            fails["k>6", default: 0] += 1
        }
        var splitDone = false
        // candidate corner lists for the centre split: the region's own, then (if that fails) the flattest
        // corners dropped down to 5 and 3; a forced split of a valid quad first tries the triangle-like
        // reading (the short side's two corners merged into one)
        var candidates = [(corners, 0)]
        if forced && corners.count == 4 {
            var sideL = [Float](repeating: 0, count: 4)
            for q in 0..<4 {
                let s0 = corners[q], e0 = corners[(q + 1) % 4] + (q == 3 ? m : 0)
                sideL[q] = e0 <= m ? cum[e0] - cum[s0] : perim - cum[s0] + cum[e0 - m]
            }
            for q in 0..<4 where sideL[q] < 0.3 * sideL[(q + 2) % 4] {
                // merge corners q and q+1 into one at the middle of side q
                let s0 = corners[q], e0 = corners[(q + 1) % 4] + (q == 3 ? m : 0)
                let mid = ((s0 + e0) / 2) % m
                var c3 = [Int]()
                for z in 0..<4 where z != q && z != (q + 1) % 4 { c3.append(corners[z]) }
                c3.append(mid); c3.sort()
                candidates.insert((c3, 1), at: 0)
                break
            }
        } else if !forced {
            for target in [5, 3] where corners.count > target {
                var cs = corners
                let nd = dropFlattest(&cs, to: target)
                if cs.count == target { candidates.append((cs, nd)) }
            }
        }
        let baseCorners = corners, baseDrop = dropCount
        for (cand, nd) in candidates where !splitDone {
        corners = cand; k = cand.count; dropCount = baseDrop + nd
        repeat {
        if k > 6 { break }
        // centre split into k four-sided pieces
        boundN += 1
        stampLoop(V)
        let tris0 = Int(rtStart[r]), tris1 = Int(rtStart[r + 1])
        // centre: interior vertex farthest (by edge path) from the boundary
        blockN += 1; targetN += 1
        _ = dijkstra(Int32(r), V, stopAtTarget: false)
        var centre: Int32 = -1
        var cd: Float = -1
        for ti in tris0..<tris1 {
            let t = Int(rtList[ti])
            for kk in 0..<3 {
                let v = tris[3 * t + kk]
                if vBound[Int(v)] == boundN || dseen[Int(v)] != dN { continue }
                if mesh.valence(v) < k { continue }     // k disjoint spokes need k edges at the centre
                let d = dist[Int(v)]
                if d > cd || (d == cd && v < centre) { cd = d; centre = v }
            }
        }
        if centre < 0 { fails["nocentre", default: 0] += 1; continue }
        // vertices the centre can reach through interior vertices
        blockN += 1; targetN += 1
        _ = dijkstra(Int32(r), [centre], stopAtTarget: false)
        let reachN = dN
        // midpoints of the k sides: the loop vertex nearest half the side's arc length that touches a
        // reachable interior vertex
        var mids = [Int](repeating: 0, count: k)
        var midOK = true
        for i in 0..<k {
            let s0 = corners[i], e0 = corners[(i + 1) % k] + (i + 1 == k ? m : 0)
            if e0 - s0 < 2 { midOK = false; fails["side1", default: 0] += 1; break }
            let target = e0 <= m ? (cum[s0] + cum[e0]) / 2 : (cum[s0] + perim + cum[e0 - m]) / 2
            var bi = -1, bd = Float.infinity
            for j in (s0 + 1)..<e0 {
                let jj = j % m
                let pos = j >= m ? cum[jj] + perim : cum[jj]
                let d = abs(pos - target)
                if d >= bd { continue }
                nbuf.removeAll(keepingCapacity: true)
                regionNeighbors(Int(V[jj]), Int32(r))
                var touches = false
                for w in nbuf where dseen[Int(w)] == reachN && vBound[Int(w)] != boundN { touches = true; break }
                if touches { bd = d; bi = jj }
            }
            if bi < 0 { midOK = false; fails["nomid", default: 0] += 1; break }
            mids[i] = bi
        }
        if !midOK { continue }
        // a vertex that appears twice on the loop (a pinch) cannot be a midpoint or corner
        posN += 1
        var dup = false
        for i in 0..<m {
            let v = Int(V[i])
            if posSeen[v] == posN { posOf[v] = -1 } else { posSeen[v] = posN; posOf[v] = Int32(i) }
        }
        for i in 0..<k where posOf[Int(V[mids[i]])] < 0 || posOf[Int(V[corners[i]])] < 0 { dup = true }
        if dup { fails["pinch", default: 0] += 1; continue }
        // spokes: vertex-disjoint shortest paths from the centre to each midpoint; when one gets
        // boxed in, start the order from another side
        var ok = false
        wallC.removeAll(keepingCapacity: true); wallOldC.removeAll(keepingCapacity: true); wallOldO.removeAll(keepingCapacity: true)
        for off in 0..<k where !ok {
            blockN += 1
            liftWalls()
            var good = true
            for jj in 0..<k {
                let i = (off + jj) % k
                targetN += 1
                vTarget[Int(V[mids[i]])] = targetN
                let hit = dijkstra(Int32(r), [centre], stopAtTarget: true)
                if hit < 0 { good = false; if off == k - 1 { fails["spoke \(jj)", default: 0] += 1 }; break }
                let path = pathBack(hit)
                var placed = true
                for j in 0..<(path.count - 1) where placed { placed = placeWall(path[j], path[j + 1]) }
                if !placed { good = false; break }
                for v in path where v != centre { vBlock[Int(v)] = blockN }
            }
            ok = good
        }
        if !ok { liftWalls(); continue }
        // seeds: the half-edge leaving corner i lies in piece i
        let comps = labelComponents(r)
        var seen = Set<Int32>()
        var distinct = comps == k
        var lists = [(Int32, [Int32])]()
        for i in 0..<k where distinct {
            let seed = HE[corners[i]] / 3
            if !seen.insert(ltag[Int(seed)]).inserted { distinct = false; break }
            lists.append((seed, [V[corners[i]], V[mids[i]], centre, V[mids[(i + k - 1) % k]]]))
        }
        if !distinct { fails["leak comps \(comps) k \(k)", default: 0] += 1; liftWalls(); continue }
        pending.append(contentsOf: lists.map { (seed: $0.0, corners: $0.1) })
        handled[r] = true; progressed = true
        splitCount += 1; dropped += dropCount
        splitDone = true
        } while false
        }
        corners = baseCorners; k = baseCorners.count
        if !splitDone && !forced {
            // last resort: fewer corners, merged sides. With at most four poles the region becomes a
            // quad whose sides carry the dropped corners; more poles than four stay invalid.
            var cs = corners
            var extra = dropFlattest(&cs, to: 4, poles: true)
            if cs.count == 3 && perim > 0 {
                var bestA = 0, bestLen: Float = -1
                for j in 0..<3 {
                    let s0 = cs[j], e0 = cs[(j + 1) % 3] + (j == 2 ? m : 0)
                    let l2 = e0 <= m ? cum[e0] - cum[s0] : perim - cum[s0] + cum[e0 - m]
                    if l2 > bestLen { bestLen = l2; bestA = j }
                }
                let s0 = cs[bestA], e0 = cs[(bestA + 1) % 3] + (bestA == 2 ? m : 0)
                if e0 - s0 >= 2 {
                    let target = e0 <= m ? (cum[s0] + cum[e0]) / 2 : (cum[s0] + perim + cum[e0 - m]) / 2
                    var bi = -1, bd = Float.infinity
                    for i in (s0 + 1)..<e0 {
                        let ii = i % m
                        let d = abs((i >= m ? cum[ii] + perim : cum[ii]) - target)
                        if d < bd { bd = d; bi = ii }
                    }
                    if bi >= 0 { cs.append(bi); cs.sort(); padded += 1; extra += 0 }
                }
            }
            if cs.count == 4 && imbalance(cs) <= PatchTracer.acceptImbalance {
                pending.append((HE[0] / 3, cs.map { V[$0] }))
                dropped += dropCount + extra
                handled[r] = true; progressed = true
                fallbackQuads += 1
            } else { fails["no fallback k=\(k)", default: 0] += 1 }
        }
    }
}
