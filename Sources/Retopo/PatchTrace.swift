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

    /// Regions, corners and boundary segments from the traced walls: `PatchPartitioner` (PatchPartition.swift,
    /// PatchSplit.swift, PatchSplitRegion.swift, PatchSplitShell.swift).
    private static func partition(_ mesh: TriMesh, S: PatchSurface, owner ownerIn: [Int32], singular: [Int8], quad: Float,
                                  layout: inout PatchLayout, report: inout LayoutReport) {
        var p = PatchPartitioner(mesh, S: S, owner: ownerIn, singular: singular, quad: quad, layout: layout, report: report)
        p.run()
        layout = p.layout
        report = p.report
    }

    static let chordHalfWidth = 2
    static let minRun = 2

    /// Cyclic runs shorter than `minRun` take the label of the run before them (until one run is left).
    static func smooth(_ L: inout [UInt8], minRun: Int) {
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

extension Array {
    mutating func rotate(toStartAt s: Int) {
        guard s > 0, s < count else { return }
        self = Array(self[s...] + self[..<s])
    }
}
