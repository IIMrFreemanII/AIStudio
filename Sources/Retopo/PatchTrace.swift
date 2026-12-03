import Foundation
import simd

// Patch layout, part 1: trace separatrices of the cross field from its singularities (round-robin, motorcycle style),
// block every mesh edge they cross, flood-fill regions, chain region boundaries, label sides, cut into segments.
//
// Data layout: everything per triangle / per corner is a flat array (Int32 indices, per-corner `owner` flags); the
// tracing loop works on plain structs and an append-only record stream (no allocation per step).

/// Per-triangle geometry and the piecewise-constant cross field.
struct PatchSurface {
    let pos: [SIMD3<Float>]
    let tris: [Int32]
    let opp: [Int32]
    var fn: [SIMD3<Float>] = []      // unit face normal (from the winding)
    var fu: [SIMD3<Float>] = []      // unit in-plane direction; the four directions are ±fu, ±(fn × fu)
    var fc: [SIMD3<Float>] = []      // centroid
    var fa: [Float] = []             // area
    var meanEdge: Float = 0

    init(_ mesh: TriMesh, directions: [Float]) {
        let nV = mesh.vertexCount, nT = mesh.triangleSlots
        var p = [SIMD3<Float>](repeating: .zero, count: nV)
        for v in 0..<nV { p[v] = SIMD3(mesh.positions[v * 3], mesh.positions[v * 3 + 1], mesh.positions[v * 3 + 2]) }
        pos = p
        tris = mesh.tris
        opp = mesh.opposite
        fn.reserveCapacity(nT); fu.reserveCapacity(nT); fc.reserveCapacity(nT); fa.reserveCapacity(nT)
        var edgeSum: Double = 0
        for t in 0..<nT {
            let i0 = Int(tris[3 * t]), i1 = Int(tris[3 * t + 1]), i2 = Int(tris[3 * t + 2])
            let a = p[i0], b = p[i1], c = p[i2]
            var n = cross(b - a, c - a)
            let l = length(n)
            n = l > 1e-30 ? n / l : SIMD3(0, 0, 1)
            fn.append(n)
            fa.append(l * 0.5)
            fc.append((a + b + c) / 3)
            edgeSum += Double(length(b - a) + length(c - b) + length(a - c))
            // reference: vertex 0's direction in the face plane; the others matched to it (±u, ±n×u), averaged
            func dir(_ i: Int) -> SIMD3<Float> {
                RoSy.tangent(SIMD3(directions[i * 3], directions[i * 3 + 1], directions[i * 3 + 2]), n) ?? .zero
            }
            var ref = dir(i0)
            if ref == .zero { ref = RoSy.fallbackTangent(n) }
            var sum = ref
            for i in [i1, i2] {
                let q = dir(i)
                if q == .zero { continue }
                let w = cross(n, q)
                var best = q, bd = dot(q, ref)
                for cand in [-q, w, -w] { let d = dot(cand, ref); if d > bd { bd = d; best = cand } }
                sum += best
            }
            fu.append(RoSy.tangent(sum, n) ?? ref)
        }
        meanEdge = nT > 0 ? Float(edgeSum / Double(nT * 3)) : 0
    }

    /// Where a ray from p (in face f's plane) along d leaves the face, not through the entry edge (local corner
    /// `entryK`, -1 = none). Returns the local corner k opposite the exit edge, the distance, and the barycentrics there.
    @inline(__always)
    func exitStep(_ f: Int, _ p: SIMD3<Float>, _ d: SIMD3<Float>, entryK: Int) -> (k: Int, t: Float, lam: SIMD3<Float>)? {
        let a = pos[Int(tris[3 * f])], b = pos[Int(tris[3 * f + 1])], c = pos[Int(tris[3 * f + 2])]
        let n = cross(b - a, c - a)
        let twoA = length(n)
        if twoA < 1e-30 { return nil }
        let nu = n / twoA
        let ga = cross(nu, c - b) / twoA, gb = cross(nu, a - c) / twoA, gc = cross(nu, b - a) / twoA
        let lam = SIMD3(dot(ga, p - b), dot(gb, p - c), dot(gc, p - a))
        let mu = SIMD3(dot(ga, d), dot(gb, d), dot(gc, d))
        var bk = -1
        var bt = Float.greatestFiniteMagnitude
        for k in 0..<3 where k != entryK && mu[k] < -1e-9 {
            let t = max(lam[k], 0) / -mu[k]
            if t < bt { bt = t; bk = k }
        }
        if bk < 0 { return nil }
        var e = lam + mu * bt
        e = simd_max(e, .zero)
        return (bk, bt, e)
    }

    /// The point on the exit edge (opposite local corner k) for the barycentrics `lam` at the exit.
    @inline(__always)
    func edgePoint(_ f: Int, _ k: Int, _ lam: SIMD3<Float>) -> SIMD3<Float> {
        let v1 = pos[Int(tris[3 * f + (k + 1) % 3])], v2 = pos[Int(tris[3 * f + (k + 2) % 3])]
        let w1 = lam[(k + 1) % 3], w2 = lam[(k + 2) % 3]
        let s = w1 + w2 > 1e-20 ? w2 / (w1 + w2) : 0.5
        return v1 + (v2 - v1) * s
    }

    /// Rotates direction d about the edge opposite local corner k of face f into the plane of the neighbour g.
    @inline(__always)
    func unfold(_ d: SIMD3<Float>, _ f: Int, _ k: Int, _ g: Int) -> SIMD3<Float> {
        let v1 = pos[Int(tris[3 * f + (k + 1) % 3])], v2 = pos[Int(tris[3 * f + (k + 2) % 3])]
        let el = length(v2 - v1)
        if el < 1e-30 { return d }
        let e = (v2 - v1) / el
        let wf = cross(e, fn[f]), wg = cross(e, fn[g])
        let lf = length(wf), lg = length(wg)
        if lf < 1e-12 || lg < 1e-12 { return d }
        let r = dot(d, e) * e + dot(d, wf / lf) * (wg / lg)
        let l = length(r)
        return l > 1e-12 ? r / l : d
    }

    /// The r-th best (0 = nearest to d) of the face's four directions.
    @inline(__always)
    func snapCandidate(_ f: Int, _ d: SIMD3<Float>, _ r: Int) -> SIMD3<Float> {
        let u = fu[f], v = cross(fn[f], u)
        let du = dot(d, u), dv = dot(d, v)
        let su: Float = du >= 0 ? 1 : -1, sv: Float = dv >= 0 ? 1 : -1
        if abs(du) >= abs(dv) {
            switch r { case 0: return u * su; case 1: return v * sv; case 2: return -v * sv; default: return -u * su }
        }
        switch r { case 0: return v * sv; case 1: return u * su; case 2: return -u * su; default: return -v * sv }
    }

    /// Walks straight from p in face f0 along d for `len`, unfolding across edges; returns the arriving direction and face.
    func walkStraight(_ f0: Int, _ p0: SIMD3<Float>, _ d0: SIMD3<Float>, len: Float) -> (d: SIMD3<Float>, face: Int) {
        var f = f0, p = p0, d = d0, rem = len, entry = -1
        for _ in 0..<64 {
            guard let s = exitStep(f, p, d, entryK: entry < 0 ? -1 : entry % 3), s.t < rem else { break }
            let oc = opp[3 * f + s.k]
            if oc < 0 { break }
            rem -= s.t
            let q = edgePoint(f, s.k, s.lam)
            d = unfold(d, f, s.k, Int(oc) / 3)
            f = Int(oc) / 3; entry = Int(oc); p = q
        }
        return (d, f)
    }
}

private struct Particle {
    var face: Int32
    var entry: Int32            // global corner of the entry edge in `face`, -1 at the start
    var p: SIMD3<Float>
    var d: SIMD3<Float>
    var travelled: Float = 0
    var steps: Int32 = 0
    var sing: Int32             // singularity index
    var state: UInt8 = 0        // 0 active, 1 border, 2 T-junction, 3 reached a singularity, 4 too long, 5 stuck
    var homing: Int32 = -1      // singularity index being steered to; -2 = steered to `target` (a neighbouring trail)
    var target = SIMD3<Float>.zero
    var parRun: Float = 0       // distance run side by side with another separatrix
    var homingSteps: Int32 = 0
    var first = true
    var last: Int32             // newest record
}

private struct Tracer {
    let s: PatchSurface
    var owner: [Int32]          // per corner: singularity that crossed the edge first, -1 = free (set on both corners)
    let nearSing: [Int32]       // per triangle: singularity whose snap zone it lies in, -1 none
    let singFace: [Int32]
    let meanEdge: Float
    let maxTravel: Float
    var recPoint: [SIMD3<Float>] = []
    var recPrev: [Int32] = []
    var parts: [Particle] = []

    static let prefixSteps: Int32 = 6   // siblings of one singularity may share their first edges
    static let homingCap: Int32 = 24
    var vcorner: [Int32] = []
    var trailOwner: [Int32] = []        // per vertex: particle + 1 that crossed an edge at it first, 0 none
    var trailDir: [SIMD3<Float>] = []
    var vstamp: [Int32] = []
    var stampN: Int32 = 0
    var vqueue: [Int32] = []
    var quad: Float = 0                 // absolute quad edge length

    /// The nearest vertex within quad/2 of q that carries another particle's trail running roughly parallel to d (< 30°).
    mutating func parallelTrail(_ g: Int, _ q: SIMD3<Float>, _ d: SIMD3<Float>, _ pid: Int32) -> SIMD3<Float>? {
        let rho = PatchTracer.parallelRadius * quad
        stampN += 1
        vqueue.removeAll(keepingCapacity: true)
        for k in 0..<3 { let v = s.tris[3 * g + k]; vstamp[Int(v)] = stampN; vqueue.append(v) }
        var best: SIMD3<Float>? = nil
        var bestD = Float.infinity
        var qi = 0
        while qi < vqueue.count {
            let v = Int(vqueue[qi]); qi += 1
            let pv = s.pos[v]
            let dist = length(pv - q)
            let o = trailOwner[v]
            if o != 0 && o != pid + 1 && abs(dot(d, trailDir[v])) > 0.866 && dist <= rho && dist < bestD { bestD = dist; best = pv }
            let c0 = vcorner[v]
            if c0 < 0 { continue }
            var c = c0
            var n = 0
            while n < 64 {
                for w in [s.tris[Int(TriMesh.next(c))], s.tris[Int(TriMesh.prev(c))]] where vstamp[Int(w)] != stampN {
                    vstamp[Int(w)] = stampN
                    if length(s.pos[Int(w)] - q) <= rho { vqueue.append(w) }
                }
                let o2 = s.opp[Int(TriMesh.next(c))]
                if o2 < 0 { break }
                c = TriMesh.next(o2)
                if c == c0 { break }
                n += 1
            }
            if c != c0 && n < 64 {      // open fan: also swing the other way from the start
                var u = c0
                var m = 0
                while m < 64 {
                    let o2 = s.opp[Int(TriMesh.prev(u))]
                    if o2 < 0 { break }
                    u = TriMesh.prev(o2)
                    for w in [s.tris[Int(TriMesh.next(u))], s.tris[Int(TriMesh.prev(u))]] where vstamp[Int(w)] != stampN {
                        vstamp[Int(w)] = stampN
                        if length(s.pos[Int(w)] - q) <= rho { vqueue.append(w) }
                    }
                    m += 1
                }
            }
        }
        return best
    }

    @inline(__always)
    mutating func record(_ q: SIMD3<Float>, _ p: inout Particle) {
        recPoint.append(q); recPrev.append(p.last); p.last = Int32(recPoint.count - 1)
    }

    mutating func advance(_ i: Int) {
        var p = parts[i]
        let f = Int(p.face)
        let entryK = p.entry < 0 ? -1 : Int(p.entry % 3)
        var d = p.d
        var found: (k: Int, t: Float, lam: SIMD3<Float>)? = nil
        if p.homing != -1 {
            let target = p.homing >= 0 ? s.fc[Int(singFace[Int(p.homing)])] : p.target
            let nf = s.fn[f]
            let to = target - p.p
            let v = to - nf * dot(nf, to)
            let l = length(v)
            if l > 1e-9 { d = v / l; found = s.exitStep(f, p.p, d, entryK: entryK) }
        } else if p.first {
            found = s.exitStep(f, p.p, d, entryK: entryK)
        } else {
            for r in 0..<4 {
                d = s.snapCandidate(f, p.d, r)
                found = s.exitStep(f, p.p, d, entryK: entryK)
                if found != nil { break }
            }
        }
        guard let e = found else { p.state = 5; parts[i] = p; return }
        let c = 3 * f + e.k
        let oc = s.opp[c]
        p.travelled += e.t
        let q = s.edgePoint(f, e.k, e.lam)
        if oc < 0 { record(q, &p); p.state = 1; parts[i] = p; return }
        if owner[c] >= 0 {
            if !(owner[c] == p.sing && p.steps < Tracer.prefixSteps) {
                record(q, &p); p.state = 2; parts[i] = p; return
            }
        } else {
            owner[c] = p.sing; owner[Int(oc)] = p.sing
        }
        for k in 1...2 {
            let v = Int(s.tris[3 * f + (e.k + k) % 3])
            if trailOwner[v] == 0 { trailOwner[v] = Int32(i) + 1; trailDir[v] = d }
        }
        record(q, &p)
        let g = Int(oc) / 3
        p.d = s.unfold(d, f, e.k, g)
        p.face = Int32(g); p.entry = oc; p.p = q; p.steps += 1; p.first = false
        if p.travelled > maxTravel { p.state = 4; parts[i] = p; return }
        if p.homing >= 0 {
            if Int32(g) == singFace[Int(p.homing)] {
                record(s.fc[g], &p); p.state = 3
            } else {
                p.homingSteps += 1
                if p.homingSteps > Tracer.homingCap { p.state = 5 }
            }
        } else if p.homing == -2 {
            p.homingSteps += 1
            if p.homingSteps > 10 { p.state = 5 }
        } else {
            let ns = nearSing[g]
            if ns >= 0 && (ns != p.sing || p.travelled >= 4 * meanEdge) {
                p.homing = ns
                if Int32(g) == singFace[Int(ns)] { record(s.fc[g], &p); p.state = 3 }
            }
            // QuadWild's lines don't run side by side: after about a quad of it, steer onto the other line and end there
            if p.homing == -1 && p.state == 0 && p.steps >= Tracer.prefixSteps {
                if let tp = parallelTrail(g, q, p.d, Int32(i)) {
                    p.parRun += e.t
                    if p.parRun > quad { p.homing = -2; p.target = tp; p.homingSteps = 0 }
                } else { p.parRun = 0 }
            }
        }
        parts[i] = p
    }
}

extension PatchTracer {
    /// Both × the quad size: a separatrix this close to another's trail and parallel to it is stopped; a region whose
    /// mean width is under this is a sliver and gets merged.
    static let parallelRadius: Float = 1.0
    static let sliverWidth: Float = 1.0
    static let cancelRadius: Float = 1.5
    /// A region made four-sided by dropping corners must have opposite sides within this ratio.
    static let acceptImbalance: Float = 3.5
    /// A valid region whose opposite sides differ more than this is centre-split again.
    static let splitImbalance: Float = 2.5
    /// A valid region more lopsided than this is merged into a neighbour and split again.
    static let mergeImbalance: Float = 4.0

    static func traceLayout(_ mesh: TriMesh, normals: [Float], field: OrientationField,
                            options: LayoutOptions) -> (layout: PatchLayout, report: LayoutReport) {
        let t0 = Date()
        var layout = PatchLayout()
        var report = LayoutReport()
        let nT = mesh.triangleSlots, nV = mesh.vertexCount
        guard nT > 0, field.directions.count == mesh.positions.count, field.singularity.count == nT,
              mesh.liveTriangleCount == nT else {
            return (layout, report)
        }
        let S = PatchSurface(mesh, directions: field.directions)
        let L = S.meanEdge
        var lo = SIMD3<Float>(repeating: .infinity), hi = SIMD3<Float>(repeating: -.infinity)
        for p in S.pos { lo = simd_min(lo, p); hi = simd_max(hi, p) }
        let diag = length(hi - lo)

        // singular faces
        var singFace = [Int32]()
        for t in 0..<nT where field.singularity[t] != 0 { singFace.append(Int32(t)) }
        report.singularities = singFace.count
        let quadSize = options.quadSize > 0 ? options.quadSize : 4 * L

        // A +1/4 and a -1/4 closer than about a quad and a half cancel each other (a dislocation, no real pole):
        // neither gets separatrices or a forced corner.
        var singKind = field.singularity
        do {
            var pairs = [(Float, Int, Int)]()
            let r2 = PatchTracer.cancelRadius * quadSize
            for (i, a) in singFace.enumerated() where field.singularity[Int(a)] == 1 {
                for (j, b) in singFace.enumerated() where field.singularity[Int(b)] == 3 {
                    let d = length(S.fc[Int(a)] - S.fc[Int(b)])
                    if d < r2 { pairs.append((d, i, j)) }
                }
            }
            pairs.sort { $0.0 != $1.0 ? $0.0 < $1.0 : ($0.1 != $1.1 ? $0.1 < $1.1 : $0.2 < $1.2) }
            var used = [Bool](repeating: false, count: singFace.count)
            for (_, i, j) in pairs where !used[i] && !used[j] {
                used[i] = true; used[j] = true
                singKind[Int(singFace[i])] = 0; singKind[Int(singFace[j])] = 0
            }
            singFace = singFace.enumerated().filter { !used[$0.offset] }.map { $0.element }
        }

        // snap zones: faces whose centroid lies within snapRadius × L of a singular centroid
        var nearSing = [Int32](repeating: -1, count: nT)
        var nearDist = [Float](repeating: .infinity, count: nT)
        var stamp = [Int32](repeating: -1, count: nT)
        var queue = [Int32]()
        let rad = options.snapRadius * L
        for (si, sf) in singFace.enumerated() {
            let c0 = S.fc[Int(sf)]
            queue.removeAll(keepingCapacity: true)
            queue.append(sf); stamp[Int(sf)] = Int32(si)
            var qi = 0
            while qi < queue.count {
                let t = Int(queue[qi]); qi += 1
                let dist = length(S.fc[t] - c0)
                if dist < nearDist[t] { nearDist[t] = dist; nearSing[t] = Int32(si) }
                for k in 0..<3 {
                    let o = S.opp[3 * t + k]
                    if o < 0 { continue }
                    let g = Int(o) / 3
                    if stamp[g] == Int32(si) { continue }
                    if length(S.fc[g] - c0) <= rad { stamp[g] = Int32(si); queue.append(Int32(g)) }
                }
            }
        }

        var tr = Tracer(s: S, owner: [Int32](repeating: -1, count: nT * 3), nearSing: nearSing,
                        singFace: singFace, meanEdge: L, maxTravel: options.maxLength * diag)
        tr.vcorner = mesh.vertexCorner
        tr.trailOwner = [Int32](repeating: 0, count: nV)
        tr.trailDir = [SIMD3<Float>](repeating: .zero, count: nV)
        tr.vstamp = [Int32](repeating: 0, count: nV)
        tr.quad = quadSize
        // start directions
        let samples = 36
        for (si, sf) in singFace.enumerated() {
            let f = Int(sf)
            let c = S.fc[f], n = S.fn[f]
            let e1 = RoSy.tangent(S.pos[Int(S.tris[3 * f])] - c, n) ?? RoSy.fallbackTangent(n)
            let e2 = cross(n, e1)
            var err = [Float](repeating: 0, count: samples)
            var dirs = [SIMD3<Float>](repeating: .zero, count: samples)
            for k in 0..<samples {
                let th = 2 * Float.pi * Float(k) / Float(samples)
                let d = e1 * cos(th) + e2 * sin(th)
                dirs[k] = d
                let w = S.walkStraight(f, c, d, len: 1.5 * L)
                let u = S.fu[w.face], v = cross(S.fn[w.face], u)
                err[k] = acos(min(1, max(abs(dot(w.d, u)), abs(dot(w.d, v))))) * 180 / .pi
            }
            var cand = [Int]()
            for k in 0..<samples {
                let a = err[(k + samples - 1) % samples], b = err[k], c2 = err[(k + 1) % samples]
                if b < 15 && b < a && b <= c2 { cand.append(k) }
            }
            cand.sort { err[$0] != err[$1] ? err[$0] < err[$1] : $0 < $1 }
            let want = singKind[f] == 1 ? 3 : 5
            var chosen = [Int]()
            for k in cand where chosen.count < want {
                var ok = true
                for j in chosen {
                    var da = abs(Float(k - j)) * 360 / Float(samples)
                    if da > 180 { da = 360 - da }
                    if da < options.minSeparation { ok = false; break }
                }
                if ok { chosen.append(k) }
            }
            chosen.sort()
            for k in chosen {
                let start = Int32(tr.recPoint.count)
                tr.recPoint.append(c); tr.recPrev.append(-1)
                tr.parts.append(Particle(face: sf, entry: -1, p: c, d: dirs[k], sing: Int32(si), last: start))
            }
        }
        // round-robin: one face step per active particle per round
        var active = Array(0..<tr.parts.count)
        while !active.isEmpty {
            var w = 0
            for idx in 0..<active.count {
                let i = active[idx]
                tr.advance(i)
                if tr.parts[i].state == 0 { active[w] = i; w += 1 }
            }
            active.removeSubrange(w...)
        }
        report.separatrices = tr.parts.count
        for p in tr.parts {
            if p.state == 4 { report.unfinished += 1 }
            var pts = [SIMD3<Float>]()
            var r = p.last
            while r >= 0 { pts.append(tr.recPoint[Int(r)]); r = tr.recPrev[Int(r)] }
            pts.reverse()
            layout.lines.append(pts, closed: false, label: p.state == 4 ? "sep.unfinished" : "sep")
        }
        let t1 = Date()
        report.traceSeconds = t1.timeIntervalSince(t0)

        partition(mesh, S: S, owner: tr.owner, singular: singKind, quad: quadSize,
                  layout: &layout, report: &report)
        report.partitionSeconds = Date().timeIntervalSince(t1)
        return (layout, report)
    }

    // MARK: partition

    private static func partition(_ mesh: TriMesh, S: PatchSurface, owner ownerIn: [Int32], singular: [Int8], quad: Float,
                                  layout: inout PatchLayout, report: inout LayoutReport) {
        let nT = mesh.triangleSlots, nV = mesh.vertexCount
        let tris = mesh.tris, opp = mesh.opposite
        var owner = ownerIn

        // a triangle that all three crossed edges cut off would be a region of its own: join it to one neighbour
        @inline(__always) func openCount(_ t: Int) -> Int {
            var n = 0
            for k in 0..<3 where opp[3 * t + k] >= 0 && owner[3 * t + k] < 0 { n += 1 }
            return n
        }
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

        // regions: flood fill through uncrossed edges
        var triRegion = [Int32](repeating: -1, count: nT)
        var count: Int32 = 0
        var stack = [Int32]()
        func floodFill() {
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

        // vertices of singular faces: a region boundary passing one has a corner there (a pole is a corner of every
        // sector around it; the field frame is useless right at a pole, so corners there are forced, not measured)
        var singVertex = [Int32](repeating: -1, count: nV)
        for t in 0..<nT where singular[t] != 0 {
            for k in 0..<3 { let v = Int(tris[3 * t + k]); if singVertex[v] < 0 { singVertex[v] = Int32(t) } }
        }

        // per-region results of one analysis pass. Every disk region (one boundary loop) keeps its loop and corners
        // (CSR), whether it is a quad or not; `valid` marks the four-cornered ones.
        var loopStart = [Int32](), loopVerts = [Int32](), loopHE = [Int32](), loopSide = [UInt8]()
        var cornStart = [Int32](), cornIdx = [Int32]()
        var valid = [UInt8](), firstCorner = [Int32](), isNode = [UInt8]()
        var regionArea = [Float](), regionPerimeter = [Float](), loopsOf = [Int]()
        var bStartG = [Int32](), bCornerG = [Int32]()
        var fixedByRegion = [[Int32]?]()    // corners forced by a split (vertex ids); nil = detect them
        var posOf = [Int32](repeating: 0, count: nV), posSeen = [Int32](repeating: 0, count: nV)
        var posN: Int32 = 0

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
        func detectCorners(_ HE: [Int32], _ V: [Int32], fixed: [Int32]?, label: inout [UInt8]) -> (corners: [Int], ok: Bool) {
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
                smooth(&label, minRun: minRun)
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
        func analyze() {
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
        var mergedCount = 0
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

        // dangling walls inside a region (same region on both sides) would pocket the pieces of a split: lift them
        for c in 0..<(nT * 3) where owner[c] >= 0 {
            let o = opp[c]
            if o >= 0 && triRegion[c / 3] == triRegion[Int(o) / 3] { owner[c] = -1; owner[Int(o)] = -1 }
        }

        // report before the split pass
        do {
            let Rn = Int(count)
            for r in 0..<Rn {
                if valid[r] != 0 { report.validBeforeSplit += 1 }
                if loopsOf[r] != 1 { report.nonDiskRegions += 1 } else {
                    report.cornerHistogram[min(Int(cornStart[r + 1] - cornStart[r]), 8)] += 1
                }
            }
        }

        // MARK: split pass
        // Regions that are not four-sided get walls (edge paths inside them) or forced corners, then everything is
        // flood-filled and analysed again with the forced corners. A failed region is left as it is.
        do {
            var dist = [Float](repeating: 0, count: nV), prevV = [Int32](repeating: -1, count: nV)
            var dseen = [Int32](repeating: 0, count: nV)
            var vBound = [Int32](repeating: 0, count: nV), vBlock = vBound, vTarget = vBound
            var dN: Int32 = 0, boundN: Int32 = 0, blockN: Int32 = 0, targetN: Int32 = 0
            var heapD = [Float](), heapV = [Int32]()
            var nbuf = [Int32]()
            var ltag = [Int32](repeating: 0, count: nT), lseen = [Int32](repeating: 0, count: nT)
            var lN: Int32 = 0
            var rtStart = [Int32](), rtList = [Int32]()
            let vcorner = mesh.vertexCorner
            let wallMark: Int32 = 0x3fff_ffff
            var edgeTree = [UInt8](repeating: 0, count: nT * 3), edgeCo = [UInt8](repeating: 0, count: nT * 3)
            var cseen = [Int32](repeating: 0, count: nT)
            var cN: Int32 = 0
            var vAnc = [Int32](repeating: 0, count: nV)
            var ancN: Int32 = 0
            var tflag = [UInt8](repeating: 0, count: nT)
            var cutShellCount = 0, mergedLeftoverCount = 0

            func heapLess(_ a: Int, _ b: Int) -> Bool {
                heapD[a] != heapD[b] ? heapD[a] < heapD[b] : heapV[a] < heapV[b]
            }
            func heapPush(_ d: Float, _ v: Int32) {
                heapD.append(d); heapV.append(v)
                var i = heapD.count - 1
                while i > 0 {
                    let p = (i - 1) / 2
                    if !heapLess(i, p) { break }
                    heapD.swapAt(i, p); heapV.swapAt(i, p)
                    i = p
                }
            }
            func heapPop() -> (Float, Int32) {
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
            /// Neighbours of v along edges of triangles of region r (duplicates possible).
            func regionNeighbors(_ v: Int, _ r: Int32, _ out: inout [Int32]) {
                let c0 = vcorner[v]
                if c0 < 0 { return }
                var c = c0
                var open = false
                var n = 0
                while n < 256 {
                    if triRegion[Int(c) / 3] == r { out.append(tris[Int(TriMesh.next(c))]); out.append(tris[Int(TriMesh.prev(c))]) }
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
                        if triRegion[Int(u) / 3] == r { out.append(tris[Int(TriMesh.next(u))]); out.append(tris[Int(TriMesh.prev(u))]) }
                        n += 1
                    }
                }
            }
            /// Dijkstra over region r's edges. Boundary vertices (stamped `vBound`) and blocked ones (`vBlock`) are not
            /// entered, except targets (`vTarget`). Stops at the first target popped (returned); -1 = none reached.
            func dijkstra(_ r: Int32, _ sources: [Int32], stopAtTarget: Bool) -> Int32 {
                dN += 1
                heapD.removeAll(keepingCapacity: true); heapV.removeAll(keepingCapacity: true)
                for s in sources { dist[Int(s)] = 0; dseen[Int(s)] = dN; prevV[Int(s)] = -1; heapPush(0, s) }
                while !heapD.isEmpty {
                    let (d, v) = heapPop()
                    if d > dist[Int(v)] { continue }
                    if stopAtTarget && vTarget[Int(v)] == targetN { return v }
                    nbuf.removeAll(keepingCapacity: true)
                    regionNeighbors(Int(v), r, &nbuf)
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
            var wallC = [Int32](), wallOldC = [Int32](), wallOldO = [Int32]()
            func placeWall(_ a: Int32, _ b: Int32) -> Bool {
                let c = edgeCorner(a, b)
                if c < 0 { return false }
                let o = opp[Int(c)]
                wallC.append(c); wallOldC.append(owner[Int(c)]); wallOldO.append(o >= 0 ? owner[Int(o)] : -1)
                owner[Int(c)] = wallMark
                if o >= 0 { owner[Int(o)] = wallMark }
                return true
            }
            func liftWalls() {
                for i in stride(from: wallC.count - 1, through: 0, by: -1) {
                    let c = wallC[i]
                    owner[Int(c)] = wallOldC[i]
                    let o = opp[Int(c)]
                    if o >= 0 { owner[Int(o)] = wallOldO[i] }
                }
                wallC.removeAll(keepingCapacity: true); wallOldC.removeAll(keepingCapacity: true); wallOldO.removeAll(keepingCapacity: true)
            }
            /// Labels region r's triangles by connected component through uncrossed edges (ltag); returns the count.
            func labelComponents(_ r: Int) -> Int {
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
            func stampLoop(_ V: [Int32]) { for v in V { vBound[Int(v)] = boundN } }

            var fails = [String: Int]()
            var pending = [(seed: Int32, corners: [Int32])]()
            var splitCount = 0, annulusCount = 0, padded = 0, dropped = 0, fallbackQuads = 0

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
            var balancePass = false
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
                var handled = [Bool](repeating: false, count: Rn)
                var progressed = false
                var label = [UInt8]()

                for r in 0..<Rn where valid[r] == 0 || (balancePass && loopsOf[r] == 1 && loopStart[r + 1] > loopStart[r]
                                                       && loopImbalance(Int(loopStart[r]), Int(loopStart[r + 1] - loopStart[r]),
                                                                        cornIdx[Int(cornStart[r])..<Int(cornStart[r + 1])].map { Int($0) }) > PatchTracer.splitImbalance) {
                    let forced = valid[r] != 0
                    if loopsOf[r] == 1 && loopStart[r + 1] > loopStart[r] {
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
                            continue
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
                            continue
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
                            if failed || cs.count != 4 { fails["pad", default: 0] += 1; continue }
                            pending.append((HE[0] / 3, cs.map { V[$0] }))
                            padded += 4 - k; dropped += cleanDrops
                            handled[r] = true; progressed = true
                            continue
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
                                continue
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
                            if done { continue }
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
                                regionNeighbors(Int(V[jj]), Int32(r), &nbuf)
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
                    } else if loopsOf[r] == 0 {
                        // closed shell (a whole component with no walls): cut it along the boundary of the set of
                        // triangles within half the largest distance of a seed. The seed is one vertex for a sphere-like
                        // shell, and the shortest non-separating cycle (tree-cotree) for a torus-like one; the two curves
                        // of the level set split a torus into two annuli, a sphere into two disks.
                        let tA = Int(rtStart[r]), tB = Int(rtStart[r + 1])
                        if tB - tA < 8 { continue }
                        posN += 1
                        var vCount = 0
                        for ti in tA..<tB {
                            let t = Int(rtList[ti])
                            for kk in 0..<3 { let v = Int(tris[3 * t + kk]); if posSeen[v] != posN { posSeen[v] = posN; vCount += 1 } }
                        }
                        let g4 = 4 - 2 * vCount + (tB - tA)          // 4 × genus
                        if g4 < 0 || g4 % 4 != 0 { fails["shell genus", default: 0] += 1; continue }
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
                        if seeds.isEmpty { fails["shell cycle", default: 0] += 1; continue }
                        blockN += 1; targetN += 1
                        _ = dijkstra(Int32(r), seeds, stopAtTarget: false)
                        var dmax: Float = 0
                        for ti in tA..<tB {
                            let t = Int(rtList[ti])
                            for kk in 0..<3 { let v = Int(tris[3 * t + kk]); if dseen[v] == dN && dist[v] > dmax { dmax = dist[v] } }
                        }
                        if dmax <= 0 { fails["shell flat", default: 0] += 1; continue }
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
                        if labelComponents(r) != 2 { fails["shell comps", default: 0] += 1; liftWalls(); continue }
                        handled[r] = true; progressed = true
                        cutShellCount += 1
                    } else if loopsOf[r] >= 2 && loopsOf[r] <= 8 {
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
                        if loopsHE.count < 2 || loopsHE.contains(where: { $0.count < 3 }) { fails["ann loops", default: 0] += 1; continue }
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
                        if hit1 < 0 { fails["ann cut1", default: 0] += 1; continue }
                        let cut1 = pathBack(hit1)
                        var bi0 = 0
                        for (li, lv) in loopsV.enumerated() where li != ai && lv.contains(hit1) { bi0 = li }
                        let B = loopsV[bi0]
                        let aS = cut1.first!, bS = cut1.last!
                        guard let aSi = A.firstIndex(of: aS) else { continue }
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

    static let chordHalfWidth = 2
    static let minRun = 2

    /// Cyclic runs shorter than `minRun` take the label of the run before them (until one run is left).
    private static func smooth(_ L: inout [UInt8], minRun: Int) {
        let m = L.count
        var changed = true
        while changed {
            changed = false
            var s0 = -1
            for i in 0..<m where L[i] != L[(i + m - 1) % m] { s0 = i; break }
            if s0 < 0 { return }
            var i = s0, seen = 0
            while seen < m {
                var len = 1
                while seen + len < m && L[(i + len) % m] == L[i] { len += 1 }
                if len < minRun {
                    let prev = L[(i + m - 1) % m]
                    for j in 0..<len { L[(i + j) % m] = prev }
                    changed = true
                    break
                }
                i = (i + len) % m
                seen += len
            }
        }
    }
}

private extension Array {
    mutating func rotate(toStartAt s: Int) {
        guard s > 0, s < count else { return }
        self = Array(self[s...] + self[..<s])
    }
}
