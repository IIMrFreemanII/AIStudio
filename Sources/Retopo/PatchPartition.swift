import Foundation
import simd

// Patch layout, part 2: partition the triangles into regions along the traced walls, find each region's boundary
// loop and corners, merge slivers, split the regions that are not four-sided (PatchSplit*.swift) and cut the
// boundaries into segments.
//
// This was one function; its locals are now the stored properties below (flat per-triangle / per-vertex arrays and
// stamp counters, allocated once), and its nested functions are methods, so the parts live in separate files and an
// edit in one recompiles (and re-optimizes, Retopo builds with -O) only that file.

struct PatchPartitioner {
    let mesh: TriMesh
    let S: PatchSurface
    let singular: [Int8]
    let quad: Float
    let nT: Int, nV: Int
    let tris: [Int32], opp: [Int32]
    let vcorner: [Int32]
    /// Per corner: the separatrix (or wall) that crossed the edge, -1 = free.
    var owner: [Int32]
    var layout: PatchLayout
    var report: LayoutReport

    // regions: flood fill through uncrossed edges
    var triRegion: [Int32]
    var count: Int32 = 0
    var stack = [Int32]()
    /// Per vertex: a singular face it belongs to, -1 none.
    var singVertex: [Int32]

    // per-region results of one analysis pass. Every disk region (one boundary loop) keeps its loop and corners
    // (CSR), whether it is a quad or not; `valid` marks the four-cornered ones.
    var loopStart = [Int32](), loopVerts = [Int32](), loopHE = [Int32](), loopSide = [UInt8]()
    var cornStart = [Int32](), cornIdx = [Int32]()
    var valid = [UInt8](), firstCorner = [Int32](), isNode = [UInt8]()
    var regionArea = [Float](), regionPerimeter = [Float](), loopsOf = [Int]()
    var bStartG = [Int32](), bCornerG = [Int32]()
    var fixedByRegion = [[Int32]?]()    // corners forced by a split (vertex ids); nil = detect them
    var posOf: [Int32], posSeen: [Int32]
    var posN: Int32 = 0
    var mergedCount = 0

    // split pass (PatchSplit.swift): Dijkstra and stamp buffers, walls placed for the region being worked on
    var dist: [Float], prevV: [Int32], dseen: [Int32]
    var vBound: [Int32], vBlock: [Int32], vTarget: [Int32]
    var dN: Int32 = 0, boundN: Int32 = 0, blockN: Int32 = 0, targetN: Int32 = 0
    var heapD = [Float](), heapV = [Int32]()
    var nbuf = [Int32]()
    var ltag: [Int32], lseen: [Int32]
    var lN: Int32 = 0
    var rtStart = [Int32](), rtList = [Int32]()
    let wallMark: Int32 = 0x3fff_ffff
    var edgeTree: [UInt8], edgeCo: [UInt8]
    var cseen: [Int32]
    var cN: Int32 = 0
    var vAnc: [Int32]
    var ancN: Int32 = 0
    var tflag: [UInt8]
    var cutShellCount = 0, mergedLeftoverCount = 0
    var wallC = [Int32](), wallOldC = [Int32](), wallOldO = [Int32]()
    var fails = [String: Int]()
    var pending = [(seed: Int32, corners: [Int32])]()
    var splitCount = 0, annulusCount = 0, padded = 0, dropped = 0, fallbackQuads = 0
    var balancePass = false
    /// Per region of the current split round: worked on; and whether any region was.
    var handled = [Bool](), progressed = false

    init(_ mesh: TriMesh, S: PatchSurface, owner: [Int32], singular: [Int8], quad: Float,
         layout: PatchLayout, report: LayoutReport) {
        self.mesh = mesh
        self.S = S
        self.singular = singular
        self.quad = quad
        nT = mesh.triangleSlots; nV = mesh.vertexCount
        tris = mesh.tris; opp = mesh.opposite
        vcorner = mesh.vertexCorner
        self.owner = owner
        self.layout = layout
        self.report = report
        triRegion = [Int32](repeating: -1, count: nT)
        singVertex = [Int32](repeating: -1, count: nV)
        posOf = [Int32](repeating: 0, count: nV); posSeen = [Int32](repeating: 0, count: nV)
        dist = [Float](repeating: 0, count: nV); prevV = [Int32](repeating: -1, count: nV)
        dseen = [Int32](repeating: 0, count: nV)
        vBound = [Int32](repeating: 0, count: nV); vBlock = vBound; vTarget = vBound
        ltag = [Int32](repeating: 0, count: nT); lseen = [Int32](repeating: 0, count: nT)
        edgeTree = [UInt8](repeating: 0, count: nT * 3); edgeCo = [UInt8](repeating: 0, count: nT * 3)
        cseen = [Int32](repeating: 0, count: nT)
        vAnc = [Int32](repeating: 0, count: nV)
        tflag = [UInt8](repeating: 0, count: nT)
    }

    mutating func run() {
        joinIsolatedTriangles()
        markSingularVertices()
        mergeSlivers()
        liftDanglingWalls()
        reportBeforeSplit()
        splitPass()
        writeSegments()
    }

    @inline(__always) func openCount(_ t: Int) -> Int {
        var n = 0
        for k in 0..<3 where opp[3 * t + k] >= 0 && owner[3 * t + k] < 0 { n += 1 }
        return n
    }

    /// a triangle that all three crossed edges cut off would be a region of its own: join it to one neighbour
    mutating func joinIsolatedTriangles() {
        for t in 0..<nT where openCount(t) == 0 {
            var best = -1, bestOpen = -1
            for k in 0..<3 {
                let o = opp[3 * t + k]
                if o < 0 { continue }
                let n = openCount(Int(o) / 3)
                if n > bestOpen { bestOpen = n; best = 3 * t + k }
            }
            if best >= 0 { owner[best] = -1; owner[Int(opp[best])] = -1 }
        }
    }

    mutating func markSingularVertices() {
        // vertices of singular faces: a region boundary passing one has a corner there (a pole is a corner of every
        // sector around it; the field frame is useless right at a pole, so corners there are forced, not measured)
        for t in 0..<nT where singular[t] != 0 {
            for k in 0..<3 { let v = Int(tris[3 * t + k]); if singVertex[v] < 0 { singVertex[v] = Int32(t) } }
        }
    }

    // regions: flood fill through uncrossed edges
    mutating func floodFill() {
        for t in 0..<nT { triRegion[t] = -1 }
        count = 0
        for t0 in 0..<nT where triRegion[t0] < 0 {
            triRegion[t0] = count
            stack.append(Int32(t0))
            while let t32 = stack.popLast() {
                let t = Int(t32)
                for k in 0..<3 {
                    let c = 3 * t + k
                    let o = opp[c]
                    if o < 0 || owner[c] >= 0 { continue }
                    let g = Int(o) / 3
                    if triRegion[g] < 0 { triRegion[g] = count; stack.append(Int32(g)) }
                }
            }
            count += 1
        }
    }

    // the next boundary half-edge of the same loop: swing around the end vertex through the region's triangles
    @inline(__always) func succ(_ c0: Int32, _ r: Int32) -> Int32 {
        var c = TriMesh.next(c0)
        var guardN = 0
        while guardN < 100_000 {
            let o = opp[Int(c)]
            if o < 0 || triRegion[Int(o) / 3] != r { return c }
            c = TriMesh.next(o)
            guardN += 1
        }
        return c0
    }

    /// Corners of one boundary loop (loop vertices `V`, half-edges `HE`, both rotated alike): the fixed list when a
    /// split forced one, else pole corners plus label changes. `ok` = a proper quad's four corners. When not ok the
    /// best-effort list is returned (the first chord scale's) for the split pass.
    mutating func detectCorners(_ HE: [Int32], _ V: [Int32], fixed: [Int32]?, label: inout [UInt8]) -> (corners: [Int], ok: Bool) {
        let m = V.count
        if let fx = fixed {
            posN += 1
            for i in 0..<m where posSeen[Int(V[i])] != posN { posSeen[Int(V[i])] = posN; posOf[Int(V[i])] = Int32(i) }
            var cs = [Int]()
            var missing = false
            for v in fx {
                if posSeen[Int(v)] == posN { cs.append(Int(posOf[Int(v)])) } else { missing = true }
            }
            cs = Array(Set(cs)).sorted()
            return (cs, !missing && cs.count == 4)
        }
        // pole corners: clusters of loop vertices on one singular face
        var poles = [Int](), zoneLo = [Int](), zoneHi = [Int]()
        do {
            var hits = [Int]()
            for i in 0..<m where singVertex[Int(V[i])] >= 0 { hits.append(i) }
            var clusters = [[Int]]()
            for i in hits {
                if let last = clusters.last?.last, singVertex[Int(V[i])] == singVertex[Int(V[last])], i - last <= 6 {
                    clusters[clusters.count - 1].append(i)
                } else { clusters.append([i]) }
            }
            if clusters.count > 1, let f = clusters.first?.first, let l = clusters.last?.last,
               singVertex[Int(V[f])] == singVertex[Int(V[l])], f + m - l <= 6 {
                let tail = clusters.removeLast()
                clusters[0] = tail + clusters[0].map { $0 + m }   // unwrapped
            }
            for c in clusters {
                let lo = c.first!, hi = c.last!
                poles.append(((lo + hi) / 2) % m)
                zoneLo.append(lo); zoneHi.append(hi)
            }
        }
        if poles.count >= 4 { return (poles.sorted(), poles.count == 4) }
        func nearPole(_ i: Int) -> Bool {
            for k in 0..<zoneLo.count {
                for sh in [-m, 0, m] where i + sh >= zoneLo[k] - 9 && i + sh <= zoneHi[k] + 9 { return true }
            }
            return false
        }
        // other corners (T-junction ends): label changes away from poles; the direction label per edge is the chord
        // over 2·hw+1 edges measured in a frame carried along the loop (each face's own u is only defined up to
        // 90°); a quad turns left by one quarter at each corner. Coarse chord scale first.
        var best: [Int]? = nil
        for (hwWant, minRun) in [(3, 3), (2, 2), (1, 2), (1, 1)] {
            label.removeAll(keepingCapacity: true)
            let hw = min(hwWant, (m - 2) / 2)
            var uPrev = S.fu[Int(HE[0]) / 3]
            for i in 0..<m {
                let a = S.pos[Int(V[(i - hw + m) % m])], b = S.pos[Int(V[(i + 1 + hw) % m])]
                let t = Int(HE[i]) / 3
                let n = S.fn[t]
                var u: SIMD3<Float>
                if singular[t] != 0 {
                    u = RoSy.tangent(uPrev, n) ?? S.fu[t]
                } else {
                    let u0 = S.fu[t], v0 = cross(n, u0)
                    u = u0
                    var bd = dot(u0, uPrev)
                    for cand in [v0, -u0, -v0] { let d = dot(cand, uPrev); if d > bd { bd = d; u = cand } }
                }
                uPrev = u
                let ch = b - a
                let ang = atan2(dot(ch, cross(n, u)), dot(ch, u)) / (Float.pi / 2)
                label.append(UInt8(((Int(ang.rounded()) % 4) + 4) % 4))
            }
            PatchTracer.smooth(&label, minRun: minRun)
            var cs = poles
            var leftTurns = true
            for i in 0..<m where label[i] != label[(i + m - 1) % m] && !nearPole(i) {
                cs.append(i)
                if (Int(label[i]) - Int(label[(i + m - 1) % m]) + 4) % 4 != 1 { leftTurns = false }
            }
            cs.sort()
            if cs.count == 4 && leftTurns { return (cs, true) }
            if best == nil { best = cs }
        }
        return (best ?? poles.sorted(), false)
    }

    // Boundary loops of every region, corners, sides.
    mutating func analyze() {
        let R = Int(count)
        var isB = [UInt8](repeating: 0, count: nT * 3)
        bStartG = [Int32](repeating: 0, count: R + 1)
        regionArea = [Float](repeating: 0, count: R)
        regionPerimeter = [Float](repeating: 0, count: R)
        loopsOf = [Int](repeating: 0, count: R)
        for t in 0..<nT {
            let r = triRegion[t]
            regionArea[Int(r)] += S.fa[t]
            for k in 0..<3 {
                let o = opp[3 * t + k]
                if o < 0 || triRegion[Int(o) / 3] != r {
                    isB[3 * t + k] = 1; bStartG[Int(r) + 1] += 1
                    let c = Int32(3 * t + k)
                    regionPerimeter[Int(r)] += length(S.pos[Int(tris[Int(TriMesh.next(c))])] - S.pos[Int(tris[Int(TriMesh.prev(c))])])
                }
            }
        }
        for r in 0..<R { bStartG[r + 1] += bStartG[r] }
        bCornerG = [Int32](repeating: 0, count: Int(bStartG[R]))
        var fill = Array(bStartG[0..<R])
        for t in 0..<nT {
            let r = Int(triRegion[t])
            for k in 0..<3 where isB[3 * t + k] != 0 { bCornerG[Int(fill[r])] = Int32(3 * t + k); fill[r] += 1 }
        }
        loopStart = [Int32](repeating: 0, count: R + 1)
        cornStart = [Int32](repeating: 0, count: R + 1)
        loopVerts = []; loopHE = []; loopSide = []; cornIdx = []
        valid = [UInt8](repeating: 0, count: R)
        firstCorner = [Int32](repeating: 0, count: R)   // loop index of side 0's first corner
        isNode = [UInt8](repeating: 0, count: nV)
        var visited = [UInt8](repeating: 0, count: nT * 3)
        var pinch = [Int32](repeating: -1, count: nV)
        var tmpHE = [Int32](), tmpV = [Int32](), label = [UInt8]()
        for r in 0..<R {
            var loops = 0
            tmpHE.removeAll(keepingCapacity: true)
            for bi in Int(bStartG[r])..<Int(bStartG[r + 1]) {
                let h = bCornerG[bi]
                if visited[Int(h)] != 0 { continue }
                loops += 1
                var c = h
                var n = 0
                repeat {
                    visited[Int(c)] = 1
                    if loops == 1 { tmpHE.append(c) }
                    c = succ(c, Int32(r))
                    n += 1
                } while c != h && n <= bCornerG.count
            }
            loopsOf[r] = loops
            if loops == 1 && tmpHE.count >= 4 {
                let m = tmpHE.count
                var s0 = 0
                var lowest = tris[Int(TriMesh.next(tmpHE[0]))]
                for i in 1..<m {
                    let v = tris[Int(TriMesh.next(tmpHE[i]))]
                    if v < lowest { lowest = v; s0 = i }
                }
                if s0 != 0 { tmpHE.rotate(toStartAt: s0) }
                tmpV.removeAll(keepingCapacity: true)
                for h in tmpHE { tmpV.append(tris[Int(TriMesh.next(h))]) }
                let fixed = r < fixedByRegion.count ? fixedByRegion[r] : nil
                let (corners, ok) = detectCorners(tmpHE, tmpV, fixed: fixed, label: &label)
                loopStart[r + 1] = loopStart[r] + Int32(m)
                cornStart[r + 1] = cornStart[r] + Int32(corners.count)
                for i in 0..<m {
                    var side = max(corners.count - 1, 0)       // before the first corner: the last side
                    for (ci, ce) in corners.enumerated() where ce <= i { side = ci }
                    loopVerts.append(tmpV[i]); loopHE.append(tmpHE[i]); loopSide.append(UInt8(min(side, 255)))
                }
                for ce in corners { cornIdx.append(Int32(ce)) }
                if ok {
                    valid[r] = 1
                    firstCorner[r] = Int32(corners[0])
                    for ce in corners { isNode[Int(tmpV[ce])] = 1 }
                    for v in tmpV {                         // pinch vertices (visited twice) become nodes
                        if pinch[Int(v)] == Int32(r) { isNode[Int(v)] = 1 }
                        pinch[Int(v)] = Int32(r)
                    }
                }
                continue
            }
            loopStart[r + 1] = loopStart[r]
            cornStart[r + 1] = cornStart[r]
        }
    }

    // Two traces between a pair of singularities run side by side and leave slivers between them: merge a
    // region that is thin (mean width under sliverWidth × quad) into the neighbour it shares most boundary with,
    // by lifting the crossed edges between them.
    mutating func mergeSlivers() {
        floodFill()
        analyze()
        for _ in 0..<6 {
            let Rn = Int(count)
            if Rn < 2 { break }
            var thin = [Bool](repeating: false, count: Rn)
            var any = false
            for r in 0..<Rn where regionArea[r] / max(regionPerimeter[r] * 0.5, 1e-20) < PatchTracer.sliverWidth * quad {
                thin[r] = true; any = true; mergedCount += 1
            }
            if !any { break }
            var shared = [UInt64: Int32]()
            for t in 0..<nT {
                let r = Int(triRegion[t])
                if !thin[r] { continue }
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
            var changed = false
            for t in 0..<nT {
                let r = Int(triRegion[t])
                if !thin[r] || bestN[r] < 0 { continue }
                for k in 0..<3 {
                    let c = 3 * t + k
                    let o = opp[c]
                    if o >= 0 && triRegion[Int(o) / 3] == bestN[r] && owner[c] >= 0 {
                        owner[c] = -1; owner[Int(o)] = -1; changed = true
                    }
                }
            }
            if !changed { break }
            floodFill()
            analyze()
        }
    }

    mutating func liftDanglingWalls() {
        // dangling walls inside a region (same region on both sides) would pocket the pieces of a split: lift them
        for c in 0..<(nT * 3) where owner[c] >= 0 {
            let o = opp[c]
            if o >= 0 && triRegion[c / 3] == triRegion[Int(o) / 3] { owner[c] = -1; owner[Int(o)] = -1 }
        }
    }

    mutating func reportBeforeSplit() {
        let Rn = Int(count)
        for r in 0..<Rn {
            if valid[r] != 0 { report.validBeforeSplit += 1 }
            if loopsOf[r] != 1 { report.nonDiskRegions += 1 } else {
                report.cornerHistogram[min(Int(cornStart[r + 1] - cornStart[r]), 8)] += 1
            }
        }
    }

    mutating func writeSegments() {
        let R = Int(count)
        layout.triRegion = triRegion
        layout.regionCount = R

        // vertices where three or more regions (the mesh border counts as one) meet are nodes
        var vr0 = [Int32](repeating: -2, count: nV), vr1 = vr0, vr2 = vr0
        @inline(__always) func add(_ v: Int, _ r: Int32) {
            if vr0[v] == -2 { vr0[v] = r } else if vr0[v] == r { return }
            else if vr1[v] == -2 { vr1[v] = r } else if vr1[v] == r { return }
            else { vr2[v] = r }
        }
        for t in 0..<nT {
            let r = triRegion[t]
            for k in 0..<3 {
                add(Int(tris[3 * t + k]), r)
                if opp[3 * t + k] < 0 {
                    add(Int(tris[3 * t + (k + 1) % 3]), -1); add(Int(tris[3 * t + (k + 2) % 3]), -1)
                }
            }
        }
        for v in 0..<nV where vr2[v] != -2 && vr1[v] != -2 {
            isNode[v] = 1
        }

        // segments (valid regions only)
        var nodeOf = [Int32](repeating: -1, count: nV)
        var segFirst = [Int32]()
        var segOfKey = [Int32: Int32]()
        var validCount = 0
        var imbSum: Double = 0, areaSum: Double = 0
        var imbList = [(Float, Float)]()
        for r in 0..<R {
            if valid[r] != 0 {
                validCount += 1
                let a = Int(loopStart[r]), b = Int(loopStart[r + 1])
                let m = b - a
                do {
                    var side = [Float](repeating: 0, count: 4)
                    for i in 0..<m {
                        side[Int(loopSide[a + i]) & 3] += length(S.pos[Int(loopVerts[a + (i + 1) % m])] - S.pos[Int(loopVerts[a + i])])
                    }
                    func ratio(_ x: Float, _ y: Float) -> Float { max(x, y) / max(min(x, y), 1e-12) }
                    let imb = max(ratio(side[0], side[2]), ratio(side[1], side[3]))
                    if imb > 2 { report.unbalancedRegions += 1 }
                    if imb <= 1 / 0.7 { report.balancedRegions += 1 }
                    imbList.append((imb, regionArea[r]))
                    imbSum += Double(imb) * Double(regionArea[r]); areaSum += Double(regionArea[r])
                }
                var nodeIdx = [Int]()
                for i in 0..<m where isNode[Int(loopVerts[a + i])] != 0 { nodeIdx.append(i) }
                if let k0 = nodeIdx.firstIndex(of: Int(firstCorner[r])), k0 > 0 { nodeIdx.rotate(toStartAt: k0) }
                for (ni, i0) in nodeIdx.enumerated() {
                    let i1 = nodeIdx[(ni + 1) % nodeIdx.count]
                    let len = (i1 - i0 + m) % m == 0 ? m : (i1 - i0 + m) % m
                    let f = loopHE[a + i0], l = loopHE[a + (i0 + len - 1) % m]
                    let ol = opp[Int(l)]
                    let key = ol >= 0 ? min(f, ol) : f
                    var s: Int32
                    var reversed: UInt8 = 0
                    if let e = segOfKey[key] {
                        s = e
                        reversed = segFirst[Int(s)] == f ? 0 : 1
                    } else {
                        s = Int32(segFirst.count)
                        segOfKey[key] = s
                        segFirst.append(f)
                        for j in 0...len { layout.segVerts.append(loopVerts[a + (i0 + j) % m]) }
                        layout.segStart.append(Int32(layout.segVerts.count))
                        func node(_ v: Int32) -> Int32 {
                            if nodeOf[Int(v)] < 0 { nodeOf[Int(v)] = Int32(layout.nodeVertex.count); layout.nodeVertex.append(v) }
                            return nodeOf[Int(v)]
                        }
                        layout.segNodes.append(node(loopVerts[a + i0]))
                        layout.segNodes.append(node(loopVerts[a + (i0 + len) % m]))
                        let of = opp[Int(f)]
                        layout.segRegions.append(Int32(r))
                        layout.segRegions.append(of < 0 ? -1 : triRegion[Int(of) / 3])
                    }
                    layout.regionSeg.append(s)
                    layout.regionSegReversed.append(reversed)
                    layout.regionSegSide.append(loopSide[a + i0])
                }
            }
            layout.regionSegStart.append(Int32(layout.regionSeg.count))
        }
        layout.regionValid = valid
        report.regions = R
        report.validRegions = validCount
        report.meanImbalance = areaSum > 0 ? Float(imbSum / areaSum) : 1
        if !imbList.isEmpty {
            imbList.sort { $0.0 < $1.0 }
            var acc: Float = 0
            let half = Float(areaSum) / 2
            for (v, a) in imbList { acc += a; if acc >= half { report.medianImbalance = v; break } }
        }
        report.mergedSlivers = mergedCount
        report.segments = layout.segmentCount
    }
}
