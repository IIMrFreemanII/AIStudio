import Foundation

/// An edge loop of a cage: vertices in order along the loop.
public struct CageLoop: Sendable, Equatable {
    public var vertices: [Int32]
    public var closed: Bool
    public init(vertices: [Int32] = [], closed: Bool = false) { self.vertices = vertices; self.closed = closed }
}

/// An edge ring of a cage: the parallel edges crossed by cutting through a strip of quads.
public struct CageRing: Sendable, Equatable {
    /// Vertex pairs [a0, b0, a1, b1, ...]: the crossed edges in order; in each pair a is on one consistent side of the
    /// ring (the side of the first edge's a).
    public var edges: [Int32]
    /// The quads crossed, between consecutive edges (faces.count == edges.count/2 - 1, or == edges.count/2 when closed).
    public var faces: [Int32]
    public var closed: Bool
    public init(edges: [Int32] = [], faces: [Int32] = [], closed: Bool = false) {
        self.edges = edges; self.faces = faces; self.closed = closed
    }
}

/// Edge loops, edge rings, loop cut, slide and dissolve on a cage (`PolyMesh` of quads, triangles and n-gons).
/// Adjacency is flat: sorted directed-edge keys with a parallel face stream, and a CSR vertex-to-faces table.
public enum CageLoops {
    // MARK: adjacency

    struct Adjacency {
        /// Sorted directed edge keys (from << 32 | to) and the face of each.
        var dirKeys: [UInt64] = []
        var dirFaces: [Int32] = []
        /// CSR vertex → faces (empty when not requested).
        var vStart: [Int32] = []
        var vFaces: [Int32] = []

        /// First face with the directed edge a → b that isn't `except`; -1 if none.
        func face(_ a: Int32, _ b: Int32, except: Int32 = -1) -> Int32 {
            let k = CageLoops.dkey(a, b)
            var lo = 0, hi = dirKeys.count
            while lo < hi {
                let mid = (lo + hi) >> 1
                if dirKeys[mid] < k { lo = mid + 1 } else { hi = mid }
            }
            while lo < dirKeys.count && dirKeys[lo] == k {
                if dirFaces[lo] != except { return dirFaces[lo] }
                lo += 1
            }
            return -1
        }

        /// The face on the other side of edge (a, b) from `f`; -1 if none.
        func otherFace(_ a: Int32, _ b: Int32, except f: Int32) -> Int32 {
            let x = face(a, b, except: f)
            return x >= 0 ? x : face(b, a, except: f)
        }

        func isEdge(_ a: Int32, _ b: Int32) -> Bool { face(a, b) >= 0 || face(b, a) >= 0 }

        /// An interior vertex with exactly 4 faces, all quads.
        func passable(_ m: PolyMesh, _ v: Int32) -> Bool {
            let s = Int(vStart[Int(v)]), e = Int(vStart[Int(v) + 1])
            if e - s != 4 { return false }
            for i in s..<e where m.faceSize(Int(vFaces[i])) != 4 { return false }
            return true
        }

        /// At a passable vertex v reached from neighbour u: the neighbour sharing no face with u.
        func opposite(_ m: PolyMesh, _ v: Int32, _ u: Int32) -> Int32? {
            if v < 0 || Int(v) >= vStart.count - 1 || !passable(m, v) { return nil }
            let s = Int(vStart[Int(v)]), e = Int(vStart[Int(v) + 1])
            var withU = 0, got = 0
            var p1: Int32 = -1, n1: Int32 = -1, p2: Int32 = -1, n2: Int32 = -1
            for i in s..<e {
                let f = Int(vFaces[i])
                let fs = Int(m.faceStart[f])
                var idx = -1
                for k in 0..<4 where m.faceVerts[fs + k] == v { idx = k; break }
                if idx < 0 { return nil }
                let p = m.faceVerts[fs + (idx + 3) & 3], n = m.faceVerts[fs + (idx + 1) & 3]
                if p == u || n == u { withU += 1 } else if got == 0 { p1 = p; n1 = n; got = 1 } else { p2 = p; n2 = n; got = 2 }
            }
            if withU != 2 || got != 2 { return nil }
            let w: Int32
            if p1 == p2 || p1 == n2 { w = p1 } else if n1 == p2 || n1 == n2 { w = n1 } else { return nil }
            return w == u ? nil : w
        }
    }

    @inline(__always) static func dkey(_ a: Int32, _ b: Int32) -> UInt64 {
        UInt64(UInt32(bitPattern: a)) << 32 | UInt64(UInt32(bitPattern: b))
    }
    @inline(__always) static func ukey(_ a: Int32, _ b: Int32) -> UInt64 { a < b ? dkey(a, b) : dkey(b, a) }

    static func lowerBound(_ keys: [UInt64], _ k: UInt64) -> Int {
        var lo = 0, hi = keys.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if keys[mid] < k { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    static func contains(_ keys: [UInt64], _ k: UInt64) -> Bool {
        let i = lowerBound(keys, k)
        return i < keys.count && keys[i] == k
    }

    /// Directed edge table of all faces (and the vertex → faces CSR when `vertexFaces`).
    static func adjacency(_ m: PolyMesh, vertexFaces: Bool = true) -> Adjacency {
        struct Entry { var key: UInt64; var face: Int32 }
        let nv = Int32(m.vertexCount)
        var entries = [Entry]()
        entries.reserveCapacity(m.faceVerts.count)
        for f in 0..<m.faceCount {
            let s = Int(m.faceStart[f]), e = Int(m.faceStart[f + 1])
            if e - s < 3 { continue }
            for i in s..<e {
                let a = m.faceVerts[i], b = m.faceVerts[i + 1 < e ? i + 1 : s]
                if a == b || a < 0 || b < 0 || a >= nv || b >= nv { continue }
                entries.append(Entry(key: dkey(a, b), face: Int32(f)))
            }
        }
        entries.sort { $0.key != $1.key ? $0.key < $1.key : $0.face < $1.face }
        var adj = Adjacency()
        adj.dirKeys.reserveCapacity(entries.count); adj.dirFaces.reserveCapacity(entries.count)
        for en in entries { adj.dirKeys.append(en.key); adj.dirFaces.append(en.face) }
        if vertexFaces {
            let n = m.vertexCount
            var start = [Int32](repeating: 0, count: n + 1)
            for f in 0..<m.faceCount {
                let s = Int(m.faceStart[f]), e = Int(m.faceStart[f + 1])
                if e - s < 3 { continue }
                for i in s..<e { let v = Int(m.faceVerts[i]); if v >= 0 && v < n { start[v + 1] += 1 } }
            }
            for v in 0..<n { start[v + 1] += start[v] }
            var fill = Array(start[0..<n])
            var faces = [Int32](repeating: 0, count: Int(start[n]))
            for f in 0..<m.faceCount {
                let s = Int(m.faceStart[f]), e = Int(m.faceStart[f + 1])
                if e - s < 3 { continue }
                for i in s..<e {
                    let v = Int(m.faceVerts[i])
                    if v >= 0 && v < n { faces[Int(fill[v])] = Int32(f); fill[v] += 1 }
                }
            }
            adj.vStart = start; adj.vFaces = faces
        }
        return adj
    }

    // MARK: loop and ring

    /// The edge loop through edge (a, b): from each end, continue through a valence-4 interior vertex whose 4 faces are
    /// all quads to the edge opposite the arriving one. Stops at poles, boundary vertices, vertices next to a non-quad
    /// face, or on returning to the start (closed). nil if (a, b) isn't an edge.
    public static func edgeLoop(_ m: PolyMesh, _ a: Int32, _ b: Int32) -> CageLoop? {
        let adj = adjacency(m)
        guard adj.isEdge(a, b) else { return nil }
        return edgeLoop(m, adj, a, b)
    }

    static func edgeLoop(_ m: PolyMesh, _ adj: Adjacency, _ a: Int32, _ b: Int32) -> CageLoop {
        let cap = m.vertexCount + 2
        var verts: [Int32] = [a, b]
        var closed = false
        var prev = a, cur = b
        while verts.count < cap {
            guard let w = adj.opposite(m, cur, prev) else { break }
            if w == a { closed = true; break }
            verts.append(w); prev = cur; cur = w
        }
        if !closed {
            var back = [Int32]()
            prev = b; cur = a
            while verts.count + back.count < cap {
                guard let w = adj.opposite(m, cur, prev) else { break }
                back.append(w); prev = cur; cur = w
            }
            if !back.isEmpty { verts = back.reversed() + verts }
        }
        return CageLoop(vertices: verts, closed: closed)
    }

    /// The edge ring through edge (a, b): from each of its (up to two) faces, cross the quad to the opposite edge and go
    /// on. Stops at a boundary edge or a non-quad face (closed when it comes back to the start edge).
    ///
    /// With `stopAtPoles` (default), a crossed edge that has a pole (valence != 4, or a boundary vertex) at either end is
    /// the last edge in that direction (the start edge is never checked), and the ring is then open. The face beyond
    /// that last edge is the ring's end face; `insertLoop` puts the new vertex in its outline. This keeps rings of
    /// irregular remeshes from spiralling around the whole model.
    public static func edgeRing(_ m: PolyMesh, _ a: Int32, _ b: Int32, stopAtPoles: Bool = true) -> CageRing? {
        let adj = adjacency(m, vertexFaces: false)
        guard adj.isEdge(a, b) else { return nil }
        return edgeRing(m, adj, a, b, poles: stopAtPoles ? poleMask(m) : nil)
    }

    /// True per vertex for poles: valence other than 4, or on the boundary.
    static func poleMask(_ m: PolyMesh) -> [Bool] {
        let (val, bv) = CageEdit.valence(m)
        var out = [Bool](repeating: false, count: val.count)
        for v in 0..<val.count { out[v] = val[v] != 4 || bv[v] }
        return out
    }

    static func edgeRing(_ m: PolyMesh, _ adj: Adjacency, _ a: Int32, _ b: Int32, poles: [Bool]? = nil) -> CageRing {
        let f1 = adj.face(a, b), f2 = adj.face(b, a)
        var fe = [Int32](), ff = [Int32]()
        var closed = false
        if f1 >= 0 { closed = walkRing(m, adj, start: f1, a, b, poles: poles, edges: &fe, faces: &ff) }
        if closed { return CageRing(edges: [a, b] + fe, faces: ff, closed: true) }
        var be = [Int32](), bf = [Int32]()
        if f2 >= 0 { _ = walkRing(m, adj, start: f2, a, b, poles: poles, edges: &be, faces: &bf) }
        var edges = [Int32]()
        edges.reserveCapacity(be.count + fe.count + 2)
        var i = be.count - 2
        while i >= 0 { edges.append(be[i]); edges.append(be[i + 1]); i -= 2 }
        edges.append(a); edges.append(b)
        edges.append(contentsOf: fe)
        return CageRing(edges: edges, faces: bf.reversed() + ff, closed: false)
    }

    /// Crosses quads from edge (a, b) through face `start`; appends each new edge (a' next to a, b' next to b) and each
    /// crossed face. True when it came back to the start edge (the closing edge is not appended again).
    private static func walkRing(_ m: PolyMesh, _ adj: Adjacency, start: Int32, _ a: Int32, _ b: Int32,
                                 poles: [Bool]?, edges: inout [Int32], faces: inout [Int32]) -> Bool {
        var f = start, ca = a, cb = b
        var steps = 0
        let cap = m.faceCount + 1
        while f >= 0 && steps < cap {
            steps += 1
            if m.faceSize(Int(f)) != 4 { return false }
            let s = Int(m.faceStart[Int(f)])
            var i = -1
            for k in 0..<4 where m.faceVerts[s + k] == ca { i = k; break }
            if i < 0 { return false }
            let nx = m.faceVerts[s + (i + 1) & 3], pv = m.faceVerts[s + (i + 3) & 3], far = m.faceVerts[s + (i + 2) & 3]
            let na: Int32, nb: Int32
            if nx == cb { na = pv; nb = far } else if pv == cb { na = nx; nb = far } else { return false }
            faces.append(f)
            if (na == a && nb == b) || (na == b && nb == a) { return true }
            edges.append(na); edges.append(nb)
            if let poles, poles[Int(na)] || poles[Int(nb)] { return false }
            ca = na; cb = nb
            f = adj.otherFace(ca, cb, except: f)
        }
        return false
    }

    // MARK: loop cut

    /// Loop cut: one new vertex on every ring edge at `t` of the way from its a to its b, each crossed quad split in two
    /// (winding kept). Where an open ring ends at a non-quad face, that face gets the new vertex inserted in its outline
    /// (no T-junction). Returns the new loop (the new vertices in ring order, closed as the ring). nil for an empty ring.
    @discardableResult public static func insertLoop(_ m: inout PolyMesh, ring: CageRing, t: Float = 0.5) -> CageLoop? {
        let ne = ring.edges.count / 2
        if ne == 0 { return nil }
        let nv0 = m.vertexCount
        var keys = [UInt64](); keys.reserveCapacity(ne)
        m.positions.reserveCapacity(m.positions.count + ne * 3)
        for k in 0..<ne {
            let a = ring.edges[2 * k], b = ring.edges[2 * k + 1]
            guard a >= 0, b >= 0, Int(a) < nv0, Int(b) < nv0 else { return nil }
            let p = m.position(Int(a)) + (m.position(Int(b)) - m.position(Int(a))) * t
            m.positions.append(p.x); m.positions.append(p.y); m.positions.append(p.z)
            keys.append(ukey(a, b))
        }
        var order = [Int32](repeating: 0, count: ne)
        for i in 0..<ne { order[i] = Int32(i) }
        order.sort { keys[Int($0)] < keys[Int($1)] }
        var sortedKeys = [UInt64](), sortedNew = [Int32]()
        sortedKeys.reserveCapacity(ne); sortedNew.reserveCapacity(ne)
        for o in order { sortedKeys.append(keys[Int(o)]); sortedNew.append(Int32(nv0) + o) }
        var fk = [UInt64](); fk.reserveCapacity(ring.faces.count)
        for (k, f) in ring.faces.enumerated() { fk.append(UInt64(UInt32(bitPattern: f)) << 32 | UInt64(UInt32(k))) }
        fk.sort()

        var outStart = [Int32](); outStart.reserveCapacity(m.faceCount + ne + 1); outStart.append(0)
        var outVerts = [Int32](); outVerts.reserveCapacity(m.faceVerts.count + ne * 4 + 8)
        for f in 0..<m.faceCount {
            let s = Int(m.faceStart[f]), e = Int(m.faceStart[f + 1])
            let fi = lowerBound(fk, UInt64(UInt32(f)) << 32)
            if fi < fk.count, fk[fi] >> 32 == UInt64(f), e - s == 4 {
                let k = Int(fk[fi] & 0xFFFF_FFFF)
                let k2 = ring.closed ? (k + 1) % ne : k + 1
                if k2 < ne {
                    let ea = ring.edges[2 * k], eb = ring.edges[2 * k + 1]
                    let a2 = ring.edges[2 * k2], b2 = ring.edges[2 * k2 + 1]
                    let n1 = Int32(nv0 + k), n2 = Int32(nv0 + k2)
                    var i = -1
                    for q in 0..<4 where m.faceVerts[s + q] == ea { i = q; break }
                    if i >= 0 {
                        // a side edge that is also a ring edge (the face is an end face too) gets its vertex as well
                        @inline(__always) func side(_ u: Int32, _ w: Int32) -> Int32 {
                            let q = lowerBound(sortedKeys, ukey(u, w))
                            return q < sortedKeys.count && sortedKeys[q] == ukey(u, w) ? sortedNew[q] : -1
                        }
                        if m.faceVerts[s + (i + 1) & 3] == eb {
                            // ea -> eb -> b2 -> a2
                            let x = side(eb, b2), y = side(a2, ea)
                            outVerts.append(contentsOf: [ea, n1, n2, a2]); if y >= 0 { outVerts.append(y) }
                            outStart.append(Int32(outVerts.count))
                            outVerts.append(contentsOf: [n1, eb]); if x >= 0 { outVerts.append(x) }
                            outVerts.append(contentsOf: [b2, n2]); outStart.append(Int32(outVerts.count))
                            continue
                        } else if m.faceVerts[s + (i + 3) & 3] == eb {
                            // ea -> a2 -> b2 -> eb
                            let y = side(ea, a2), x = side(b2, eb)
                            outVerts.append(ea); if y >= 0 { outVerts.append(y) }
                            outVerts.append(contentsOf: [a2, n2, n1]); outStart.append(Int32(outVerts.count))
                            outVerts.append(contentsOf: [n1, n2, b2]); if x >= 0 { outVerts.append(x) }
                            outVerts.append(eb); outStart.append(Int32(outVerts.count))
                            continue
                        }
                    }
                }
            }
            for i in s..<e {
                let u = m.faceVerts[i], w = m.faceVerts[i + 1 < e ? i + 1 : s]
                outVerts.append(u)
                let q = lowerBound(sortedKeys, ukey(u, w))
                if q < sortedKeys.count && sortedKeys[q] == ukey(u, w) { outVerts.append(sortedNew[q]) }
            }
            outStart.append(Int32(outVerts.count))
        }
        m.faceStart = outStart
        m.faceVerts = outVerts
        var loop = [Int32](); loop.reserveCapacity(ne)
        for k in 0..<ne { loop.append(Int32(nv0 + k)) }
        return CageLoop(vertices: loop, closed: ring.closed)
    }

    // MARK: slide

    /// Positions for sliding `loop` along its side edges by `amount` in -1...1 (+ toward the side on the left of the loop
    /// direction, - toward the right), from `base` positions (flat xyz of the whole cage). Each loop vertex that is an
    /// interior valence-4 vertex moves to base[v] + |amount| × (base[side neighbour] − base[v]); others don't move.
    /// Returns (ids, positions) of the moved vertices only.
    public static func slide(_ m: PolyMesh, loop: CageLoop, amount: Float, base: [Float]) -> (ids: [Int32], positions: [Float]) {
        let n = loop.vertices.count
        var ids = [Int32](), pos = [Float]()
        if n < 2 || base.count < m.positions.count { return (ids, pos) }
        let adj = adjacency(m)
        ids.reserveCapacity(n); pos.reserveCapacity(n * 3)
        let k = abs(amount)
        for i in 0..<n {
            let v = loop.vertices[i]
            guard v >= 0, Int(v) < m.vertexCount, adj.passable(m, v) else { continue }
            let hasNext = loop.closed || i + 1 < n, hasPrev = loop.closed || i > 0
            let next = loop.vertices[(i + 1) % n], prev = loop.vertices[(i + n - 1) % n]
            var side: Int32 = -1
            if amount >= 0 {
                if hasNext { side = neighbour(m, adj.face(v, next), v, after: false) }
                else if hasPrev { side = neighbour(m, adj.face(prev, v), v, after: true) }
            } else {
                if hasNext { side = neighbour(m, adj.face(next, v), v, after: true) }
                else if hasPrev { side = neighbour(m, adj.face(v, prev), v, after: false) }
            }
            if side < 0 { continue }
            ids.append(v)
            for c in 0..<3 {
                let p = base[Int(v) * 3 + c], q = base[Int(side) * 3 + c]
                pos.append(p + k * (q - p))
            }
        }
        return (ids, pos)
    }

    /// The vertex after (or before) `v` in face `f`; -1 if f < 0 or v isn't in it.
    private static func neighbour(_ m: PolyMesh, _ f: Int32, _ v: Int32, after: Bool) -> Int32 {
        if f < 0 { return -1 }
        let s = Int(m.faceStart[Int(f)]), e = Int(m.faceStart[Int(f) + 1])
        for i in s..<e where m.faceVerts[i] == v {
            let j = after ? (i + 1 < e ? i + 1 : s) : (i > s ? i - 1 : e - 1)
            return m.faceVerts[j]
        }
        return -1
    }

    // MARK: dissolve

    /// Removes an edge loop: every face pair across a loop edge becomes one face, then loop vertices left with valence 2
    /// are taken out of their faces, and unused vertices are compacted. Returns the vertex map (old → new, -1 removed).
    @discardableResult public static func dissolve(_ m: inout PolyMesh, loop: CageLoop) -> [Int32] {
        let nl = loop.vertices.count
        let nf = m.faceCount
        if nl < 2 { return (0..<m.vertexCount).map { Int32($0) } }
        let adj = adjacency(m, vertexFaces: false)
        let ec = loop.closed ? nl : nl - 1
        var lk = [UInt64](); lk.reserveCapacity(ec)
        for i in 0..<ec { lk.append(ukey(loop.vertices[i], loop.vertices[(i + 1) % nl])) }
        lk.sort()

        // union the two faces across every loop edge
        var parent = [Int32](repeating: 0, count: nf)
        for i in 0..<nf { parent[i] = Int32(i) }
        var touched = [Bool](repeating: false, count: nf)
        func find(_ x: Int32) -> Int32 {
            var r = x
            while parent[Int(r)] != r { r = parent[Int(r)] }
            var c = x
            while parent[Int(c)] != r { let nx = parent[Int(c)]; parent[Int(c)] = r; c = nx }
            return r
        }
        var any = false
        for i in 0..<ec {
            let a = loop.vertices[i], b = loop.vertices[(i + 1) % nl]
            let fl = adj.face(a, b), fr = adj.face(b, a)
            if fl < 0 || fr < 0 || fl == fr { continue }
            touched[Int(fl)] = true; touched[Int(fr)] = true
            let ra = find(fl), rb = find(fr)
            if ra != rb { parent[Int(max(ra, rb))] = min(ra, rb) }
            any = true
        }

        var outStart = [Int32](), outVerts = [Int32]()
        outStart.reserveCapacity(nf + 1); outVerts.reserveCapacity(m.faceVerts.count)
        outStart.append(0)
        if any {
            var groups = [UInt64]()
            for f in 0..<nf where touched[f] { groups.append(UInt64(UInt32(find(Int32(f)))) << 32 | UInt64(UInt32(f))) }
            groups.sort()
            for f in 0..<nf where !touched[f] {
                outVerts.append(contentsOf: m.faceVerts[Int(m.faceStart[f])..<Int(m.faceStart[f + 1])])
                outStart.append(Int32(outVerts.count))
            }
            var eu = [Int32](), ew = [Int32](), sk = [UInt64](), used = [Bool](), cyc = [Int32]()
            var g = 0
            while g < groups.count {
                var h = g
                eu.removeAll(keepingCapacity: true); ew.removeAll(keepingCapacity: true)
                while h < groups.count && groups[h] >> 32 == groups[g] >> 32 {
                    let f = Int(groups[h] & 0xFFFF_FFFF)
                    let s = Int(m.faceStart[f]), e = Int(m.faceStart[f + 1])
                    for i in s..<e {
                        let u = m.faceVerts[i], w = m.faceVerts[i + 1 < e ? i + 1 : s]
                        if contains(lk, ukey(u, w)) { continue }
                        eu.append(u); ew.append(w)
                    }
                    h += 1
                }
                g = h
                let ce = eu.count
                sk.removeAll(keepingCapacity: true)
                for i in 0..<ce { sk.append(UInt64(UInt32(bitPattern: eu[i])) << 32 | UInt64(i)) }
                sk.sort()
                used.removeAll(keepingCapacity: true)
                used.append(contentsOf: repeatElement(false, count: ce))
                for i0 in 0..<ce where !used[i0] {
                    cyc.removeAll(keepingCapacity: true)
                    let first = eu[i0]
                    var i = i0
                    while true {
                        used[i] = true
                        cyc.append(eu[i])
                        let w = ew[i]
                        if w == first { break }
                        var q = lowerBound(sk, UInt64(UInt32(bitPattern: w)) << 32)
                        var nxt = -1
                        while q < sk.count && sk[q] >> 32 == UInt64(UInt32(bitPattern: w)) {
                            let c = Int(sk[q] & 0xFFFF_FFFF)
                            if !used[c] { nxt = c; break }
                            q += 1
                        }
                        if nxt < 0 { break }
                        i = nxt
                    }
                    if cyc.count >= 3 { outVerts.append(contentsOf: cyc); outStart.append(Int32(outVerts.count)) }
                }
            }
            m.faceStart = outStart
            m.faceVerts = outVerts
        }

        // loop vertices left with valence 2 leave their faces
        let (val, _) = CageEdit.valence(m)
        var remove = [Bool](repeating: false, count: m.vertexCount)
        var anyRemove = false
        for v in loop.vertices where v >= 0 && Int(v) < val.count && val[Int(v)] == 2 { remove[Int(v)] = true; anyRemove = true }
        if anyRemove {
            outStart.removeAll(keepingCapacity: true); outVerts.removeAll(keepingCapacity: true)
            outStart.append(0)
            for f in 0..<m.faceCount {
                let base = outVerts.count
                for i in Int(m.faceStart[f])..<Int(m.faceStart[f + 1]) where !remove[Int(m.faceVerts[i])] {
                    outVerts.append(m.faceVerts[i])
                }
                if outVerts.count - base < 3 { outVerts.removeLast(outVerts.count - base); continue }
                outStart.append(Int32(outVerts.count))
            }
            m.faceStart = outStart
            m.faceVerts = outVerts
        }
        return CageEdit.compact(&m)
    }
}
