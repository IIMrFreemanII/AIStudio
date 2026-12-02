import Foundation
import simd

public struct CleanupOptions: Sendable, Equatable {
    /// Weld distance as a fraction of the bounding-box diagonal (0 = exact positions only).
    public var weldTolerance: Float = 1e-6
    /// Components with less than this share of the total area are removed (the largest never is). 0 keeps all.
    public var minComponentArea: Double = 0.002
    public init() {}
}

public struct CleanupReport: Sendable, Codable, Equatable {
    public var inputVertices = 0, inputTriangles = 0
    public var weldedVertices = 0          // vertices merged away by the weld
    public var degenerateTriangles = 0     // repeated vertex or area below 1e-10 × diagonal²
    public var duplicateTriangles = 0      // same three vertices as an earlier triangle (any order)
    public var nonManifoldEdges = 0        // edges with more than two triangles, before the fix
    public var flippedTriangles = 0        // reversed to match their component's orientation
    public var splitVertices = 0           // extra copies made for vertices whose fan had several pieces
    /// Triangles removed because their edge still had three or more triangles after the fans were split (a fin joined
    /// to the surface through its other edges too).
    public var removedNonManifoldTriangles = 0
    public var components = 0              // after the fixes, before removal
    public var removedComponents = 0, removedTriangles = 0
    public var outwardFlippedComponents = 0   // components that enclosed negative volume and were reversed
    public var boundaryLoops = 0           // closed boundary loops in the result (holes and open borders)
    public var outputVertices = 0, outputTriangles = 0
    public var seconds = 0.0
    public init() {}
}

/// Turns a messy polygon mesh into a manifold, consistently oriented triangle mesh.
public enum MeshCleanup {
    public static func clean(_ mesh: PolyMesh, options: CleanupOptions = .init()) -> (mesh: TriMesh, report: CleanupReport) {
        let t0 = Date()
        var r = CleanupReport()
        r.inputVertices = mesh.vertexCount
        for f in 0..<mesh.faceCount { r.inputTriangles += max(0, mesh.faceSize(f) - 2) }

        // 1. weld, triangulate
        let diag = mesh.diagonal
        let welded = mesh.welded(tolerance: options.weldTolerance * diag)
        r.weldedVertices = max(0, mesh.vertexCount - welded.vertexCount)
        let positions = welded.positions
        let rawTris = welded.triangulated()

        // 2. degenerate and duplicate triangles
        let live = dropDegenerateAndDuplicates(rawTris, positions: positions, diagonal: diag, report: &r)

        // 3 + 4. non-manifold edges, orientation
        var tris = live
        orient(&tris, report: &r)
        var tm = TriMesh(positions: positions, tris: tris)

        // 6. non-manifold vertices
        r.splitVertices = splitFans(&tm)

        // 6b. Edges that still have three or more triangles by vertex id: drop the triangles on their unpaired side,
        // then split fans again (a removal can leave a vertex with two fans). A few rounds settle any real mesh.
        for _ in 0..<4 {
            let removed = removeUnpairedOnCrowdedEdges(&tm)
            if removed == 0 { break }
            r.removedNonManifoldTriangles += removed
            tm.buildAdjacency()
            r.splitVertices += splitFans(&tm)
        }

        // 7. components and floaters
        removeSmallComponents(&tm, options: options, report: &r)

        // 7b. outward orientation: reverse every component whose signed volume is negative
        r.outwardFlippedComponents = orientOutward(&tm)
        let out = tm.compacted()

        // 8. report
        r.boundaryLoops = countBoundaryLoops(out)
        r.outputVertices = out.vertexCount
        r.outputTriangles = out.liveTriangleCount
        r.seconds = Date().timeIntervalSince(t0)
        return (out, r)
    }

    // MARK: step 2

    private struct TriKey { var a: Int32, b: Int32, c: Int32, i: Int32 }

    private static func dropDegenerateAndDuplicates(_ tris: [Int32], positions: [Float], diagonal: Float,
                                                    report r: inout CleanupReport) -> [Int32] {
        let n = tris.count / 3
        let minArea2 = 1e-10 * Double(diagonal) * Double(diagonal)   // area threshold
        var keep = [Bool](repeating: true, count: n)
        var keys = [TriKey]()
        keys.reserveCapacity(n)
        positions.withUnsafeBufferPointer { p in
            tris.withUnsafeBufferPointer { t in
                for i in 0..<n {
                    let a = t[i * 3], b = t[i * 3 + 1], c = t[i * 3 + 2]
                    if a == b || b == c || a == c { keep[i] = false; r.degenerateTriangles += 1; continue }
                    let pa = SIMD3<Float>(p[Int(a) * 3], p[Int(a) * 3 + 1], p[Int(a) * 3 + 2])
                    let pb = SIMD3<Float>(p[Int(b) * 3], p[Int(b) * 3 + 1], p[Int(b) * 3 + 2])
                    let pc = SIMD3<Float>(p[Int(c) * 3], p[Int(c) * 3 + 1], p[Int(c) * 3 + 2])
                    let cr = cross(pb - pa, pc - pa)
                    let area = 0.5 * Double((cr * cr).sum().squareRoot())
                    if !(area >= minArea2) { keep[i] = false; r.degenerateTriangles += 1; continue }
                    let lo = min(a, min(b, c)), hi = max(a, max(b, c))
                    keys.append(TriKey(a: lo, b: a + b + c - lo - hi, c: hi, i: Int32(i)))
                }
            }
        }
        keys.sort {
            if $0.a != $1.a { return $0.a < $1.a }
            if $0.b != $1.b { return $0.b < $1.b }
            if $0.c != $1.c { return $0.c < $1.c }
            return $0.i < $1.i
        }
        if keys.count > 1 {
            for k in 1..<keys.count where keys[k].a == keys[k - 1].a && keys[k].b == keys[k - 1].b && keys[k].c == keys[k - 1].c {
                keep[Int(keys[k].i)] = false
                r.duplicateTriangles += 1
            }
        }
        var out = [Int32]()
        out.reserveCapacity(n * 3)
        for i in 0..<n where keep[i] {
            out.append(tris[i * 3]); out.append(tris[i * 3 + 1]); out.append(tris[i * 3 + 2])
        }
        return out
    }

    // MARK: steps 3 and 4

    /// Pairs triangles across edges, then flips triangles so every pair runs in opposite directions. Pairs that can't be
    /// made consistent (Möbius) are left unpaired by the adjacency build that follows.
    private static func orient(_ tris: inout [Int32], report r: inout CleanupReport) {
        let n = tris.count / 3
        if n == 0 { return }
        let he = TriMesh.sortedHalfEdges(tris)
        var mate = [Int32](repeating: -1, count: tris.count)

        @inline(__always) func goesUp(_ c: Int32) -> Bool {
            tris[Int(TriMesh.next(c))] < tris[Int(TriMesh.prev(c))]
        }
        var i = 0
        while i < he.count {
            var j = i + 1
            while j < he.count && he[j].key == he[i].key { j += 1 }
            let k = j - i
            if k == 2 {
                let a = he[i].corner, b = he[i + 1].corner
                mate[Int(a)] = b; mate[Int(b)] = a
            } else if k > 2 {
                r.nonManifoldEdges += 1
                var up: Int32 = -1, down: Int32 = -1
                for q in i..<j {
                    let c = he[q].corner
                    if goesUp(c) { if up < 0 { up = c } } else if down < 0 { down = c }
                }
                if up < 0 || down < 0 { up = he[i].corner; down = he[i + 1].corner }
                mate[Int(up)] = down; mate[Int(down)] = up
            }
            i = j
        }

        var seen = [Bool](repeating: false, count: n)
        var flip = [Bool](repeating: false, count: n)
        var queue = [Int32]()
        queue.reserveCapacity(n)
        for seed in 0..<n where !seen[seed] {
            seen[seed] = true
            queue.removeAll(keepingCapacity: true)
            queue.append(Int32(seed))
            var head = 0
            while head < queue.count {
                let t = Int(queue[head]); head += 1
                for e in 0..<3 {
                    let c = Int32(t * 3 + e)
                    let d = mate[Int(c)]
                    if d < 0 { continue }
                    let u = Int(d) / 3
                    if seen[u] { continue }   // an inconsistent visited neighbour stays unpaired after the flips
                    let same = tris[Int(TriMesh.next(c))] == tris[Int(TriMesh.next(d))]
                    // effective direction is same XOR flip[t] XOR flip[u]; we need it to be "opposite"
                    let want = same != flip[t]
                    seen[u] = true
                    flip[u] = want
                    if want { r.flippedTriangles += 1 }
                    queue.append(Int32(u))
                }
            }
        }
        for t in 0..<n where flip[t] { tris.swapAt(t * 3 + 1, t * 3 + 2) }
    }

    // MARK: step 6

    /// Gives every fan of a vertex after the first its own vertex copy. Returns the number of copies.
    private static func splitFans(_ tm: inout TriMesh) -> Int {
        let nv = tm.vertexCount, nc = tm.tris.count
        var start = [Int32](repeating: 0, count: nv + 1)
        for c in 0..<nc where tm.tris[c] >= 0 { start[Int(tm.tris[c]) + 1] += 1 }
        for v in 0..<nv { start[v + 1] += start[v] }
        var fill = start
        var cornersOf = [Int32](repeating: 0, count: Int(start[nv]))
        for c in 0..<nc where tm.tris[c] >= 0 {
            let v = Int(tm.tris[c])
            cornersOf[Int(fill[v])] = Int32(c); fill[v] += 1
        }
        var visited = [Bool](repeating: false, count: nc)
        var tris = tm.tris
        var positions = tm.positions
        let opp = tm.opposite
        @inline(__always) func swing(_ c: Int32) -> Int32 {
            let o = opp[Int(TriMesh.next(c))]; return o < 0 ? -1 : TriMesh.next(o)
        }
        @inline(__always) func unswing(_ c: Int32) -> Int32 {
            let o = opp[Int(TriMesh.prev(c))]; return o < 0 ? -1 : TriMesh.prev(o)
        }
        var splits = 0
        for v in 0..<nv {
            var fans = 0
            for idx in Int(start[v])..<Int(start[v + 1]) {
                let c = cornersOf[idx]
                if visited[Int(c)] { continue }
                var target = Int32(v)
                if fans > 0 {
                    target = Int32(positions.count / 3)
                    positions.append(positions[v * 3]); positions.append(positions[v * 3 + 1]); positions.append(positions[v * 3 + 2])
                    splits += 1
                }
                fans += 1
                visited[Int(c)] = true
                tris[Int(c)] = target
                var s = swing(c)
                while s >= 0 && !visited[Int(s)] { visited[Int(s)] = true; tris[Int(s)] = target; s = swing(s) }
                if s < 0 {
                    var u = unswing(c)
                    while u >= 0 && !visited[Int(u)] { visited[Int(u)] = true; tris[Int(u)] = target; u = unswing(u) }
                }
            }
        }
        if splits > 0 {
            tm.tris = tris
            tm.positions = positions
            tm.rebuildVertexCorner()
        }
        return splits
    }

    // MARK: step 6b

    /// Removes every triangle whose half-edge is unpaired on an edge used by three or more live triangles. Returns how many.
    private static func removeUnpairedOnCrowdedEdges(_ tm: inout TriMesh) -> Int {
        let he = TriMesh.sortedHalfEdges(tm.tris)
        var removed = 0
        var i = 0
        while i < he.count {
            var j = i + 1
            while j < he.count && he[j].key == he[i].key { j += 1 }
            if j - i > 2 {
                for k in i..<j {
                    let c = Int(he[k].corner)
                    guard tm.opposite[c] < 0 else { continue }
                    let t = c - c % 3
                    if tm.tris[t] >= 0 { tm.tris[t] = -1; tm.tris[t + 1] = -1; tm.tris[t + 2] = -1; removed += 1 }
                }
            }
            i = j
        }
        return removed
    }

    // MARK: step 7

    private static func removeSmallComponents(_ tm: inout TriMesh, options: CleanupOptions, report r: inout CleanupReport) {
        let nt = tm.triangleSlots
        var comp = [Int32](repeating: -1, count: nt)
        var areas = [Double]()
        var queue = [Int32]()
        queue.reserveCapacity(nt)
        for seed in 0..<nt where tm.tris[seed * 3] >= 0 && comp[seed] < 0 {
            let id = Int32(areas.count)
            var area = 0.0
            comp[seed] = id
            queue.removeAll(keepingCapacity: true)
            queue.append(Int32(seed))
            var head = 0
            while head < queue.count {
                let t = Int(queue[head]); head += 1
                let a = tm.position(tm.tris[t * 3]), b = tm.position(tm.tris[t * 3 + 1]), c = tm.position(tm.tris[t * 3 + 2])
                let cr = cross(b - a, c - a)
                area += 0.5 * Double((cr * cr).sum().squareRoot())
                for e in 0..<3 {
                    let o = tm.opposite[t * 3 + e]
                    if o < 0 { continue }
                    let u = Int(o) / 3
                    if comp[u] < 0 { comp[u] = id; queue.append(Int32(u)) }
                }
            }
            areas.append(area)
        }
        r.components = areas.count
        if areas.count < 2 || options.minComponentArea <= 0 { return }
        let total = areas.reduce(0, +)
        var largest = 0
        for i in 1..<areas.count where areas[i] > areas[largest] { largest = i }
        var drop = [Bool](repeating: false, count: areas.count)
        for i in 0..<areas.count where i != largest && areas[i] < options.minComponentArea * total {
            drop[i] = true
            r.removedComponents += 1
        }
        if r.removedComponents == 0 { return }
        for t in 0..<nt where comp[t] >= 0 && drop[Int(comp[t])] {
            tm.tris[t * 3] = -1; tm.tris[t * 3 + 1] = -1; tm.tris[t * 3 + 2] = -1
            r.removedTriangles += 1
        }
        // opposite entries of removed triangles are rebuilt by compacted()
    }

    // MARK: step 7b

    /// Reverses each component whose signed volume (sum of dot(a, cross(b, c)) / 6) is negative. Returns how many.
    private static func orientOutward(_ tm: inout TriMesh) -> Int {
        let nt = tm.triangleSlots
        var comp = [Int32](repeating: -1, count: nt)
        var volumes = [Double]()
        var queue = [Int32]()
        queue.reserveCapacity(nt)
        for seed in 0..<nt where tm.tris[seed * 3] >= 0 && comp[seed] < 0 {
            let id = Int32(volumes.count)
            var vol = 0.0
            comp[seed] = id
            queue.removeAll(keepingCapacity: true)
            queue.append(Int32(seed))
            var head = 0
            while head < queue.count {
                let t = Int(queue[head]); head += 1
                let a = tm.position(tm.tris[t * 3]), b = tm.position(tm.tris[t * 3 + 1]), c = tm.position(tm.tris[t * 3 + 2])
                let ad = SIMD3<Double>(a), bd = SIMD3<Double>(b), cd = SIMD3<Double>(c)
                let cr = SIMD3<Double>(bd.y * cd.z - bd.z * cd.y, bd.z * cd.x - bd.x * cd.z, bd.x * cd.y - bd.y * cd.x)
                vol += (ad * cr).sum() / 6
                for e in 0..<3 {
                    let o = tm.opposite[t * 3 + e]
                    if o < 0 { continue }
                    let u = Int(o) / 3
                    if comp[u] < 0 { comp[u] = id; queue.append(Int32(u)) }
                }
            }
            volumes.append(vol)
        }
        var neg = [Bool](repeating: false, count: volumes.count)
        var flipped = 0
        for i in 0..<volumes.count where volumes[i] < 0 { neg[i] = true; flipped += 1 }
        if flipped == 0 { return 0 }
        for t in 0..<nt where comp[t] >= 0 && neg[Int(comp[t])] { tm.tris.swapAt(t * 3 + 1, t * 3 + 2) }
        tm.buildAdjacency()
        return flipped
    }

    // MARK: step 8

    static func countBoundaryLoops(_ m: TriMesh) -> Int {
        var seen = [Bool](repeating: false, count: m.tris.count)
        var loops = 0
        for h in 0..<m.tris.count where m.tris[h] >= 0 && m.opposite[h] < 0 && !seen[h] {
            loops += 1
            var x = Int32(h)
            while !seen[Int(x)] {
                seen[Int(x)] = true
                // the boundary half-edge of corner x ends at tris[prev(x)]; the next one leaves that vertex
                let w = m.tris[Int(TriMesh.prev(x))]
                let c = m.vertexCorner[Int(w)]
                if c < 0 { break }
                x = TriMesh.prev(c)
                if m.opposite[Int(x)] >= 0 { break }
            }
        }
        return loops
    }
}
