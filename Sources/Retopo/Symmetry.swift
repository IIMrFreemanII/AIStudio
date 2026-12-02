import Foundation
import simd

/// Mirror symmetry for the remesher: find the plane a model is symmetric about, cut the model to one side, and
/// mirror a remeshed half back into a whole mesh whose two sides match.
public enum Symmetry {
    public struct Plane: Sendable, Equatable {
        public var axis: SymmetryAxis
        public var offset: Float
        public init(axis: SymmetryAxis, offset: Float) { self.axis = axis; self.offset = offset }
        /// Unit normal (xyz) and offset (w): s(p) = dot(normal, p) - offset.
        public var vector: SIMD4<Float> {
            var n = SIMD3<Float>.zero
            n[axis.index] = 1
            return SIMD4(n, offset)
        }
    }

    /// Mean distance from the mirrored `samples` (xyz packed) to the surface, ÷ `diagonal`.
    static func mirrorError(_ index: SurfaceIndex, samples: [Float], axis: Int, offset: Float, diagonal: Float) -> Float {
        var m = samples
        var i = axis
        while i < m.count { m[i] = 2 * offset - m[i]; i += 3 }
        let d = index.closestDistances(m)
        var sum = 0.0
        for x in d { sum += Double(x) }
        return d.isEmpty ? .infinity : Float(sum / Double(d.count)) / max(diagonal, 1e-20)
    }

    /// The best plane offset along `axis` and its mirror error (mean distance ÷ diagonal). Starts from the bounding
    /// box centre and the area centroid, then refines by halving steps.
    public static func fit(_ mesh: TriMesh, index: SurfaceIndex, axis: SymmetryAxis, samples: Int = 1500) -> (offset: Float, error: Float) {
        let pts = Sampling.uniformPoints(positions: mesh.positions, triangles: mesh.tris.filter { $0 >= 0 }, count: samples, seed: 7)
        return fit(index, samples: pts, mesh: mesh, axis: axis.index)
    }

    static func fit(_ index: SurfaceIndex, samples: [Float], mesh: TriMesh, axis a: Int) -> (offset: Float, error: Float) {
        guard !samples.isEmpty else { return (0, .infinity) }
        var lo = Float.infinity, hi = -Float.infinity
        var v = a
        while v < mesh.positions.count { lo = min(lo, mesh.positions[v]); hi = max(hi, mesh.positions[v]); v += 3 }
        var diag2: Float = 0
        do {
            var mn = SIMD3<Float>(repeating: .infinity), mx = SIMD3<Float>(repeating: -.infinity)
            var i = 0
            while i < mesh.positions.count {
                let p = SIMD3<Float>(mesh.positions[i], mesh.positions[i + 1], mesh.positions[i + 2])
                mn = pointwiseMin(mn, p); mx = pointwiseMax(mx, p); i += 3
            }
            diag2 = ((mx - mn) * (mx - mn)).sum()
        }
        let diagonal = diag2.squareRoot()
        var mean = 0.0
        var i = a
        while i < samples.count { mean += Double(samples[i]); i += 3 }
        mean /= Double(samples.count / 3)
        var best = (offset: (lo + hi) / 2, error: Float.infinity)
        for c in [(lo + hi) / 2, Float(mean), ((lo + hi) / 2 + Float(mean)) / 2] {
            let e = mirrorError(index, samples: samples, axis: a, offset: c, diagonal: diagonal)
            if e < best.error { best = (c, e) }
        }
        var step = 0.01 * diagonal
        for _ in 0..<6 {
            for c in [best.offset - step, best.offset + step] {
                let e = mirrorError(index, samples: samples, axis: a, offset: c, diagonal: diagonal)
                if e < best.error { best = (c, e) }
            }
            step /= 2
        }
        return best
    }

    /// The axis whose mirror fits best when its error is at most `maxError` (mean distance ÷ diagonal), else nil;
    /// `errors` = each axis's best error (x, y, z).
    public static func detect(_ mesh: TriMesh, index: SurfaceIndex, maxError: Float = 0.01,
                              samples: Int = 1500) -> (plane: Plane?, errors: [Float]) {
        let pts = Sampling.uniformPoints(positions: mesh.positions, triangles: mesh.tris.filter { $0 >= 0 }, count: samples, seed: 7)
        var errors = [Float]()
        var best: Plane?
        var bestError = Float.infinity
        for axis in SymmetryAxis.allCases {
            let f = fit(index, samples: pts, mesh: mesh, axis: axis.index)
            errors.append(f.error)
            if f.error < bestError { bestError = f.error; best = Plane(axis: axis, offset: f.offset) }
        }
        return (bestError <= maxError ? best : nil, errors)
    }

    /// The part of `mesh` on the positive side of `plane` (s ≥ 0): triangles across the plane are clipped, with new
    /// vertices exactly on it (shared per cut edge); vertices within `snap` of the plane move onto it first.
    /// Triangles lying in the plane are dropped.
    public static func cut(_ mesh: TriMesh, plane: Plane, snap: Float) -> TriMesh {
        let a = plane.axis.index, d = plane.offset
        var pos = mesh.positions
        let n = mesh.vertexCount
        var s = [Float](repeating: 0, count: n)
        for v in 0..<n {
            var x = pos[v * 3 + a] - d
            if abs(x) <= snap { x = 0; pos[v * 3 + a] = d }
            s[v] = x
        }
        var tris = [Int32]()
        tris.reserveCapacity(mesh.tris.count)
        var cutVertex = [UInt64: Int32]()            // undirected edge (min << 32 | max) → its vertex on the plane
        var poly = [Int32]()
        poly.reserveCapacity(4)
        func crossing(_ u: Int32, _ w: Int32) -> Int32 {
            let key = UInt64(UInt32(min(u, w))) << 32 | UInt64(UInt32(max(u, w)))
            if let id = cutVertex[key] { return id }
            let su = s[Int(u)], sw = s[Int(w)]
            let t = su / (su - sw)
            let pu = SIMD3<Float>(pos[Int(u) * 3], pos[Int(u) * 3 + 1], pos[Int(u) * 3 + 2])
            let pw = SIMD3<Float>(pos[Int(w) * 3], pos[Int(w) * 3 + 1], pos[Int(w) * 3 + 2])
            var p = pu + (pw - pu) * t
            p[a] = d
            let id = Int32(pos.count / 3)
            pos.append(p.x); pos.append(p.y); pos.append(p.z)
            s.append(0)
            cutVertex[key] = id
            return id
        }
        var t = 0
        while t < mesh.tris.count {
            defer { t += 3 }
            let v0 = mesh.tris[t], v1 = mesh.tris[t + 1], v2 = mesh.tris[t + 2]
            if v0 < 0 { continue }
            let s0 = s[Int(v0)], s1 = s[Int(v1)], s2 = s[Int(v2)]
            if s0 >= 0 && s1 >= 0 && s2 >= 0 {
                if s0 == 0 && s1 == 0 && s2 == 0 { continue }
                tris.append(v0); tris.append(v1); tris.append(v2)
                continue
            }
            if s0 <= 0 && s1 <= 0 && s2 <= 0 { continue }
            poly.removeAll(keepingCapacity: true)
            let vs = [v0, v1, v2], ss = [s0, s1, s2]
            for k in 0..<3 {
                let j = (k + 1) % 3
                if ss[k] >= 0 { poly.append(vs[k]) }
                if (ss[k] > 0 && ss[j] < 0) || (ss[k] < 0 && ss[j] > 0) { poly.append(crossing(vs[k], vs[j])) }
            }
            if poly.count < 3 { continue }
            for k in 1..<(poly.count - 1) { tris.append(poly[0]); tris.append(poly[k]); tris.append(poly[k + 1]) }
        }
        return TriMesh(positions: pos, tris: tris).compacted()
    }

    /// `half` plus its mirror image (reversed faces), as one triangle soup sharing nothing: the surface to project the
    /// mirrored result onto.
    static func mirroredSurface(_ half: TriMesh, plane: Plane) -> (positions: [Float], triangles: [Int32]) {
        let a = plane.axis.index, d = plane.offset
        let n = half.vertexCount
        var pos = half.positions
        pos.reserveCapacity(n * 6)
        for v in 0..<n {
            var p = SIMD3<Float>(half.positions[v * 3], half.positions[v * 3 + 1], half.positions[v * 3 + 2])
            p[a] = 2 * d - p[a]
            pos.append(p.x); pos.append(p.y); pos.append(p.z)
        }
        var tris = [Int32]()
        tris.reserveCapacity(half.tris.count * 2)
        var t = 0
        while t < half.tris.count {
            let v0 = half.tris[t], v1 = half.tris[t + 1], v2 = half.tris[t + 2]
            if v0 >= 0 {
                tris.append(v0); tris.append(v1); tris.append(v2)
                tris.append(v0 + Int32(n)); tris.append(v2 + Int32(n)); tris.append(v1 + Int32(n))
            }
            t += 3
        }
        return (pos, tris)
    }

    /// The whole mesh from a remeshed half: boundary vertices within `seam` of the plane move onto it and are shared
    /// with their mirror images; every other vertex gets a mirrored copy, and every face a mirrored, reversed copy.
    /// Returns the mesh and how many vertices were joined on the seam.
    public static func mirror(_ half: PolyMesh, plane: Plane, seam: Float) -> (mesh: PolyMesh, seamVertices: Int) {
        let a = plane.axis.index, d = plane.offset
        let n = half.vertexCount
        var onSeam = [Bool](repeating: false, count: n)
        let dkeys = QuadExtract.directedKeys(half)
        var pos = half.positions
        var joined = 0
        for k in dkeys {
            let u = k >> 32, w = k & 0xFFFF_FFFF
            if QuadExtract.containsKey(dkeys, w << 32 | u) { continue }
            for v in [Int(u), Int(w)] where !onSeam[v] && abs(pos[v * 3 + a] - d) <= seam {
                onSeam[v] = true
                pos[v * 3 + a] = d
                joined += 1
            }
        }
        var map = [Int32](repeating: 0, count: n)
        var next = Int32(n)
        pos.reserveCapacity(n * 6)
        for v in 0..<n {
            if onSeam[v] { map[v] = Int32(v); continue }
            map[v] = next; next += 1
            var p = SIMD3<Float>(pos[v * 3], pos[v * 3 + 1], pos[v * 3 + 2])
            p[a] = 2 * d - p[a]
            pos.append(p.x); pos.append(p.y); pos.append(p.z)
        }
        var out = PolyMesh(positions: pos, faceStart: half.faceStart, faceVerts: half.faceVerts)
        out.faceStart.reserveCapacity(half.faceStart.count * 2)
        out.faceVerts.reserveCapacity(half.faceVerts.count * 2)
        for f in 0..<half.faceCount {
            let s = Int(half.faceStart[f]), e = Int(half.faceStart[f + 1])
            var i = e - 1
            while i >= s { out.faceVerts.append(map[Int(half.faceVerts[i])]); i -= 1 }
            out.faceStart.append(Int32(out.faceVerts.count))
        }
        return (out, joined)
    }
}
