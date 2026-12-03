import Foundation
import simd

/// Options for `Creases.find`.
public struct CreaseOptions: Sendable, Codable, Equatable {
    public var sharpAngle: Float = 40        // degrees: an edge is sharp when its two face normals differ by more
    public var minLength: Float = 0          // absolute: crease groups shorter than this in total are dropped (caller passes ≈ 2 quads)
    public var smoothPasses = 3              // Laplacian passes on each polyline's interior points (ends and corners stay)
    public var spacing: Float = 0            // absolute: resample each polyline to about this point spacing after smoothing (0 = keep the mesh points)
    /// At a junction (3 or more crease edges) a curve goes on along the edge that continues it within this many
    /// degrees, so noise spurs don't cut long creases into pieces; true corners (no straight continuation) end curves.
    public var joinAngle: Float = 35
    public init() {}
}

public struct CreaseReport: Sendable, Codable, Equatable {
    public var sharpEdges = 0, keptEdges = 0  // before / after the minLength filter
    public var curves = 0, closedCurves = 0, corners = 0
    public var length: Float = 0              // total kept polyline length
    public var seconds = 0.0
    public init() {}
}

/// Finds the sharp creases (hard edges) of a triangle mesh and returns them as smooth polylines (GuideCurves).
/// Border edges are not creases (the remesher keeps open borders already).
public enum Creases {
    public static func find(_ mesh: TriMesh, options: CreaseOptions = .init()) -> (curves: GuideCurves, report: CreaseReport) {
        let t0 = Date()
        var report = CreaseReport()
        var out = GuideCurves()
        let nv = mesh.vertexCount
        let slots = mesh.triangleSlots
        let cosLimit = cos(options.sharpAngle * .pi / 180)
        let cosJoin = cos(options.joinAngle * .pi / 180)

        // Unit face normals, one pass.
        var normals = [SIMD3<Float>](repeating: .zero, count: slots)
        for t in 0..<slots where mesh.tris[t * 3] >= 0 {
            let a = mesh.position(mesh.tris[t * 3]), b = mesh.position(mesh.tris[t * 3 + 1]), c = mesh.position(mesh.tris[t * 3 + 2])
            let n = cross(b - a, c - a)
            let l = length(n)
            normals[t] = l > 0 ? n / l : .zero
        }

        // 1. Sharp edges (each undirected interior edge once: from the corner whose opposite is larger).
        var ea = [Int32](), eb = [Int32]()
        for c in 0..<mesh.tris.count {
            let o = Int(mesh.opposite[c])
            guard o > c else { continue }
            if dot(normals[c / 3], normals[o / 3]) < cosLimit {
                ea.append(mesh.tris[Int(TriMesh.next(Int32(c)))])
                eb.append(mesh.tris[Int(TriMesh.prev(Int32(c)))])
            }
        }
        let ne = ea.count
        report.sharpEdges = ne
        guard ne > 0 else { report.seconds = Date().timeIntervalSince(t0); return (out, report) }

        // 2. Groups: union-find over vertices, group length per root.
        var parent = [Int32](repeating: 0, count: nv)
        for i in 0..<nv { parent[i] = Int32(i) }
        @inline(__always) func root(_ v: Int32, _ parent: inout [Int32]) -> Int32 {
            var r = v
            while parent[Int(r)] != r { r = parent[Int(r)] }
            var x = v
            while parent[Int(x)] != r { let n = parent[Int(x)]; parent[Int(x)] = r; x = n }
            return r
        }
        var elen = [Float](repeating: 0, count: ne)
        for e in 0..<ne {
            elen[e] = distance(mesh.position(ea[e]), mesh.position(eb[e]))
            let ra = root(ea[e], &parent), rb = root(eb[e], &parent)
            if ra != rb { parent[Int(max(ra, rb))] = min(ra, rb) }
        }
        var groupLen = [Float](repeating: 0, count: nv)
        for e in 0..<ne { groupLen[Int(root(ea[e], &parent))] += elen[e] }
        var keep = [Bool](repeating: true, count: ne)
        var kept = 0
        for e in 0..<ne {
            keep[e] = groupLen[Int(root(ea[e], &parent))] >= options.minLength
            if keep[e] { kept += 1 }
        }
        report.keptEdges = kept
        guard kept > 0 else { report.seconds = Date().timeIntervalSince(t0); return (out, report) }

        // 3. CSR vertex -> kept sharp edges.
        var off = [Int32](repeating: 0, count: nv + 1)
        for e in 0..<ne where keep[e] { off[Int(ea[e]) + 1] += 1; off[Int(eb[e]) + 1] += 1 }
        for v in 0..<nv { off[v + 1] += off[v] }
        var fill = off
        var adj = [Int32](repeating: 0, count: Int(off[nv]))
        for e in 0..<ne where keep[e] {
            adj[Int(fill[Int(ea[e])])] = Int32(e); fill[Int(ea[e])] += 1
            adj[Int(fill[Int(eb[e])])] = Int32(e); fill[Int(eb[e])] += 1
        }
        @inline(__always) func degree(_ v: Int) -> Int { Int(off[v + 1] - off[v]) }
        for v in 0..<nv where degree(v) >= 3 { report.corners += 1 }

        // Walk chains.
        var visited = [Bool](repeating: false, count: ne)
        var pts = [SIMD3<Float>]()
        var scratch = [SIMD3<Float>]()
        let spacing = options.spacing
        let passes = options.smoothPasses

        func emit(closed: Bool) {
            // 4. smoothing
            let n = pts.count
            if passes > 0 && n >= 3 {
                for _ in 0..<passes {
                    scratch = pts
                    if closed {
                        for i in 0..<n {
                            scratch[i] = 0.5 * pts[i] + 0.25 * (pts[(i + n - 1) % n] + pts[(i + 1) % n])
                        }
                    } else {
                        for i in 1..<(n - 1) { scratch[i] = 0.5 * pts[i] + 0.25 * (pts[i - 1] + pts[i + 1]) }
                    }
                    swap(&pts, &scratch)
                }
            }
            // 5. resample
            if spacing > 0 && n >= 2 {
                var cum = [Float](repeating: 0, count: n + 1)
                let segs = closed ? n : n - 1
                for i in 0..<segs { cum[i + 1] = cum[i] + distance(pts[i], pts[(i + 1) % n]) }
                let total = cum[segs]
                if total > 0 {
                    let m = max(1, Int((total / spacing).rounded()))
                    let count = closed ? m : m + 1
                    var res = [SIMD3<Float>](); res.reserveCapacity(count)
                    var k = 0
                    for j in 0..<count {
                        let s = total * Float(j) / Float(m)
                        while k < segs - 1 && cum[k + 1] < s { k += 1 }
                        let l = cum[k + 1] - cum[k]
                        let f = l > 0 ? min(max((s - cum[k]) / l, 0), 1) : 0
                        res.append(pts[k] + f * (pts[(k + 1) % n] - pts[k]))
                    }
                    pts = res
                }
            }
            let before = out.count
            out.append(pts, closed: closed, label: "crease")
            if out.count > before {
                report.curves += 1
                if closed { report.closedCurves += 1 }
                report.length += out.length(out.count - 1)
            }
        }

        func walk(from v0: Int, edge e0: Int, closed: Bool) {
            pts.removeAll(keepingCapacity: true)
            var v = v0, e = e0
            pts.append(mesh.position(Int32(v)))
            while true {
                visited[e] = true
                let w = Int(ea[e]) == v ? Int(eb[e]) : Int(ea[e])
                if closed && w == v0 { break }
                pts.append(mesh.position(Int32(w)))
                if !closed && degree(w) == 1 { break }
                var n = -1
                if degree(w) == 2 {
                    // the other kept edge at w
                    let s = Int(off[w])
                    n = Int(adj[s]) == e ? Int(adj[s + 1]) : Int(adj[s])
                } else {
                    // junction: the unvisited edge that continues straightest, if within joinAngle
                    let din = normalize(mesh.position(Int32(w)) - mesh.position(Int32(v)))
                    var best = cosJoin
                    for k in Int(off[w])..<Int(off[w + 1]) {
                        let f = Int(adj[k])
                        if f == e || visited[f] { continue }
                        let u = Int(ea[f]) == w ? Int(eb[f]) : Int(ea[f])
                        let c = dot(din, normalize(mesh.position(Int32(u)) - mesh.position(Int32(w))))
                        if c > best { best = c; n = f }
                    }
                    if n < 0 { break }
                }
                if visited[n] { break }
                v = w; e = n
            }
            emit(closed: closed)
        }

        for v in 0..<nv where degree(v) != 2 && degree(v) > 0 {
            for k in Int(off[v])..<Int(off[v + 1]) where !visited[Int(adj[k])] {
                walk(from: v, edge: Int(adj[k]), closed: false)
            }
        }
        for e in 0..<ne where keep[e] && !visited[e] {
            walk(from: Int(ea[e]), edge: e, closed: true)
        }
        report.seconds = Date().timeIntervalSince(t0)
        return (out, report)
    }
}
