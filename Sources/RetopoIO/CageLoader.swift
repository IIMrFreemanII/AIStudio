import Foundation
import Render3D
import Retopo
import simd

public enum CageLoader {
    /// The quad cage of a remeshed GLB: its first mesh's positions welded by exact position (UV seams split vertices),
    /// with triangle pairs merged back into quads when the primitive is marked extras.quadPairs (triangles 2k and 2k+1
    /// share an edge); otherwise plain triangles. nil if the file can't be read or has no triangles.
    ///
    /// GLTFLoader rotates each pair so the off-edge corner sits at index 1, so the pair is not read as (a, b, c) and
    /// (a, c, d): the quad is rebuilt from the shared edge instead (p, o1, q, o2), keeping the winding.
    public static func load(_ glb: URL) throws -> PolyMesh? {
        guard let asset = try? GLTFLoader.load(contentsOf: glb), !asset.primitives.isEmpty else { return nil }
        let prim = asset.primitives[0]
        let copy = asset.primitiveCopy(0)
        let idx = copy.indices
        guard idx.count >= 3 else { return nil }

        // Weld by exact position: sort vertex ids by (x, y, z bits, id); the first id of a group is its representative.
        let n = copy.positions.count
        struct Key { var x: UInt32, y: UInt32, z: UInt32, id: Int32 }
        var keys = [Key]()
        keys.reserveCapacity(n)
        for v in 0..<n {
            let p = copy.positions[v]
            keys.append(Key(x: (p.x + 0).bitPattern, y: (p.y + 0).bitPattern, z: (p.z + 0).bitPattern, id: Int32(v)))
        }
        keys.sort { a, b in
            if a.x != b.x { return a.x < b.x }
            if a.y != b.y { return a.y < b.y }
            if a.z != b.z { return a.z < b.z }
            return a.id < b.id
        }
        var rep = [Int32](repeating: 0, count: n)
        var i = 0
        while i < n {
            var j = i + 1
            while j < n && keys[j].x == keys[i].x && keys[j].y == keys[i].y && keys[j].z == keys[i].z { j += 1 }
            for k in i..<j { rep[Int(keys[k].id)] = keys[i].id }
            i = j
        }
        var remap = [Int32](repeating: 0, count: n)
        var positions = [Float]()
        positions.reserveCapacity(n * 3)
        var next: Int32 = 0
        var newOfRep = [Int32](repeating: -1, count: n)
        for v in 0..<n where rep[v] == Int32(v) {
            newOfRep[v] = next; next += 1
            let p = copy.positions[v]
            positions.append(p.x); positions.append(p.y); positions.append(p.z)
        }
        for v in 0..<n { remap[v] = newOfRep[Int(rep[v])] }

        var m = PolyMesh(positions: positions)
        m.faceStart.reserveCapacity(idx.count / 3 + 1)
        m.faceVerts.reserveCapacity(idx.count)
        let triCount = idx.count / 3
        @inline(__always) func t(_ tri: Int, _ c: Int) -> Int32 { remap[Int(idx[tri * 3 + c])] }

        if prim.quadPairs && triCount % 2 == 0 {
            for k in 0..<(triCount / 2) {
                let a = 2 * k, b = 2 * k + 1
                let t1 = (t(a, 0), t(a, 1), t(a, 2)), t2 = (t(b, 0), t(b, 1), t(b, 2))
                // the corner of each triangle that is not on the other one
                func off(_ x: (Int32, Int32, Int32), _ y: (Int32, Int32, Int32)) -> Int? {
                    let flags = [x.0, x.1, x.2].map { $0 != y.0 && $0 != y.1 && $0 != y.2 }
                    return flags.filter { $0 }.count == 1 ? flags.firstIndex(of: true) : nil
                }
                if let o1 = off(t1, t2), let o2 = off(t2, t1) {
                    let c1 = [t1.0, t1.1, t1.2], c2 = [t2.0, t2.1, t2.2]
                    // (p, o1, q) in the first triangle's winding, then the second triangle's off corner
                    m.appendFace([c1[(o1 + 2) % 3], c1[o1], c1[(o1 + 1) % 3], c2[o2]])
                } else {
                    for tri in [a, b] { appendTriangle(&m, t(tri, 0), t(tri, 1), t(tri, 2)) }
                }
            }
        } else {
            for tri in 0..<triCount { appendTriangle(&m, t(tri, 0), t(tri, 1), t(tri, 2)) }
        }
        if m.faceCount == 0 { return nil }
        CageEdit.compact(&m)
        return m
    }

    private static func appendTriangle(_ m: inout PolyMesh, _ a: Int32, _ b: Int32, _ c: Int32) {
        if a == b || b == c || a == c { return }
        m.appendFace([a, b, c])
    }
}
