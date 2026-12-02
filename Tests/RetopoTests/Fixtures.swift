import Foundation
@testable import Retopo

enum Fixture {
    /// Closed cube [-h, h]^3 of n x n quads per side with shared (welded) vertices, outward normals.
    static func quadCube(_ n: Int, h: Float = 1) -> PolyMesh {
        var m = PolyMesh()
        var ids = [Int: Int32]()
        func vid(_ i: Int, _ j: Int, _ k: Int) -> Int32 {
            let key = (i * (n + 1) + j) * (n + 1) + k
            if let v = ids[key] { return v }
            let v = Int32(m.vertexCount)
            let f = { (x: Int) -> Float in -h + 2 * h * Float(x) / Float(n) }
            m.positions += [f(i), f(j), f(k)]
            ids[key] = v
            return v
        }
        for axis in 0..<3 {
            for side in [0, n] {
                for u in 0..<n {
                    for v in 0..<n {
                        func pt(_ a: Int, _ b: Int) -> Int32 {
                            var c = [0, 0, 0]
                            c[axis] = side; c[(axis + 1) % 3] = a; c[(axis + 2) % 3] = b
                            return vid(c[0], c[1], c[2])
                        }
                        var q = [pt(u, v), pt(u + 1, v), pt(u + 1, v + 1), pt(u, v + 1)]
                        // axis normal of (u, v) ordering is +axis; flip for the low side
                        if side == 0 { q.reverse() }
                        m.appendFace(q)
                    }
                }
            }
        }
        return m
    }

    /// The same cube with one separate copy of the vertices per face (UV-seam style), optionally jittered.
    static func splitCube(_ n: Int, jitter: Float = 0) -> PolyMesh {
        let src = quadCube(n)
        var m = PolyMesh()
        var s: Float = 1
        for f in 0..<src.faceCount {
            var q = [Int32]()
            for i in Int(src.faceStart[f])..<Int(src.faceStart[f + 1]) {
                let p = src.position(Int(src.faceVerts[i]))
                let j = jitter * (f % 2 == 0 ? 0 : 1) * s
                s = -s
                q.append(Int32(m.vertexCount))
                m.positions += [p.x + j, p.y, p.z]
            }
            m.appendFace(q)
        }
        return m
    }

    static func triCube(_ n: Int, h: Float = 1) -> PolyMesh {
        let q = quadCube(n, h: h)
        return PolyMesh(positions: q.positions, triangles: q.triangulated())
    }

    static func sphere(rings: Int, segments: Int, radius: Float = 1) -> PolyMesh {
        var pos: [Float] = [0, radius, 0]
        for r in 1..<rings {
            let th = Float.pi * Float(r) / Float(rings)
            for s in 0..<segments {
                let ph = 2 * Float.pi * Float(s) / Float(segments)
                pos += [radius * sin(th) * cos(ph), radius * cos(th), radius * sin(th) * sin(ph)]
            }
        }
        pos += [0, -radius, 0]
        let bottom = Int32(pos.count / 3 - 1)
        var tris = [Int32]()
        func ring(_ r: Int, _ s: Int) -> Int32 { Int32(1 + (r - 1) * segments + s % segments) }
        for s in 0..<segments { tris += [0, ring(1, s + 1), ring(1, s)] }
        for r in 1..<(rings - 1) {
            for s in 0..<segments {
                let a = ring(r, s), b = ring(r, s + 1), c = ring(r + 1, s), d = ring(r + 1, s + 1)
                tris += [a, b, c, b, d, c]
            }
        }
        for s in 0..<segments { tris += [bottom, ring(rings - 1, s), ring(rings - 1, s + 1)] }
        return PolyMesh(positions: pos, triangles: tris)
    }

    /// Open cylinder of radius 1 and height 2 (y from 1 down to -1), no caps, outward normals.
    static func openCylinder(rows: Int, segments: Int) -> PolyMesh {
        var pos = [Float]()
        for i in 0...rows {
            let y = 1 - 2 * Float(i) / Float(rows)
            for s in 0..<segments {
                let ph = 2 * Float.pi * Float(s) / Float(segments)
                pos += [cos(ph), y, sin(ph)]
            }
        }
        func vid(_ i: Int, _ s: Int) -> Int32 { Int32(i * segments + s % segments) }
        var tris = [Int32]()
        for i in 0..<rows {
            for s in 0..<segments {
                let a = vid(i, s), b = vid(i, s + 1), c = vid(i + 1, s), d = vid(i + 1, s + 1)
                tris += [a, b, c, b, d, c]
            }
        }
        return PolyMesh(positions: pos, triangles: tris)
    }
}
