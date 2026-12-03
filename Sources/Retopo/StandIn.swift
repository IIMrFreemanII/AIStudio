import Foundation
import simd

/// The stand-in surface's settings. Sizes are in quads (the target quad edge length), so the cleanup follows the
/// quad count: what is smaller than about a quad is noise to the retopology.
public struct StandInOptions: Sendable, Codable, Equatable {
    public var enabled = false
    /// Rebuild with grid cells this many per quad edge; holes, handles and gaps under `closeQuads` quads fuse shut.
    public var cellsPerQuad: Float = 2
    /// Snap the rebuilt surface back onto the original where it barely moved. Off: the stand-in keeps only what the
    /// quad-scale grid sees, as an artist's retopology ignores what is smaller than its quads.
    public var snap = false
    public var closeQuads: Float = 1
    /// Grid cells along the longest side at most (the cells grow past quad / cellsPerQuad when this caps them).
    public var maxResolution = 320
    /// Feature-keeping Taubin passes after the rebuild: vertices on one crease move along it, corners stay put.
    public var smoothPasses = 12
    public var sharpAngle: Float = 40
    public init() {}
}

public struct StandInReport: Sendable, Codable, Equatable {
    public var genusBefore = 0, genusAfter = 0
    public var rebuilt = false            // the rebuild was kept (it added no handles)
    public var resolution = 0
    public var closeRadius: Float = 0     // voxels
    public var creaseVertices = 0, cornerVertices = 0
    public var seconds = 0.0
    public init() {}
}

/// A clean stand-in for the remesher to lay quads out on: small holes and handles closed, bumps under a quad smoothed
/// away, creases kept. The final quads are projected back onto the original surface.
public enum StandIn {
    public static func build(_ mesh: TriMesh, scale: Float, options: StandInOptions) -> (mesh: TriMesh, report: StandInReport) {
        let t0 = Date()
        var report = StandInReport()
        report.genusBefore = SurfaceRebuild.genus(mesh)
        var out = mesh
        // topology and shape: a rebuild at the quad scale, kept unless it adds handles (closing can bridge parts that
        // lie close together)
        if MeshCleanup.countBoundaryLoops(mesh) == 0 {
            var lo = SIMD3<Float>(repeating: .infinity), hi = SIMD3<Float>(repeating: -.infinity)
            for v in 0..<mesh.vertexCount { let p = mesh.position(Int32(v)); lo = simd_min(lo, p); hi = simd_max(hi, p) }
            let longest = (hi - lo).max()
            let wanted = Int((longest / max(scale / options.cellsPerQuad, 1e-9)).rounded(.up))
            var ro = RebuildOptions()
            ro.resolution = min(max(wanted, 32), options.maxResolution)
            ro.snap = options.snap
            let cellsPerQuad = scale / (longest / Float(ro.resolution))
            ro.closeRadius = max(1, options.closeQuads * cellsPerQuad / 2)   // gaps up to 2 × radius voxels fuse
            report.resolution = ro.resolution
            report.closeRadius = ro.closeRadius
            let (rebuilt, rr) = SurfaceRebuild.rebuild(mesh, options: ro)
            let g = SurfaceRebuild.genus(rebuilt)
            if rebuilt.liveTriangleCount > 0 && g <= report.genusBefore {
                out = rebuilt.compacted()
                report.rebuilt = true
            }
            _ = rr
        }
        report.genusAfter = report.rebuilt ? SurfaceRebuild.genus(out) : report.genusBefore
        // shape: smoothing that keeps creases
        if options.smoothPasses > 0 {
            let (c, k) = smooth(&out, passes: options.smoothPasses, sharpAngle: options.sharpAngle)
            report.creaseVertices = c; report.cornerVertices = k
        }
        report.seconds = Date().timeIntervalSince(t0)
        return (out, report)
    }

    /// Taubin smoothing (λ 0.5, μ −0.53) where a vertex with no sharp edge averages all its neighbours, a vertex on
    /// exactly two sharp edges averages only its two crease neighbours (it slides along the crease), and any other
    /// vertex with sharp edges (a corner) or on the border stays. Sharp = dihedral angle above `sharpAngle`, measured
    /// once before smoothing. Returns (crease vertices, fixed corner vertices).
    @discardableResult
    static func smooth(_ m: inout TriMesh, passes: Int, sharpAngle: Float) -> (crease: Int, corner: Int) {
        let n = m.vertexCount, nT = m.triangleSlots
        guard n > 0, passes > 0 else { return (0, 0) }
        // face normals
        var fn = [SIMD3<Float>](repeating: .zero, count: nT)
        for t in 0..<nT where m.tris[3 * t] >= 0 {
            let a = m.position(m.tris[3 * t]), b = m.position(m.tris[3 * t + 1]), c = m.position(m.tris[3 * t + 2])
            let x = cross(b - a, c - a), l = length(x)
            fn[t] = l > 0 ? x / l : .zero
        }
        let cosSharp = cos(sharpAngle * .pi / 180)
        // undirected edges once each (from the corner whose start vertex is smaller, or border corners): CSR by vertex
        var degree = [Int32](repeating: 0, count: n + 1), sharpCount = [Int32](repeating: 0, count: n)
        var border = [Bool](repeating: false, count: n)
        var ea = [Int32](), eb = [Int32](), esharp = [Bool]()
        ea.reserveCapacity(nT * 3 / 2 + 8); eb.reserveCapacity(nT * 3 / 2 + 8); esharp.reserveCapacity(nT * 3 / 2 + 8)
        for c in 0..<(nT * 3) where m.tris[c] >= 0 {
            let a = m.tris[Int(TriMesh.next(Int32(c)))], b = m.tris[Int(TriMesh.prev(Int32(c)))]   // the edge opposite corner c
            let o = m.opposite[c]
            if o < 0 { border[Int(a)] = true; border[Int(b)] = true; ea.append(a); eb.append(b); esharp.append(false); continue }
            if a > b { continue }
            let sharp = dot(fn[c / 3], fn[Int(o) / 3]) < cosSharp
            ea.append(a); eb.append(b); esharp.append(sharp)
            if sharp { sharpCount[Int(a)] += 1; sharpCount[Int(b)] += 1 }
        }
        // neighbours per vertex: all, or crease ones only
        for e in 0..<ea.count {
            let a = Int(ea[e]), b = Int(eb[e])
            let useA = sharpCount[a] == 0 || (sharpCount[a] == 2 && esharp[e])
            let useB = sharpCount[b] == 0 || (sharpCount[b] == 2 && esharp[e])
            if useA { degree[a + 1] += 1 }
            if useB { degree[b + 1] += 1 }
        }
        for v in 0..<n { degree[v + 1] += degree[v] }
        var adj = [Int32](repeating: 0, count: Int(degree[n]))
        var fill = Array(degree[0..<n])
        for e in 0..<ea.count {
            let a = Int(ea[e]), b = Int(eb[e])
            if sharpCount[a] == 0 || (sharpCount[a] == 2 && esharp[e]) { adj[Int(fill[a])] = Int32(b); fill[a] += 1 }
            if sharpCount[b] == 0 || (sharpCount[b] == 2 && esharp[e]) { adj[Int(fill[b])] = Int32(a); fill[b] += 1 }
        }
        var fixed = [Bool](repeating: false, count: n)
        var crease = 0, corner = 0
        for v in 0..<n {
            if border[v] || (sharpCount[v] != 0 && sharpCount[v] != 2) { fixed[v] = true; if !border[v] { corner += 1 } }
            else if sharpCount[v] == 2 { crease += 1 }
        }
        var pos = m.positions, delta = [Float](repeating: 0, count: n * 3)
        for pass in 0..<(passes * 2) {
            let f: Float = pass % 2 == 0 ? 0.5 : -0.53
            for v in 0..<n {
                let s = Int(degree[v]), e = Int(degree[v + 1])
                if fixed[v] || e == s { delta[v * 3] = 0; delta[v * 3 + 1] = 0; delta[v * 3 + 2] = 0; continue }
                var sx: Float = 0, sy: Float = 0, sz: Float = 0
                for k in s..<e { let u = Int(adj[k]) * 3; sx += pos[u]; sy += pos[u + 1]; sz += pos[u + 2] }
                let inv = 1 / Float(e - s)
                delta[v * 3] = f * (sx * inv - pos[v * 3])
                delta[v * 3 + 1] = f * (sy * inv - pos[v * 3 + 1])
                delta[v * 3 + 2] = f * (sz * inv - pos[v * 3 + 2])
            }
            for i in 0..<(n * 3) { pos[i] += delta[i] }
        }
        m.positions = pos
        return (crease, corner)
    }
}
