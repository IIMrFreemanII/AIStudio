import Foundation
import simd

public struct QuadExtractOptions: Sendable, Equatable {
    public var maxResidual: Float = 0.35   // × scale: mesh edges whose lattice offset doesn't round cleanly are ignored
    /// × scale: a merge is refused when the two clusters' mean lattice points are further apart than this (stops chains
    /// of merges drifting onto the next lattice point, which made triangles).
    public var maxMergeDistance: Float = 0.5
    public var maxFaceSize = 8             // traced loops longer than this are dropped (they leave holes for the filler)
    public var fillHoles = 24              // boundary loops with up to this many edges are filled (24: −22 % holes on thin parts for +20 % folds vs 12)
    /// × scale: longer loops are zipped shut with quads cut off along chords no longer than this. Parts thinner than a
    /// lattice cell leave slits about one cell wide along their rims (bench 2026-12-02); 0 = off.
    public var zipChord: Float = 1.5
    /// Merge pairs of triangles that share an edge into quads (best shapes first) when every corner of the quad stays
    /// between 20° and 160°. Triangles are where the poles are (bench 2026-12-02: most poles touched one).
    /// Symmetric remesh of one half: holes touching this plane (unit normal xyz, offset w) stay open, since the
    /// mirrored half closes them; within half a lattice cell counts as touching.
    public var mirrorPlane: SIMD4<Float>? = nil
    public var mergeTriangles = true
    public var smoothing = 3               // tangential smoothing rounds before the final projection
    /// Relative lattice spacing per vertex of the level (× scale; nil = even), as the position field used.
    public var sizes: [Float]? = nil
    public init() {}
}

public struct QuadExtractReport: Sendable, Codable, Equatable {
    public var mergeEdges = 0, latticeEdges = 0, ignoredEdges = 0, conflictEdges = 0   // classified mesh edges
    public var refusedMerges = 0           // merge edges whose clusters had drifted apart (maxMergeDistance)
    public var vertices = 0, faces = 0, quads = 0, triangles = 0, polygons = 0          // output; polygons = > 4 sides
    public var droppedLoops = 0            // traced loops longer than maxFaceSize or with a repeated vertex
    public var removedFaces = 0            // faces dropped because one of their edges already had a face on that side
    public var filledHoles = 0, openLoops = 0
    public var zippedFaces = 0             // faces cut off long narrow loops (zipChord)
    public var mergedTriangles = 0        // triangle pairs turned into quads
    public var tracedSizes = [Int](repeating: 0, count: 9)   // traced faces by side count (index = sides, 3…8)
    public var seconds = 0.0
    public init() {}
}

/// Quad extraction from an orientation field + position field (Instant-Meshes style, with a closing pass):
/// merge vertices that share a lattice point, connect lattice neighbours, trace faces in the planar rotation system,
/// split big faces, fill small holes, smooth, project.
public enum QuadExtract {
    /// `level` = level 0 of the dense mesh's FieldHierarchy (positions, normals, adjacency); `directions` and `origins`
    /// 3 floats per vertex; `reference` = surface to project the result onto (nil = no projection).
    public static func extract(_ level: FieldLevel, directions: [Float], origins: [Float], scale: Float,
                               reference: SurfaceIndex?, options: QuadExtractOptions = .init()) -> (mesh: PolyMesh, report: QuadExtractReport) {
        let t0 = Date()
        var report = QuadExtractReport()
        let n = level.count
        guard n > 0, scale > 0, directions.count >= n * 3, origins.count >= n * 3 else { return (PolyMesh(), report) }
        let nrm = level.normals

        // per-vertex frame q (unit tangent from the direction)
        var fq = [Float](repeating: 0, count: n * 3)
        for i in 0..<n {
            let nv = v3(nrm, i)
            let q = RoSy.tangent(v3(directions, i), nv) ?? RoSy.fallbackTangent(nv)
            fq[i * 3] = q.x; fq[i * 3 + 1] = q.y; fq[i * 3 + 2] = q.z
        }

        // 1. classify mesh edges
        var mergePairs = [Int32](), latticePairs = [Int32]()
        let inv = 1 / scale
        let rel: [Float]? = options.sizes.flatMap { $0.count == n ? $0 : nil }
        for i in 0..<n {
            let ni = v3(nrm, i), qi = v3(fq, i), ti = cross(ni, qi), oi = v3(origins, i)
            for s in Int(level.adjStart[i])..<Int(level.adjStart[i + 1]) {
                let j = Int(level.adj[s])
                if j <= i { continue }
                let d = v3(origins, j) - oi
                let nj = v3(nrm, j), qj = v3(fq, j), tj = cross(nj, qj)
                let invij = rel.map { inv / (0.5 * ($0[i] + $0[j])) } ?? inv
                let (ri, ki) = residual(d, qi, ti, invij)
                let (rj, kj) = residual(-d, qj, tj, invij)
                if ri > options.maxResidual || rj > options.maxResidual { report.ignoredEdges += 1; continue }
                if ki != kj { report.conflictEdges += 1; continue }
                if ki == 0 { report.mergeEdges += 1; mergePairs.append(Int32(i)); mergePairs.append(Int32(j)) }
                else if ki == 1 { report.latticeEdges += 1; latticePairs.append(Int32(i)); latticePairs.append(Int32(j)) }
                else { report.ignoredEdges += 1 }
            }
        }

        // 2. merge: union-find, root = smallest member id
        var parent = [Int32](repeating: 0, count: n)
        for i in 0..<n { parent[i] = Int32(i) }
        @inline(__always) func find(_ x: Int) -> Int {
            var x = x
            while Int(parent[x]) != x {
                parent[x] = parent[Int(parent[x])]
                x = Int(parent[x])
            }
            return x
        }
        // most confident first: merge edges sorted by the distance between their two lattice points
        let mergeCount = mergePairs.count / 2
        var order = [(d: Float, e: Int32)]()
        order.reserveCapacity(mergeCount)
        for e in 0..<mergeCount {
            let i = Int(mergePairs[e * 2]), j = Int(mergePairs[e * 2 + 1])
            order.append((length(v3(origins, i) - v3(origins, j)), Int32(e)))
        }
        order.sort { $0.d != $1.d ? $0.d < $1.d : $0.e < $1.e }
        // per root: sum of member origins and member count, to refuse merges of clusters that sit on different points
        var csum = origins
        var ccount = [Float](repeating: 1, count: n)
        let maxD2 = (options.maxMergeDistance * scale) * (options.maxMergeDistance * scale)
        for (_, e32) in order {
            let e = Int(e32)
            let a = find(Int(mergePairs[e * 2])), b = find(Int(mergePairs[e * 2 + 1]))
            if a == b { continue }
            let ma = SIMD3<Float>(csum[a * 3], csum[a * 3 + 1], csum[a * 3 + 2]) / ccount[a]
            let mb = SIMD3<Float>(csum[b * 3], csum[b * 3 + 1], csum[b * 3 + 2]) / ccount[b]
            let relab: Float = rel.map { 0.5 * ($0[a] + $0[b]) } ?? 1
            if length_squared(ma - mb) > maxD2 * relab * relab { report.refusedMerges += 1; continue }
            let (r, c) = a < b ? (a, b) : (b, a)
            parent[c] = Int32(r)
            for k in 0..<3 { csum[r * 3 + k] += csum[c * 3 + k] }
            ccount[r] += ccount[c]
        }
        var setOf = [Int32](repeating: -1, count: n)
        var roots = [Int32]()
        for v in 0..<n where find(v) == v {
            setOf[v] = Int32(roots.count); roots.append(Int32(v))
        }
        for v in 0..<n { setOf[v] = setOf[find(v)] }
        let m = roots.count
        var sumP = [Float](repeating: 0, count: m * 3), sumN = [Float](repeating: 0, count: m * 3)
        var cnt = [Float](repeating: 0, count: m)
        for v in 0..<n {
            let s = Int(setOf[v])
            for c in 0..<3 { sumP[s * 3 + c] += origins[v * 3 + c]; sumN[s * 3 + c] += nrm[v * 3 + c] }
            cnt[s] += 1
        }
        var vpos = [Float](repeating: 0, count: m * 3)
        var vn = [Float](repeating: 0, count: m * 3), vq = [Float](repeating: 0, count: m * 3)
        for s in 0..<m {
            let root = Int(roots[s])
            var nv = SIMD3<Float>(sumN[s * 3], sumN[s * 3 + 1], sumN[s * 3 + 2])
            let l = length(nv)
            nv = l > 1e-12 ? nv / l : v3(nrm, root)
            let q = RoSy.tangent(v3(directions, root), nv) ?? RoSy.fallbackTangent(nv)
            for c in 0..<3 {
                vpos[s * 3 + c] = sumP[s * 3 + c] / cnt[s]
                vn[s * 3 + c] = nv[c]; vq[s * 3 + c] = q[c]
            }
        }

        // 3. graph on the merged vertices
        var keys = [UInt64]()
        keys.reserveCapacity(latticePairs.count / 2)
        for e in 0..<(latticePairs.count / 2) {
            let a = setOf[Int(latticePairs[e * 2])], b = setOf[Int(latticePairs[e * 2 + 1])]
            if a == b { report.conflictEdges += 1; continue }
            keys.append(UInt64(UInt32(min(a, b))) << 32 | UInt64(UInt32(max(a, b))))
        }
        keys.sort()
        var dkeys = [UInt64]()
        dkeys.reserveCapacity(keys.count * 2)
        var prev = UInt64.max
        for k in keys where k != prev {
            prev = k
            let a = k >> 32, b = k & 0xFFFF_FFFF
            dkeys.append(a << 32 | b); dkeys.append(b << 32 | a)
        }
        dkeys.sort()
        let E = dkeys.count
        var start = [Int32](repeating: 0, count: m + 1)
        var nbr = [Int32](repeating: 0, count: E)
        for (s, k) in dkeys.enumerated() { start[Int(k >> 32) + 1] += 1; nbr[s] = Int32(truncatingIfNeeded: k & 0xFFFF_FFFF) }
        for v in 0..<m { start[v + 1] += start[v] }

        // reverse slots (while lists are id-ascending), then 4. angular order
        var rev = [Int32](repeating: 0, count: E)
        for u in 0..<m {
            for s in Int(start[u])..<Int(start[u + 1]) {
                let v = Int(nbr[s])
                var lo = Int(start[v]), hi = Int(start[v + 1])
                while lo < hi {
                    let mid = (lo + hi) >> 1
                    if Int(nbr[mid]) < u { lo = mid + 1 } else { hi = mid }
                }
                rev[s] = Int32(lo)
            }
        }
        struct Ang { var a: Float; var id: Int32; var slot: Int32 }
        var scratch = [Ang]()
        var newOfOld = [Int32](repeating: 0, count: E)
        var sorted = nbr
        for v in 0..<m {
            let lo = Int(start[v]), hi = Int(start[v + 1])
            if hi - lo < 2 { for s in lo..<hi { newOfOld[s] = Int32(s) }; continue }
            let pv = v3(vpos, v), qv = v3(vq, v), tv = cross(v3(vn, v), qv)
            scratch.removeAll(keepingCapacity: true)
            for s in lo..<hi {
                let u = Int(nbr[s])
                let e = v3(vpos, u) - pv
                scratch.append(Ang(a: atan2(dot(e, tv), dot(e, qv)), id: nbr[s], slot: Int32(s)))
            }
            scratch.sort { $0.a != $1.a ? $0.a < $1.a : $0.id < $1.id }
            for (k, x) in scratch.enumerated() { sorted[lo + k] = x.id; newOfOld[Int(x.slot)] = Int32(lo + k) }
        }
        nbr = sorted
        var rev2 = [Int32](repeating: 0, count: E)
        for s in 0..<E { rev2[Int(newOfOld[s])] = newOfOld[Int(rev[s])] }
        rev = rev2
        var slotSrc = [Int32](repeating: 0, count: E)
        for u in 0..<m { for s in Int(start[u])..<Int(start[u + 1]) { slotSrc[s] = Int32(u) } }

        // 5. trace faces
        var used = [Bool](repeating: false, count: E)
        var tfStart: [Int32] = [0], tfVerts = [Int32](), tfSlots = [Int32]()
        var loopV = [Int32](), loopS = [Int32]()
        for s0 in 0..<E where !used[s0] {
            loopV.removeAll(keepingCapacity: true); loopS.removeAll(keepingCapacity: true)
            var cur = s0
            repeat {
                used[cur] = true
                loopV.append(slotSrc[cur]); loopS.append(Int32(cur))
                let v = Int(nbr[cur])
                let r = Int(rev[cur])
                let lo = Int(start[v]), hi = Int(start[v + 1])
                cur = r == lo ? hi - 1 : r - 1
            } while cur != s0
            let k = loopV.count
            var ok = k >= 3 && k <= options.maxFaceSize
            if ok {
                outer: for a in 0..<k { for b in (a + 1)..<k where loopV[a] == loopV[b] { ok = false; break outer } }
            }
            if !ok { report.droppedLoops += 1; continue }
            report.tracedSizes[k] += 1
            tfVerts.append(contentsOf: loopV); tfSlots.append(contentsOf: loopS)
            tfStart.append(Int32(tfVerts.count))
        }

        // 6. manifold check, quads first, then triangles, then larger
        let tfCount = tfStart.count - 1
        var owned = [Bool](repeating: false, count: E)
        var out = PolyMesh(positions: vpos)
        var poly = [Int32]()
        for pass in 0..<3 {
            for f in 0..<tfCount {
                let s = Int(tfStart[f]), e = Int(tfStart[f + 1])
                let k = e - s
                let p = k == 4 ? 0 : (k == 3 ? 1 : 2)
                if p != pass { continue }
                var clash = false
                for i in s..<e where owned[Int(tfSlots[i])] { clash = true; break }
                if clash { report.removedFaces += 1; continue }
                for i in s..<e { owned[Int(tfSlots[i])] = true }
                // 7. split
                poly.removeAll(keepingCapacity: true)
                poly.append(contentsOf: tfVerts[s..<e])
                splitFace(&poly, positions: vpos, faceStart: &out.faceStart, faceVerts: &out.faceVerts)
            }
        }

        // 8. fill holes (first drop faces that overlap: a split polygon or a clashing pair can reuse a directed edge or
        // put a third face on one; the filler closes the gap they leave)
        report.removedFaces += dropOverlappingFaces(&out, from: 0)
        let fill = fillHoles(&out, maxEdges: options.fillHoles, zipChord: options.zipChord * scale,
                             keepOpenNear: options.mirrorPlane, planeDistance: 0.5 * scale)
        report.filledHoles = fill.filled; report.openLoops = fill.open; report.zippedFaces = fill.zipped
        if options.mergeTriangles { report.mergedTriangles = mergeTrianglePairs(&out) }

        // 10. drop unused vertices (before smoothing: unused ones take no part in it)
        compact(&out)

        // 9. smooth + project
        smooth(&out, rounds: options.smoothing)
        if let reference, out.vertexCount > 0 {
            out.positions = reference.closestPoints(out.positions).points
        }

        report.vertices = out.vertexCount; report.faces = out.faceCount
        for f in 0..<out.faceCount {
            switch out.faceSize(f) {
            case 3: report.triangles += 1
            case 4: report.quads += 1
            default: report.polygons += 1
            }
        }
        report.seconds = Date().timeIntervalSince(t0)
        return (out, report)
    }

    // MARK: pieces

    @inline(__always)
    private static func v3(_ a: [Float], _ i: Int) -> SIMD3<Float> { SIMD3(a[i * 3], a[i * 3 + 1], a[i * 3 + 2]) }

    /// Residual of the lattice offset d in the frame (q, t) and its lattice distance |A|+|B|.
    @inline(__always)
    private static func residual(_ d: SIMD3<Float>, _ q: SIMD3<Float>, _ t: SIMD3<Float>, _ inv: Float) -> (Float, Int) {
        let a = dot(d, q) * inv, b = dot(d, t) * inv
        let ra = a.rounded(), rb = b.rounded()
        let da = a - ra, db = b - rb
        return ((da * da + db * db).squareRoot(), Int(abs(ra) + abs(rb)))
    }

    /// Splits `loop` (CCW) into quads and a final quad or triangle, appended to the CSR face streams. `loop` is consumed.
    static func splitFace(_ loop: inout [Int32], positions: [Float],
                          faceStart: inout [Int32], faceVerts: inout [Int32]) {
        while loop.count > 4 {
            let k = loop.count
            var best = 0
            var bestD = Float.infinity
            for i in 0..<k {
                let a = Int(loop[i]), b = Int(loop[(i + 3) % k])
                let d = SIMD3<Float>(positions[a * 3] - positions[b * 3], positions[a * 3 + 1] - positions[b * 3 + 1],
                                     positions[a * 3 + 2] - positions[b * 3 + 2])
                let l = dot(d, d)
                if l < bestD { bestD = l; best = i }
            }
            let i1 = (best + 1) % k, i2 = (best + 2) % k, i3 = (best + 3) % k
            faceVerts.append(loop[best]); faceVerts.append(loop[i1]); faceVerts.append(loop[i2]); faceVerts.append(loop[i3])
            faceStart.append(Int32(faceVerts.count))
            let hi = max(i1, i2), lo = min(i1, i2)
            loop.remove(at: hi); loop.remove(at: lo)
        }
        if loop.count >= 3 {
            faceVerts.append(contentsOf: loop)
            faceStart.append(Int32(faceVerts.count))
        }
        loop.removeAll(keepingCapacity: true)
    }

    /// Sorted keys a<<32|b of every directed face edge.
    static func directedKeys(_ mesh: PolyMesh) -> [UInt64] {
        var keys = [UInt64]()
        keys.reserveCapacity(mesh.faceVerts.count)
        for f in 0..<mesh.faceCount {
            let s = Int(mesh.faceStart[f]), e = Int(mesh.faceStart[f + 1])
            for i in s..<e {
                let a = UInt64(UInt32(mesh.faceVerts[i])), b = UInt64(UInt32(mesh.faceVerts[i + 1 < e ? i + 1 : s]))
                keys.append(a << 32 | b)
            }
        }
        keys.sort()
        return keys
    }

    @inline(__always)
    static func containsKey(_ sortedKeys: [UInt64], _ key: UInt64) -> Bool { contains(sortedKeys, key) }

    private static func contains(_ sortedKeys: [UInt64], _ key: UInt64) -> Bool {
        var lo = 0, hi = sortedKeys.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if sortedKeys[mid] < key { lo = mid + 1 } else { hi = mid }
        }
        return lo < sortedKeys.count && sortedKeys[lo] == key
    }

    /// Fills boundary loops of up to `maxEdges` edges with faces (split into quads); longer loops are zipped when
    /// `zipChord` > 0 (see `zip`). Returns loops filled, loops left open and faces made by zipping.
    /// `keepOpenNear`: loops with a vertex within `planeDistance` of this plane (normal xyz, offset w) stay open.
    static func fillHoles(_ mesh: inout PolyMesh, maxEdges: Int, zipChord: Float = 0, keepOpenNear plane: SIMD4<Float>? = nil,
                          planeDistance: Float = 0) -> (filled: Int, open: Int, zipped: Int) {
        let facesBefore = mesh.faceCount
        let dkeys = directedKeys(mesh)
        var bd = [UInt64]()
        for k in dkeys {
            let a = k >> 32, b = k & 0xFFFF_FFFF
            if !contains(dkeys, b << 32 | a) { bd.append(k) }
        }
        if bd.isEmpty { return (0, 0, 0) }
        let pos = mesh.positions
        var zipped = 0
        var vnormals: [Float]? = nil
        var bdUsed = [Bool](repeating: false, count: bd.count)
        @inline(__always) func firstFrom(_ v: UInt64) -> Int {
            var lo = 0, hi = bd.count
            let key = v << 32
            while lo < hi {
                let mid = (lo + hi) >> 1
                if bd[mid] < key { lo = mid + 1 } else { hi = mid }
            }
            return lo
        }
        var loop = [Int32](), path = [Int32](), pieces = [Int32](), sub = [Int32]()
        var pieceStart = [Int32]()
        var added = Set<UInt64>()          // undirected chords made by the filler (min << 32 | max)
        var filled = 0, open = 0
        for i0 in 0..<bd.count where !bdUsed[i0] {
            loop.removeAll(keepingCapacity: true)
            var cur = i0
            var closed = false
            while true {
                bdUsed[cur] = true
                let a = bd[cur] >> 32, b = bd[cur] & 0xFFFF_FFFF
                loop.append(Int32(truncatingIfNeeded: a))
                // candidates leaving b: unused, or the start edge
                var best = -1
                var bestDelta = Float.infinity
                var j = firstFrom(b)
                var count = 0
                while j < bd.count && bd[j] >> 32 == b {
                    if !bdUsed[j] || j == i0 { count += 1 }
                    j += 1
                }
                if count == 0 { break }
                j = firstFrom(b)
                if count == 1 {
                    while !( !bdUsed[j] || j == i0) { j += 1 }
                    best = j
                } else {
                    if vnormals == nil { vnormals = vertexNormals(mesh) }
                    let bi = Int(b), ai = Int(a)
                    let nb = SIMD3<Float>(vnormals![bi * 3], vnormals![bi * 3 + 1], vnormals![bi * 3 + 2])
                    let q = RoSy.fallbackTangent(nb), t = cross(nb, q)
                    let pb = SIMD3<Float>(pos[bi * 3], pos[bi * 3 + 1], pos[bi * 3 + 2])
                    func ang(_ u: Int) -> Float {
                        let e = SIMD3<Float>(pos[u * 3], pos[u * 3 + 1], pos[u * 3 + 2]) - pb
                        return atan2(dot(e, t), dot(e, q))
                    }
                    let base = ang(ai)
                    while j < bd.count && bd[j] >> 32 == b {
                        if !bdUsed[j] || j == i0 {
                            var d = ang(Int(bd[j] & 0xFFFF_FFFF)) - base
                            while d <= 1e-6 { d += 2 * .pi }
                            if d < bestDelta { bestDelta = d; best = j }
                        }
                        j += 1
                    }
                }
                if best == i0 { closed = true; break }
                cur = best
            }
            if !closed { open += 1; continue }
            if let plane {
                let pn = SIMD3<Float>(plane.x, plane.y, plane.z)
                var near = false
                for v in loop {
                    let i = Int(v) * 3
                    if abs(dot(pn, SIMD3(pos[i], pos[i + 1], pos[i + 2])) - plane.w) <= planeDistance { near = true; break }
                }
                if near { open += 1; continue }
            }
            // split at repeated vertices (pinches) into simple loops, each filled or zipped on its own
            path.removeAll(keepingCapacity: true)
            pieces.removeAll(keepingCapacity: true); pieceStart.removeAll(keepingCapacity: true)
            for v in loop {
                if let at = path.lastIndex(of: v) {
                    pieceStart.append(Int32(pieces.count))
                    pieces.append(contentsOf: path[at...])
                    path.removeSubrange((at + 1)...)
                } else {
                    path.append(v)
                }
            }
            pieceStart.append(Int32(pieces.count)); pieces.append(contentsOf: path)
            pieceStart.append(Int32(pieces.count))
            for pc in 0..<(pieceStart.count - 1) {
                sub.removeAll(keepingCapacity: true)
                sub.append(contentsOf: pieces[Int(pieceStart[pc])..<Int(pieceStart[pc + 1])])
                if sub.count < 3 { open += 1; continue }
                sub.reverse()                                   // boundary order → face order
                if zipChord > 0 {
                    // long loops: only short chords; small loops: any chord (the plain filler, minus duplicate edges)
                    if vnormals == nil { vnormals = vertexNormals(mesh) }
                    let made = zip(&sub, positions: pos, normals: vnormals!, maxChord: sub.count > maxEdges ? zipChord : .infinity,
                                   edges: dkeys, added: &added, faceStart: &mesh.faceStart, faceVerts: &mesh.faceVerts)
                    if made > 0 && (sub.isEmpty || sub.count > maxEdges) { zipped += made }
                }
                if sub.isEmpty {
                    filled += 1
                } else if sub.count <= maxEdges {
                    splitFace(&sub, positions: pos, faceStart: &mesh.faceStart, faceVerts: &mesh.faceVerts)
                    filled += 1
                } else {
                    open += 1
                }
            }
        }
        // A fill face that repeats a directed edge, or puts a third face on an edge, would overlap the mesh (a chord
        // across a thin part that is already an edge, a loop that runs an edge twice): drop those faces and leave
        // their spots open. Faces from the extraction are never touched.
        let dropped = dropOverlappingFaces(&mesh, from: facesBefore)
        if dropped > 0 { open += dropped }
        return (filled, open, zipped)
    }

    /// Removes faces with index ≥ `from` that use a directed edge some other face also uses, or an edge with more than
    /// two faces. Returns how many were removed.
    static func dropOverlappingFaces(_ mesh: inout PolyMesh, from first: Int) -> Int {
        let nf = mesh.faceCount
        guard first < nf else { return 0 }
        var dk = [UInt64](), uk = [UInt64]()
        dk.reserveCapacity(mesh.faceVerts.count); uk.reserveCapacity(mesh.faceVerts.count)
        for f in 0..<nf {
            let s = Int(mesh.faceStart[f]), e = Int(mesh.faceStart[f + 1])
            for i in s..<e {
                let a = UInt64(UInt32(mesh.faceVerts[i])), b = UInt64(UInt32(mesh.faceVerts[i + 1 == e ? s : i + 1]))
                dk.append(a << 32 | b); uk.append(min(a, b) << 32 | max(a, b))
            }
        }
        dk.sort(); uk.sort()
        @inline(__always) func count(_ keys: [UInt64], _ k: UInt64) -> Int {
            var lo = 0, hi = keys.count
            while lo < hi { let m = (lo + hi) >> 1; if keys[m] < k { lo = m + 1 } else { hi = m } }
            var n = 0
            while lo + n < keys.count && keys[lo + n] == k { n += 1 }
            return n
        }
        var drop = [Bool](repeating: false, count: nf)
        var dropped = 0
        for f in first..<nf {
            let s = Int(mesh.faceStart[f]), e = Int(mesh.faceStart[f + 1])
            for i in s..<e {
                let a = UInt64(UInt32(mesh.faceVerts[i])), b = UInt64(UInt32(mesh.faceVerts[i + 1 == e ? s : i + 1]))
                if count(dk, a << 32 | b) > 1 || count(uk, min(a, b) << 32 | max(a, b)) > 2 { drop[f] = true; dropped += 1; break }
            }
        }
        if dropped == 0 { return 0 }
        var fs: [Int32] = [0], fv = [Int32]()
        fs.reserveCapacity(nf + 1 - dropped); fv.reserveCapacity(mesh.faceVerts.count)
        for f in 0..<nf where !drop[f] {
            fv.append(contentsOf: mesh.faceVerts[Int(mesh.faceStart[f])..<Int(mesh.faceStart[f + 1])])
            fs.append(Int32(fv.count))
        }
        mesh.faceStart = fs; mesh.faceVerts = fv
        return dropped
    }

    /// Zips a long narrow loop (`loop` in face order) shut from its narrow places: repeatedly cuts off the quad
    /// (i, i+1, i+2, i+3) whose closing chord i–i+3 is shortest, or failing that the triangle (i, i+1, i+2), while that
    /// chord is at most `maxChord`, isn't already a mesh edge (`edges` = sorted directed edge keys, `added` = chords
    /// made by earlier fills, updated here) and the cut face
    /// turns the same way as the surface around it (`normals` = vertex normals; this skips the convex corners of real
    /// open boundaries). Slits along the rims of thin parts close as a strip of quads; wide holes and real open
    /// boundaries have no short chords and stay.
    /// Leaves the uncut rest in `loop` (empty when it closed completely); returns the number of faces appended.
    static func zip(_ loop: inout [Int32], positions: [Float], normals: [Float], maxChord: Float, edges: [UInt64],
                    added: inout Set<UInt64>, faceStart: inout [Int32], faceVerts: inout [Int32]) -> Int {
        @inline(__always) func p(_ a: Int32) -> SIMD3<Float> {
            let i = Int(a) * 3
            return SIMD3(positions[i], positions[i + 1], positions[i + 2])
        }
        @inline(__always) func nrm(_ a: Int32) -> SIMD3<Float> {
            let i = Int(a) * 3
            return SIMD3(normals[i], normals[i + 1], normals[i + 2])
        }
        /// The cut face (corners i…i+span) faces the same way as the surface at its inner corners.
        @inline(__always) func turnsRight(_ i: Int, _ span: Int, _ k: Int) -> Bool {
            let a = loop[i], b = loop[(i + 1) % k], c = loop[(i + 2) % k]
            if span == 2 { return dot(cross(p(b) - p(a), p(c) - p(b)), nrm(b)) > 0 }
            let d = loop[(i + 3) % k]
            return dot(cross(p(c) - p(a), p(d) - p(b)), nrm(b) + nrm(c)) > 0
        }
        @inline(__always) func dist2(_ a: Int32, _ b: Int32) -> Float {
            let i = Int(a) * 3, j = Int(b) * 3
            let dx = positions[i] - positions[j], dy = positions[i + 1] - positions[j + 1], dz = positions[i + 2] - positions[j + 2]
            return dx * dx + dy * dy + dz * dz
        }
        @inline(__always) func isEdge(_ a: Int32, _ b: Int32) -> Bool {
            let ka = UInt64(UInt32(a)), kb = UInt64(UInt32(b))
            return contains(edges, ka << 32 | kb) || contains(edges, kb << 32 | ka) || added.contains(min(ka, kb) << 32 | max(ka, kb))
        }
        let max2 = maxChord * maxChord
        var made = 0
        while loop.count > 4 {
            let k = loop.count
            var best = -1, span = 0
            var bestD = max2
            for i in 0..<k {                       // quads first
                let a = loop[i], b = loop[(i + 3) % k]
                let d = dist2(a, b)
                if d <= bestD && !isEdge(a, b) && turnsRight(i, 3, k) { bestD = d; best = i; span = 3 }
            }
            if best < 0 {
                for i in 0..<k {
                    let a = loop[i], b = loop[(i + 2) % k]
                    let d = dist2(a, b)
                    if d <= bestD && !isEdge(a, b) && turnsRight(i, 2, k) { bestD = d; best = i; span = 2 }
                }
            }
            if best < 0 { return made }
            let ca = UInt64(UInt32(loop[best])), cb = UInt64(UInt32(loop[(best + span) % k]))
            added.insert(min(ca, cb) << 32 | max(ca, cb))
            for s in 0...span { faceVerts.append(loop[(best + s) % k]) }
            faceStart.append(Int32(faceVerts.count))
            made += 1
            // drop the inner corners (highest index first so the lower one stays valid)
            let i1 = (best + 1) % k
            if span == 3 {
                let i2 = (best + 2) % k
                loop.remove(at: max(i1, i2)); loop.remove(at: min(i1, i2))
            } else {
                loop.remove(at: i1)
            }
        }
        if loop.count >= 3 {
            faceVerts.append(contentsOf: loop)
            faceStart.append(Int32(faceVerts.count))
            made += 1
        }
        loop.removeAll(keepingCapacity: true)
        return made
    }

    /// Merges triangle pairs sharing an edge into quads, greedily by how far the quad's corners are from 90° (worst
    /// corner), skipping quads with a corner under 20° or over 160°. Returns the number of merges.
    static func mergeTrianglePairs(_ mesh: inout PolyMesh) -> Int {
        let nf = mesh.faceCount
        // directed edge key a<<32|b → triangle face, for triangles only, sorted
        var keys = [(key: UInt64, face: Int32)]()
        for f in 0..<nf where mesh.faceSize(f) == 3 {
            let s = Int(mesh.faceStart[f])
            for i in 0..<3 {
                let a = UInt64(UInt32(mesh.faceVerts[s + i])), b = UInt64(UInt32(mesh.faceVerts[s + (i + 1) % 3]))
                keys.append((a << 32 | b, Int32(f)))
            }
        }
        if keys.isEmpty { return 0 }
        keys.sort { $0.key < $1.key }
        func find(_ k: UInt64) -> Int32 {
            var lo = 0, hi = keys.count
            while lo < hi { let m = (lo + hi) / 2; if keys[m].key < k { lo = m + 1 } else { hi = m } }
            return lo < keys.count && keys[lo].key == k ? keys[lo].face : -1
        }
        @inline(__always) func p(_ v: Int32) -> SIMD3<Float> { mesh.position(Int(v)) }
        // candidates: (badness, f1, f2, quad verts)
        var cand = [(bad: Float, f1: Int32, f2: Int32, q: (Int32, Int32, Int32, Int32))]()
        for e in keys {
            let x = Int32(truncatingIfNeeded: e.key >> 32), y = Int32(truncatingIfNeeded: e.key & 0xffff_ffff)
            guard x < y else { continue }                       // each undirected edge once
            let f2 = find(UInt64(UInt32(y)) << 32 | UInt64(UInt32(x)))
            guard f2 >= 0, f2 != e.face else { continue }
            func third(_ f: Int32, _ a: Int32, _ b: Int32) -> Int32 {
                let s = Int(mesh.faceStart[Int(f)])
                for i in 0..<3 { let v = mesh.faceVerts[s + i]; if v != a && v != b { return v } }
                return -1
            }
            let pv = third(e.face, x, y), r = third(f2, x, y)
            guard pv >= 0, r >= 0, pv != r else { continue }
            let q = (y, pv, x, r)                                // tri1 x→y→pv, tri2 y→x→r
            let vs = [q.0, q.1, q.2, q.3]
            var worst: Float = 0
            var ok = true
            for i in 0..<4 {
                let a = p(vs[(i + 3) % 4]) - p(vs[i]), b = p(vs[(i + 1) % 4]) - p(vs[i])
                let la = length(a), lb = length(b)
                guard la > 0, lb > 0 else { ok = false; break }
                let ang = acos(max(-1, min(1, dot(a, b) / (la * lb)))) * 180 / .pi
                if ang < 20 || ang > 160 { ok = false; break }
                worst = max(worst, abs(ang - 90))
            }
            if ok { cand.append((worst, e.face, f2, q)) }
        }
        cand.sort { $0.bad != $1.bad ? $0.bad < $1.bad : ($0.f1, $0.f2) < ($1.f1, $1.f2) }
        var taken = [Bool](repeating: false, count: nf)
        var replace = [Int32](repeating: -1, count: nf)          // f1 → candidate index; f2 → dropped (-2)
        var merges = 0
        for (ci, c) in cand.enumerated() where !taken[Int(c.f1)] && !taken[Int(c.f2)] {
            taken[Int(c.f1)] = true; taken[Int(c.f2)] = true
            replace[Int(c.f1)] = Int32(ci); replace[Int(c.f2)] = -2
            merges += 1
        }
        if merges == 0 { return 0 }
        var out = PolyMesh(positions: mesh.positions)
        for f in 0..<nf {
            let r = replace[f]
            if r == -2 { continue }
            if r >= 0 {
                let q = cand[Int(r)].q
                out.appendFace([q.0, q.1, q.2, q.3])
            } else {
                out.appendFace(mesh.faceVerts[Int(mesh.faceStart[f])..<Int(mesh.faceStart[f + 1])])
            }
        }
        mesh = out
        return merges
    }

    /// One linear subdivision step: every k-sided face becomes k quads around its centroid, with shared edge midpoints.
    /// Turns a quad-dominant mesh into pure quads (a triangle becomes 3 quads with a valence-3 centre).
    public static func subdivide(_ mesh: PolyMesh) -> PolyMesh {
        let nv = mesh.vertexCount, nf = mesh.faceCount
        // unique undirected edges, sorted by key; edge point id = nv + edge index
        var keys = [UInt64]()
        keys.reserveCapacity(mesh.faceVerts.count)
        for f in 0..<nf {
            let s = Int(mesh.faceStart[f]), k = mesh.faceSize(f)
            for i in 0..<k {
                let a = UInt32(mesh.faceVerts[s + i]), b = UInt32(mesh.faceVerts[s + (i + 1) % k])
                keys.append(UInt64(min(a, b)) << 32 | UInt64(max(a, b)))
            }
        }
        keys.sort()
        var edges = [UInt64]()
        edges.reserveCapacity(keys.count / 2 + 1)
        for k in keys where edges.last != k { edges.append(k) }
        func edgeIndex(_ a: Int32, _ b: Int32) -> Int {
            let k = UInt64(UInt32(min(a, b))) << 32 | UInt64(UInt32(max(a, b)))
            var lo = 0, hi = edges.count
            while lo < hi { let m = (lo + hi) / 2; if edges[m] < k { lo = m + 1 } else { hi = m } }
            return lo
        }
        var pos = mesh.positions
        pos.reserveCapacity((nv + edges.count + nf) * 3)
        for e in edges {
            let a = Int(e >> 32), b = Int(e & 0xffff_ffff)
            let m = (mesh.position(a) + mesh.position(b)) * 0.5
            pos.append(m.x); pos.append(m.y); pos.append(m.z)
        }
        var out = PolyMesh(positions: [])
        out.faceStart.reserveCapacity(mesh.faceVerts.count + 1)
        out.faceVerts.reserveCapacity(mesh.faceVerts.count * 4)
        for f in 0..<nf {
            let s = Int(mesh.faceStart[f]), k = mesh.faceSize(f)
            var c = SIMD3<Float>(repeating: 0)
            for i in 0..<k { c += mesh.position(Int(mesh.faceVerts[s + i])) }
            c /= Float(k)
            let cid = Int32(pos.count / 3)
            pos.append(c.x); pos.append(c.y); pos.append(c.z)
            for i in 0..<k {
                let prev = mesh.faceVerts[s + (i + k - 1) % k], v = mesh.faceVerts[s + i], next = mesh.faceVerts[s + (i + 1) % k]
                let eNext = Int32(nv + edgeIndex(v, next)), ePrev = Int32(nv + edgeIndex(prev, v))
                out.faceVerts.append(contentsOf: [v, eNext, cid, ePrev])
                out.faceStart.append(Int32(out.faceVerts.count))
            }
        }
        out.positions = pos
        return out
    }

    /// Area-weighted (Newell) vertex normals, unit or zero.
    static func vertexNormals(_ mesh: PolyMesh) -> [Float] {
        var acc = [Float](repeating: 0, count: mesh.vertexCount * 3)
        addFaceNormals(mesh, into: &acc)
        for v in 0..<mesh.vertexCount {
            let x = acc[v * 3], y = acc[v * 3 + 1], z = acc[v * 3 + 2]
            let l = (x * x + y * y + z * z).squareRoot()
            if l > 1e-20 { acc[v * 3] = x / l; acc[v * 3 + 1] = y / l; acc[v * 3 + 2] = z / l }
        }
        return acc
    }

    private static func addFaceNormals(_ mesh: PolyMesh, into acc: inout [Float]) {
        let p = mesh.positions
        for f in 0..<mesh.faceCount {
            let s = Int(mesh.faceStart[f]), e = Int(mesh.faceStart[f + 1])
            var nx: Float = 0, ny: Float = 0, nz: Float = 0
            for i in s..<e {
                let a = Int(mesh.faceVerts[i]), b = Int(mesh.faceVerts[i + 1 < e ? i + 1 : s])
                let ax = p[a * 3], ay = p[a * 3 + 1], az = p[a * 3 + 2]
                let bx = p[b * 3], by = p[b * 3 + 1], bz = p[b * 3 + 2]
                nx += (ay - by) * (az + bz); ny += (az - bz) * (ax + bx); nz += (ax - bx) * (ay + by)
            }
            for i in s..<e {
                let v = Int(mesh.faceVerts[i])
                acc[v * 3] += nx; acc[v * 3 + 1] += ny; acc[v * 3 + 2] += nz
            }
        }
    }

    /// Drops vertices no face uses, renumbering in order.
    static func compact(_ mesh: inout PolyMesh) {
        var map = [Int32](repeating: -1, count: mesh.vertexCount)
        var next: Int32 = 0
        var pos = [Float]()
        pos.reserveCapacity(mesh.positions.count)
        for i in 0..<mesh.faceVerts.count {
            let v = Int(mesh.faceVerts[i])
            if map[v] < 0 { map[v] = -2 }
        }
        for v in 0..<map.count where map[v] == -2 {
            map[v] = next; next += 1
            pos.append(mesh.positions[v * 3]); pos.append(mesh.positions[v * 3 + 1]); pos.append(mesh.positions[v * 3 + 2])
        }
        for i in 0..<mesh.faceVerts.count { mesh.faceVerts[i] = map[Int(mesh.faceVerts[i])] }
        mesh.positions = pos
    }

    /// Tangential Jacobi smoothing of the vertices that are not on a boundary edge.
    static func smooth(_ mesh: inout PolyMesh, rounds: Int) {
        let n = mesh.vertexCount
        if rounds <= 0 || n == 0 { return }
        let dkeys = directedKeys(mesh)
        var onBoundary = [Bool](repeating: false, count: n)
        var und = [UInt64]()
        und.reserveCapacity(dkeys.count * 2)
        for k in dkeys {
            let a = k >> 32, b = k & 0xFFFF_FFFF
            und.append(k); und.append(b << 32 | a)
            if !contains(dkeys, b << 32 | a) { onBoundary[Int(a)] = true; onBoundary[Int(b)] = true }
        }
        und.sort()
        var start = [Int32](repeating: 0, count: n + 1)
        var nbr = [Int32]()
        nbr.reserveCapacity(und.count)
        var prev = UInt64.max
        for k in und where k != prev {
            prev = k
            start[Int(k >> 32) + 1] += 1; nbr.append(Int32(truncatingIfNeeded: k & 0xFFFF_FFFF))
        }
        for v in 0..<n { start[v + 1] += start[v] }
        var acc = [Float](repeating: 0, count: n * 3)
        var next = mesh.positions
        for _ in 0..<rounds {
            for i in 0..<acc.count { acc[i] = 0 }
            addFaceNormals(mesh, into: &acc)
            let p = mesh.positions
            for v in 0..<n {
                let lo = Int(start[v]), hi = Int(start[v + 1])
                if onBoundary[v] || hi == lo { continue }
                var c = SIMD3<Float>.zero
                for s in lo..<hi { let u = Int(nbr[s]); c += SIMD3(p[u * 3], p[u * 3 + 1], p[u * 3 + 2]) }
                c /= Float(hi - lo)
                var nv = SIMD3<Float>(acc[v * 3], acc[v * 3 + 1], acc[v * 3 + 2])
                let l = length(nv)
                if l < 1e-20 { continue }
                nv /= l
                let pv = SIMD3<Float>(p[v * 3], p[v * 3 + 1], p[v * 3 + 2])
                let d = c - pv
                let np = pv + d - nv * dot(nv, d)
                next[v * 3] = np.x; next[v * 3 + 1] = np.y; next[v * 3 + 2] = np.z
            }
            mesh.positions = next
        }
    }
}
