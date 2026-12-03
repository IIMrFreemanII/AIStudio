import Foundation
import simd

/// Pure Quad Draw operations on an editable cage: new points, faces wound to match their neighbours, strips grown from
/// border edges, and vertex welds. Flat arrays and Int32 handles; edge tests are one pass over the face stream.
public enum CageDraw {
    /// Appends a vertex; returns its id.
    @discardableResult public static func addVertex(_ m: inout PolyMesh, _ p: SIMD3<Float>) -> Int32 {
        let id = Int32(m.vertexCount)
        m.positions.append(p.x); m.positions.append(p.y); m.positions.append(p.z)
        return id
    }

    /// How many faces use the directed edge a→b, and how many use b→a (one pass over the faces).
    private static func edgeUse(_ m: PolyMesh, _ a: Int32, _ b: Int32) -> (forward: Int, reverse: Int) {
        var fwd = 0, rev = 0
        m.faceVerts.withUnsafeBufferPointer { fv in
            for f in 0..<m.faceCount {
                let s = Int(m.faceStart[f]), e = Int(m.faceStart[f + 1])
                if e - s < 2 { continue }
                for i in s..<e {
                    let u = fv[i], w = fv[i + 1 < e ? i + 1 : s]
                    if u == a && w == b { fwd += 1 } else if u == b && w == a { rev += 1 }
                }
            }
        }
        return (fwd, rev)
    }

    /// Adds a face over `verts` (3 or 4 distinct, valid ids). Winding: a face that shares an edge with the cage runs
    /// against its neighbours there (neighbours win over `normal`); a free-standing face follows `normal` (Newell).
    /// Rejected (nil, mesh unchanged) if ids repeat or are invalid, if it would need both orders to fit its
    /// neighbours, or if an edge would get a third face. Returns the new face's index.
    @discardableResult public static func addFace(_ m: inout PolyMesh, _ verts: [Int32], normal: SIMD3<Float>?) -> Int32? {
        let n = verts.count
        guard n == 3 || n == 4 else { return nil }
        let nv = Int32(m.vertexCount)
        for i in 0..<n {
            if verts[i] < 0 || verts[i] >= nv { return nil }
            for j in 0..<i where verts[j] == verts[i] { return nil }
        }
        // candidate directed keys in the given order and reversed; padded slots never match
        var fwd = SIMD4<UInt64>(repeating: .max), rev = SIMD4<UInt64>(repeating: .max)
        for i in 0..<n {
            let a = verts[i], b = verts[(i + 1) % n]
            fwd[i] = CageLoops.dkey(a, b)
            rev[i] = CageLoops.dkey(b, a)
        }
        var same = SIMD4<Int32>(repeating: 0), opp = SIMD4<Int32>(repeating: 0)
        m.faceVerts.withUnsafeBufferPointer { fv in
            for f in 0..<m.faceCount {
                let s = Int(m.faceStart[f]), e = Int(m.faceStart[f + 1])
                if e - s < 2 { continue }
                for i in s..<e {
                    let k = CageLoops.dkey(fv[i], fv[i + 1 < e ? i + 1 : s])
                    for j in 0..<n {
                        if k == fwd[j] { same[j] += 1 } else if k == rev[j] { opp[j] += 1 }
                    }
                }
            }
        }
        var anySame = false, anyOpp = false
        for j in 0..<n {
            if same[j] + opp[j] >= 2 { return nil }
            if same[j] > 0 { anySame = true }
            if opp[j] > 0 { anyOpp = true }
        }
        if anySame && anyOpp { return nil }
        var reverse = false
        if anySame {
            reverse = true
        } else if !anyOpp, let normal {
            var nrm = SIMD3<Float>.zero
            for i in 0..<n {
                let p = m.position(Int(verts[i])), q = m.position(Int(verts[(i + 1) % n]))
                nrm += SIMD3(  (p.y - q.y) * (p.z + q.z),
                               (p.z - q.z) * (p.x + q.x),
                               (p.x - q.x) * (p.y + q.y))
            }
            if simd_dot(nrm, normal) < 0 { reverse = true }
        }
        let f = Int32(m.faceCount)
        if reverse { m.appendFace(verts.reversed()) } else { m.appendFace(verts) }
        return f
    }

    /// True when (a, b) is an edge used by exactly one face. One pass over the faces.
    public static func isBoundaryEdge(_ m: PolyMesh, _ a: Int32, _ b: Int32) -> Bool {
        let u = edgeUse(m, a, b)
        return u.forward + u.reverse == 1
    }

    /// Grows a strip from boundary edge (a, b): new vertices at `pa` (next to a) and `pb` (next to b) and the quad
    /// (a, b, nb, na), wound against the existing face's direction of that edge so the strip continues the surface.
    public static func extrude(_ m: inout PolyMesh, _ a: Int32, _ b: Int32, pa: SIMD3<Float>, pb: SIMD3<Float>) -> (face: Int32, na: Int32, nb: Int32)? {
        let nv = Int32(m.vertexCount)
        guard a >= 0, b >= 0, a < nv, b < nv, a != b else { return nil }
        let u = edgeUse(m, a, b)
        guard u.forward + u.reverse == 1 else { return nil }
        let na = addVertex(&m, pa), nb = addVertex(&m, pb)
        let f = Int32(m.faceCount)
        // the existing face has a→b: the new one must have b→a
        if u.forward == 1 { m.appendFace([b, a, na, nb]) } else { m.appendFace([a, b, nb, na]) }
        return (f, na, nb)
    }

    /// Welds vertex v into w: v's uses become w, kept at w's position; faces that collapse are removed and unused vertices
    /// compacted. Returns the vertex map (old → new) and w's new id. v == w or invalid: no change (identity map).
    @discardableResult public static func weld(_ m: inout PolyMesh, _ v: Int32, into w: Int32) -> (map: [Int32], merged: Int32) {
        let n = Int32(m.vertexCount)
        let valid = v >= 0 && w >= 0 && v < n && w < n
        if !valid || v == w {
            return ((0..<m.vertexCount).map { Int32($0) }, valid ? w : -1)
        }
        let r = CageEdit.merge(&m, [v, w], at: m.position(Int(w)))
        var map = r.map
        map[Int(v)] = map[Int(w)]   // v's uses became w
        return (map, map[Int(w)])
    }
}
