import Foundation

/// A triangle mesh with a corner table (Rossignac): corner c = 3·t + i sits at vertex tris[c] of triangle t.
/// The edge opposite corner c joins tris[next(c)] and tris[prev(c)]; opposite[c] is the corner across that edge in
/// the neighbouring triangle, or -1 on a boundary. Manifold with boundary (MeshCleanup makes it so).
public struct TriMesh: Sendable, Equatable {
    public var positions: [Float]      // xyz packed, 3 per vertex
    public var tris: [Int32]           // 3 per triangle; a removed triangle has all three set to -1
    public var opposite: [Int32]       // per corner, -1 = boundary (or the triangle is removed)
    /// One corner at each vertex, -1 for an unused vertex. At a boundary vertex it's the corner c whose edge
    /// (tris[c] → tris[next(c)]) is a boundary edge, i.e. opposite[prev(c)] == -1, so swinging from it covers the whole fan.
    public var vertexCorner: [Int32]

    public init(positions: [Float], tris: [Int32]) {
        self.positions = positions
        self.tris = tris
        self.opposite = []
        self.vertexCorner = []
        buildAdjacency()
    }

    public init(_ mesh: PolyMesh) {
        self.init(positions: mesh.positions, tris: mesh.triangulated())
    }

    public var vertexCount: Int { positions.count / 3 }
    public var triangleSlots: Int { tris.count / 3 }
    public var liveTriangleCount: Int {
        var n = 0
        var t = 0
        while t < tris.count { if tris[t] >= 0 { n += 1 }; t += 3 }
        return n
    }

    @inline(__always) public static func next(_ c: Int32) -> Int32 { c - c % 3 + (c + 1) % 3 }
    @inline(__always) public static func prev(_ c: Int32) -> Int32 { c - c % 3 + (c + 2) % 3 }

    /// The next corner around the same vertex (counter-clockwise for outward normals): next(opposite[next(c)]); -1 at a boundary.
    @inline(__always) public func swing(_ c: Int32) -> Int32 {
        let o = opposite[Int(TriMesh.next(c))]
        return o < 0 ? -1 : TriMesh.next(o)
    }

    /// The other way round: prev(opposite[prev(c)]); -1 at a boundary.
    @inline(__always) public func unswing(_ c: Int32) -> Int32 {
        let o = opposite[Int(TriMesh.prev(c))]
        return o < 0 ? -1 : TriMesh.prev(o)
    }

    @inline(__always) public func position(_ v: Int32) -> SIMD3<Float> {
        let i = Int(v) * 3
        return SIMD3(positions[i], positions[i + 1], positions[i + 2])
    }

    @inline(__always) public mutating func setPosition(_ v: Int32, _ p: SIMD3<Float>) {
        let i = Int(v) * 3
        positions[i] = p.x; positions[i + 1] = p.y; positions[i + 2] = p.z
    }

    public func isBoundaryVertex(_ v: Int32) -> Bool {
        let c = vertexCorner[Int(v)]
        return c >= 0 && opposite[Int(TriMesh.prev(c))] < 0
    }

    /// Number of edges at v (unique neighbours), 0 for unused.
    public func valence(_ v: Int32) -> Int {
        let start = vertexCorner[Int(v)]
        if start < 0 { return 0 }
        var c = start
        var corners = 1
        let cap = tris.count
        while corners <= cap {
            let n = swing(c)
            if n < 0 { return corners + 1 }     // open fan: one more edge than triangles
            if n == start { return corners }    // closed fan
            c = n
            corners += 1
        }
        return corners
    }

    // MARK: adjacency

    /// A directed half-edge sorted by its undirected key: `UInt64(min) << 32 | UInt64(max)`, then corner.
    struct HalfEdge { var key: UInt64; var corner: Int32 }

    /// Half-edges of all live triangles, sorted by (key, corner). The half-edge of corner c runs tris[next(c)] → tris[prev(c)].
    static func sortedHalfEdges(_ tris: [Int32]) -> [HalfEdge] {
        var he = [HalfEdge]()
        he.reserveCapacity(tris.count)
        tris.withUnsafeBufferPointer { t in
            var c = 0
            while c < t.count {
                let tri = c - c % 3
                if t[tri] >= 0 {
                    let a = UInt32(bitPattern: t[tri + (c - tri + 1) % 3])
                    let b = UInt32(bitPattern: t[tri + (c - tri + 2) % 3])
                    let lo = UInt64(min(a, b)), hi = UInt64(max(a, b))
                    he.append(HalfEdge(key: lo << 32 | hi, corner: Int32(c)))
                }
                c += 1
            }
        }
        he.sort { $0.key != $1.key ? $0.key < $1.key : $0.corner < $1.corner }
        return he
    }

    /// True when the half-edge of corner c runs from the lower vertex id to the higher one.
    @inline(__always) func goesUp(_ c: Int32) -> Bool {
        tris[Int(TriMesh.next(c))] < tris[Int(TriMesh.prev(c))]
    }

    /// Rebuilds opposite and vertexCorner from tris (removed triangles skipped). Edges are paired by sorting directed
    /// half-edge keys; a half-edge a→b pairs with b→a. An edge with more than two triangles, or two triangles that
    /// both go a→b, stays unpaired (boundary) on the extra or inconsistent sides.
    public mutating func buildAdjacency() {
        let he = TriMesh.sortedHalfEdges(tris)
        var opp = [Int32](repeating: -1, count: tris.count)
        var i = 0
        while i < he.count {
            var j = i + 1
            while j < he.count && he[j].key == he[i].key { j += 1 }
            if j - i >= 2 {
                var up: Int32 = -1, down: Int32 = -1
                for k in i..<j {
                    let c = he[k].corner
                    if goesUp(c) { if up < 0 { up = c } } else if down < 0 { down = c }
                }
                if up >= 0 && down >= 0 { opp[Int(up)] = down; opp[Int(down)] = up }
            }
            i = j
        }
        opposite = opp
        rebuildVertexCorner()
    }

    /// Recomputes vertexCorner from tris and opposite (see the vertexCorner contract).
    mutating func rebuildVertexCorner() {
        var vc = [Int32](repeating: -1, count: vertexCount)
        tris.withUnsafeBufferPointer { t in
            opposite.withUnsafeBufferPointer { opp in
                for c in 0..<t.count where t[c] >= 0 {
                    let v = Int(t[c])
                    if vc[v] < 0 { vc[v] = Int32(c) }
                    if opp[Int(TriMesh.prev(Int32(c)))] < 0 { vc[v] = Int32(c) }
                }
            }
        }
        vertexCorner = vc
    }

    /// Drops removed triangles and unused vertices (renumbering, order kept), then rebuilds adjacency.
    public func compacted() -> TriMesh { compactedWithRemap().mesh }

    /// `compacted()` plus the old → new vertex map (-1 = dropped).
    public func compactedWithRemap() -> (mesh: TriMesh, remap: [Int32]) {
        let nv = vertexCount
        var remap = [Int32](repeating: -1, count: nv)
        var outTris = [Int32]()
        outTris.reserveCapacity(tris.count)
        var next: Int32 = 0
        var t = 0
        while t < tris.count {
            if tris[t] >= 0 {
                for i in 0..<3 {
                    let v = Int(tris[t + i])
                    if remap[v] < 0 { remap[v] = next; next += 1 }
                    outTris.append(remap[v])
                }
            }
            t += 3
        }
        var outPos = [Float](repeating: 0, count: Int(next) * 3)
        for v in 0..<nv where remap[v] >= 0 {
            let o = Int(remap[v]) * 3
            outPos[o] = positions[v * 3]; outPos[o + 1] = positions[v * 3 + 1]; outPos[o + 2] = positions[v * 3 + 2]
        }
        return (TriMesh(positions: outPos, tris: outTris), remap)
    }

    public func toPolyMesh() -> PolyMesh {
        let c = compacted()
        return PolyMesh(positions: c.positions, triangles: c.tris)
    }

    /// nil when consistent, else a short description of the first problem: opposite not symmetric, the vertices across
    /// an opposite pair not matching (same edge, opposite direction), or vertexCorner pointing at the wrong vertex.
    public func validate() -> String? {
        if opposite.count != tris.count { return "opposite has \(opposite.count) entries, tris \(tris.count)" }
        if vertexCorner.count != vertexCount { return "vertexCorner has \(vertexCorner.count) entries, \(vertexCount) vertices" }
        for c in 0..<tris.count {
            let o = opposite[c]
            if tris[c] < 0 {
                if o != -1 { return "removed corner \(c) has opposite \(o)" }
                continue
            }
            if o < 0 { continue }
            if Int(o) >= tris.count { return "opposite[\(c)] = \(o) out of range" }
            if opposite[Int(o)] != Int32(c) { return "opposite not symmetric at corner \(c)" }
            let c32 = Int32(c)
            if tris[Int(TriMesh.next(c32))] != tris[Int(TriMesh.prev(o))]
                || tris[Int(TriMesh.prev(c32))] != tris[Int(TriMesh.next(o))] {
                return "corners \(c) and \(o) are not the same edge in opposite directions"
            }
        }
        for v in 0..<vertexCount {
            let c = vertexCorner[v]
            if c >= 0 && (Int(c) >= tris.count || tris[Int(c)] != Int32(v)) {
                return "vertexCorner[\(v)] = \(c) is not at vertex \(v)"
            }
        }
        return nil
    }
}
