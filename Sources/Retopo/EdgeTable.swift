/// Unique undirected edges of a mesh with face counts, plus per-vertex valence and boundary flags.
public struct EdgeTable: Sendable {
    /// Unique edge keys, `UInt64(min) << 32 | UInt64(max)`, sorted.
    public let keys: [UInt64]
    /// Faces per edge, parallel to `keys`.
    public let faceCounts: [Int32]
    /// Unique edges at each vertex.
    public let valence: [Int32]
    public let boundaryVertex: [Bool]
    public let boundaryEdges: Int
    public let nonManifoldEdges: Int

    public init(_ mesh: PolyMesh) {
        var all = [UInt64]()
        all.reserveCapacity(mesh.faceVerts.count)
        for f in 0..<mesh.faceCount {
            let s = Int(mesh.faceStart[f]), e = Int(mesh.faceStart[f + 1])
            if e - s < 2 { continue }
            for i in s..<e {
                let a = mesh.faceVerts[i], b = mesh.faceVerts[i + 1 < e ? i + 1 : s]
                if a == b { continue }
                let lo = UInt64(UInt32(min(a, b))), hi = UInt64(UInt32(max(a, b)))
                all.append(lo << 32 | hi)
            }
        }
        all.sort()
        var k = [UInt64](), c = [Int32]()
        k.reserveCapacity(all.count / 2 + 1); c.reserveCapacity(all.count / 2 + 1)
        var i = 0
        while i < all.count {
            var j = i + 1
            while j < all.count && all[j] == all[i] { j += 1 }
            k.append(all[i]); c.append(Int32(j - i))
            i = j
        }
        var val = [Int32](repeating: 0, count: mesh.vertexCount)
        var bv = [Bool](repeating: false, count: mesh.vertexCount)
        var be = 0, nm = 0
        for e in 0..<k.count {
            let a = Int(k[e] >> 32), b = Int(k[e] & 0xFFFF_FFFF)
            val[a] += 1; val[b] += 1
            if c[e] == 1 { be += 1; bv[a] = true; bv[b] = true }
            if c[e] > 2 { nm += 1 }
        }
        keys = k; faceCounts = c; valence = val; boundaryVertex = bv
        boundaryEdges = be; nonManifoldEdges = nm
    }
}
