import Foundation
import simd

/// What `SupportLoops.insert` did.
public struct SupportLoopReport: Sendable, Codable, Equatable {
    public var creaseEdges = 0     // quad mesh edges found lying on creases (before cutting)
    public var rings = 0           // loop cuts made
    public var ringFaces = 0       // quads split
    public var skippedRings = 0    // rings that visit a face twice, or hit a non-quad face (left uncut)
    public var seconds = 0.0
    public init() {}
}

/// Support (holding) edge loops beside creases of a finished quad mesh, made as loop cuts.
///
/// The quads next to a crease edge form an edge ring (the rails, perpendicular to the crease, chained through opposite
/// edges). Cutting every quad of the ring adds one edge loop parallel to the crease. Cutting a whole ring keeps the
/// mesh pure quads with no T-junctions.
public enum SupportLoops {
    /// Cuts `loops` support loops beside every crease edge, on both sides, at `width` (absolute distance from the
    /// crease side; on each cut edge clamped to 40 % of its length). `onCrease(p)` says whether a point lies on a crease
    /// (the caller passes a closure over its crease guide lines). Positions of new vertices are linear on their edges;
    /// the caller projects them onto the surface afterwards.
    ///
    /// With `loops` = 2 the crease edges are found again in the cut mesh, so the second pass's quad beside the crease is
    /// the thin quad between the crease and loop 1: its cut lands between them. The distance is measured from the near
    /// end (the end on the crease) of each cut edge, and that edge is only `width` long, so the cut sits at 40 % of
    /// `width` from the crease.
    public static func insert(_ mesh: inout PolyMesh, loops: Int, width: Float,
                              onCrease: (SIMD3<Float>) -> Bool) -> SupportLoopReport {
        var report = SupportLoopReport()
        let t0 = Date()
        var w = Work()
        for pass in 0..<max(0, loops) {
            w.buildTable(mesh)
            // crease edges of the mesh as it is now, and one seed rail per quad beside each
            w.seedNear.removeAll(keepingCapacity: true)
            w.seedFar.removeAll(keepingCapacity: true)
            var creaseCount = 0
            let table = w.entries   // a copy of the reference: the closure below mutates other fields of `w`
            table.withUnsafeBufferPointer { ent in
                for i in 0..<mesh.faceVerts.count {
                    let f = Int(w.cornerFace[i])
                    let s = Int(mesh.faceStart[f]), n = Int(mesh.faceStart[f + 1]) - s
                    let k = i - s
                    let a = mesh.faceVerts[i], b = mesh.faceVerts[s + (k + 1) % n]
                    if a == b { continue }
                    let hasTwin = Work.find(ent, UInt64(UInt32(bitPattern: b)) << 32 | UInt64(UInt32(bitPattern: a))) >= 0
                    if !(a < b || !hasTwin) { continue }
                    let pa = mesh.position(Int(a)), pb = mesh.position(Int(b))
                    guard onCrease(pa), onCrease(pb), onCrease((pa + pb) * 0.5) else { continue }
                    creaseCount += 1
                    // quad on the a->b side, and the twin quad on the b->a side
                    if n == 4 {
                        w.seedNear.append(b); w.seedFar.append(mesh.faceVerts[s + (k + 2) % 4])
                    }
                    let ti = Work.find(ent, UInt64(UInt32(bitPattern: b)) << 32 | UInt64(UInt32(bitPattern: a)))
                    if ti >= 0 {
                        let tf = Int(ent[ti].face), tc = Int(ent[ti].corner)
                        let ts = Int(mesh.faceStart[tf])
                        if Int(mesh.faceStart[tf + 1]) - ts == 4 {
                            let tk = tc - ts   // corner of b; directed b->a, so the rail starts at a
                            w.seedNear.append(a); w.seedFar.append(mesh.faceVerts[ts + (tk + 2) % 4])
                        }
                    }
                }
            }
            if pass == 0 { report.creaseEdges = creaseCount }
            if w.seedNear.isEmpty { break }

            w.doneKeys.removeAll(keepingCapacity: true)
            for si in 0..<w.seedNear.count {
                let near = w.seedNear[si], far = w.seedFar[si]
                if w.isDone(Work.undirected(near, far)) { continue }
                // the faces and edges have shifted after earlier cuts; the rail is found again by its vertices
                guard w.walkRing(mesh, near: near, far: far) else {
                    report.skippedRings += 1
                    w.markRingDone()
                    continue
                }
                w.cut(&mesh, width: width)
                report.rings += 1
                report.ringFaces += w.ringFace.count
                w.markRingDone()
                w.buildTable(mesh)
            }
        }
        report.seconds = Date().timeIntervalSince(t0)
        return report
    }

    // MARK: - scratch

    struct Entry: Comparable {
        var key: UInt64
        var corner: Int32   // index into faceVerts of the edge's first vertex
        var face: Int32
        @inline(__always) static func < (a: Entry, b: Entry) -> Bool { a.key < b.key }
    }

    /// All scratch arrays, reused between rings.
    struct Work {
        var entries = [Entry]()
        var cornerFace = [Int32]()
        var seedNear = [Int32](), seedFar = [Int32]()
        var doneKeys = [UInt64]()
        var faceStamp = [Int32]()
        var stamp: Int32 = 0
        // ring being built: edges (near, far) and faces (face, corner of the entering edge's first vertex, edge in, edge out)
        var edgeNear = [Int32](), edgeFar = [Int32]()
        var ringFace = [Int32](), ringCorner = [Int32](), ringIn = [Int32](), ringOut = [Int32]()
        var faceRing = [Int32]()
        var outStart = [Int32](), outVerts = [Int32](), outPos = [Float]()

        @inline(__always) static func undirected(_ a: Int32, _ b: Int32) -> UInt64 {
            let lo = UInt64(UInt32(bitPattern: min(a, b))), hi = UInt64(UInt32(bitPattern: max(a, b)))
            return lo << 32 | hi
        }

        static func find(_ ent: UnsafeBufferPointer<Entry>, _ key: UInt64) -> Int {
            var lo = 0, hi = ent.count
            while lo < hi {
                let mid = (lo + hi) >> 1
                if ent[mid].key < key { lo = mid + 1 } else { hi = mid }
            }
            return lo < ent.count && ent[lo].key == key ? lo : -1
        }

        mutating func buildTable(_ mesh: PolyMesh) {
            entries.removeAll(keepingCapacity: true)
            cornerFace.removeAll(keepingCapacity: true)
            for f in 0..<mesh.faceCount {
                let s = Int(mesh.faceStart[f]), e = Int(mesh.faceStart[f + 1]), n = e - s
                for k in 0..<n {
                    let a = mesh.faceVerts[s + k], b = mesh.faceVerts[s + (k + 1 == n ? 0 : k + 1)]
                    entries.append(Entry(key: UInt64(UInt32(bitPattern: a)) << 32 | UInt64(UInt32(bitPattern: b)),
                                         corner: Int32(s + k), face: Int32(f)))
                    cornerFace.append(Int32(f))
                }
            }
            entries.sort()
            if faceStamp.count < mesh.faceCount {
                faceStamp.append(contentsOf: [Int32](repeating: 0, count: mesh.faceCount - faceStamp.count))
            }
        }

        func isDone(_ key: UInt64) -> Bool {
            var lo = 0, hi = doneKeys.count
            while lo < hi {
                let mid = (lo + hi) >> 1
                if doneKeys[mid] < key { lo = mid + 1 } else { hi = mid }
            }
            return lo < doneKeys.count && doneKeys[lo] == key
        }

        mutating func markRingDone() {
            for i in 0..<edgeNear.count { doneKeys.append(Work.undirected(edgeNear[i], edgeFar[i])) }
            doneKeys.sort()
        }

        mutating func addEdge(_ near: Int32, _ far: Int32) -> Int32 {
            edgeNear.append(near); edgeFar.append(far)
            return Int32(edgeNear.count - 1)
        }

        /// Walks the ring through the seed rail (near -> far, directed as in its quad) in both directions. Fills the ring
        /// arrays. False when the ring visits a face twice or meets a non-quad face (or the rail is gone).
        mutating func walkRing(_ mesh: PolyMesh, near: Int32, far: Int32) -> Bool {
            edgeNear.removeAll(keepingCapacity: true); edgeFar.removeAll(keepingCapacity: true)
            ringFace.removeAll(keepingCapacity: true); ringCorner.removeAll(keepingCapacity: true)
            ringIn.removeAll(keepingCapacity: true); ringOut.removeAll(keepingCapacity: true)
            stamp += 1
            let seedKey = Work.undirected(near, far)
            var ok = true
            var closed = false
            let table = entries
            table.withUnsafeBufferPointer { ent in
                let e0 = addEdge(near, far)
                let fwd = Work.find(ent, UInt64(UInt32(bitPattern: near)) << 32 | UInt64(UInt32(bitPattern: far)))
                if fwd < 0 { ok = false; return }
                step(mesh, ent, face: Int(ent[fwd].face), corner: Int(ent[fwd].corner), edgeIn: e0,
                     seedKey: seedKey, closed: &closed, ok: &ok)
                if !ok || closed { return }
                let back = Work.find(ent, UInt64(UInt32(bitPattern: far)) << 32 | UInt64(UInt32(bitPattern: near)))
                if back < 0 { return }
                step(mesh, ent, face: Int(ent[back].face), corner: Int(ent[back].corner), edgeIn: e0,
                     seedKey: seedKey, closed: &closed, ok: &ok)
                // a ring that closes on the backward walk would already have closed forward
                if closed { ok = false }
            }
            return ok
        }

        /// One direction of the walk: enters `face` through the directed edge starting at `corner`.
        private mutating func step(_ mesh: PolyMesh, _ ent: UnsafeBufferPointer<Entry>, face startFace: Int, corner startCorner: Int,
                                   edgeIn startEdge: Int32, seedKey: UInt64, closed: inout Bool, ok: inout Bool) {
            var face = startFace, corner = startCorner, edgeIn = startEdge
            while true {
                let s = Int(mesh.faceStart[face])
                if Int(mesh.faceStart[face + 1]) - s != 4 { ok = false; return }
                if faceStamp[face] == stamp { ok = false; return }
                faceStamp[face] = stamp
                let k = corner - s
                let x = mesh.faceVerts[s + (k + 3) & 3], wv = mesh.faceVerts[s + (k + 2) & 3]
                let near = edgeNear[Int(edgeIn)]
                let u = mesh.faceVerts[corner]
                // the opposite edge's near end is the corner adjacent to the entering edge's near end
                let nNear = near == u ? x : wv
                let nFar = nNear == x ? wv : x
                if Work.undirected(wv, x) == seedKey {
                    ringFace.append(Int32(face)); ringCorner.append(Int32(corner)); ringIn.append(edgeIn); ringOut.append(0)
                    closed = true
                    return
                }
                let exit = addEdge(nNear, nFar)
                ringFace.append(Int32(face)); ringCorner.append(Int32(corner)); ringIn.append(edgeIn); ringOut.append(exit)
                let t = Work.find(ent, UInt64(UInt32(bitPattern: x)) << 32 | UInt64(UInt32(bitPattern: wv)))
                if t < 0 { return }   // border: open ring
                face = Int(ent[t].face); corner = Int(ent[t].corner); edgeIn = exit
            }
        }

        /// Splits every quad of the ring in two, with one new vertex per ring edge.
        mutating func cut(_ mesh: inout PolyMesh, width: Float) {
            let vc = mesh.vertexCount
            for e in 0..<edgeNear.count {
                let a = mesh.position(Int(edgeNear[e])), b = mesh.position(Int(edgeFar[e]))
                let len = distance(a, b)
                let t: Float = len > 0 ? min(width / len, 0.4) : 0
                let p = a + t * (b - a)
                mesh.positions.append(p.x); mesh.positions.append(p.y); mesh.positions.append(p.z)
            }
            let fc = mesh.faceCount
            if faceRing.count < fc { faceRing.append(contentsOf: [Int32](repeating: -1, count: fc - faceRing.count)) }
            for i in 0..<ringFace.count { faceRing[Int(ringFace[i])] = Int32(i) }
            outStart.removeAll(keepingCapacity: true); outVerts.removeAll(keepingCapacity: true)
            outStart.append(0)
            for f in 0..<fc {
                let s = Int(mesh.faceStart[f]), e = Int(mesh.faceStart[f + 1])
                let r = Int(faceRing[f])
                if r < 0 {
                    for i in s..<e { outVerts.append(mesh.faceVerts[i]) }
                    outStart.append(Int32(outVerts.count))
                    continue
                }
                let k = Int(ringCorner[r]) - s
                let u = mesh.faceVerts[s + k], v = mesh.faceVerts[s + (k + 1) & 3]
                let wv = mesh.faceVerts[s + (k + 2) & 3], x = mesh.faceVerts[s + (k + 3) & 3]
                let p = Int32(vc) + ringIn[r], q = Int32(vc) + ringOut[r]
                outVerts.append(u); outVerts.append(p); outVerts.append(q); outVerts.append(x)
                outStart.append(Int32(outVerts.count))
                outVerts.append(p); outVerts.append(v); outVerts.append(wv); outVerts.append(q)
                outStart.append(Int32(outVerts.count))
            }
            for i in 0..<ringFace.count { faceRing[Int(ringFace[i])] = -1 }
            swap(&mesh.faceStart, &outStart)
            swap(&mesh.faceVerts, &outVerts)
        }
    }
}
