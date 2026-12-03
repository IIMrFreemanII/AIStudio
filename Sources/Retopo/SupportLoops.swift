import Foundation
import simd

/// What `SupportLoops.insert` did (counts are summed over the passes, except `creaseEdges`, which is from pass 0).
public struct SupportLoopReport: Sendable, Codable, Equatable {
    public var creaseEdges = 0       // quad mesh edges found lying on creases
    public var creaseVertices = 0    // ends of crease edges
    public var cornerVertices = 0    // crease vertices all of whose edges are crease edges (box corners)
    public var newVertices = 0       // edge points, centres and grid crossings added
    public var gridFaces = 0         // faces re-tiled as a regular grid
    public var cornerFaces = 0       // faces re-tiled as a turn / L around a corner
    public var fanFaces = 0          // faces re-tiled as a fan around a centre
    public var seconds = 0.0
    public init() {}
}

/// Support (holding) edge loops beside creases of a finished quad mesh, made with per-face templates.
///
/// Every edge that leaves a crease vertex (and every edge at a box corner) gets a point at `width` from that vertex
/// (at most 40 % of the edge). Each face is then re-tiled from the points on its boundary: a grid when opposite edges
/// carry equal numbers of points, a 3-quad turn / L for two points on adjacent edges, and a fan around a centre
/// otherwise. The loops stay next to the creases and a face only ever changes next to a crease vertex.
public enum SupportLoops {
    /// Cuts `loops` support loops beside every crease edge, on both sides, at `width` (absolute distance from the
    /// crease side; on each cut edge clamped to 40 % of its length). `onCrease(p)` says whether a point lies on a crease
    /// (the caller passes a closure over its crease guide lines). Positions of new vertices are linear on their edges;
    /// the caller projects them onto the surface afterwards.
    ///
    /// With `loops` = 2 the crease edges are found again in the re-tiled mesh, so the second pass cuts the thin quads
    /// between the crease and loop 1: that loop lands at 40 % of `width` from the crease.
    public static func insert(_ mesh: inout PolyMesh, loops: Int, width: Float,
                              onCrease: (SIMD3<Float>) -> Bool) -> SupportLoopReport {
        var report = SupportLoopReport()
        let t0 = Date()
        var w = Work()
        for pass in 0..<max(0, loops) {
            let creases = w.prepare(mesh, onCrease: onCrease)
            if pass == 0 { report.creaseEdges = creases }
            report.creaseVertices += w.creaseVertexCount
            report.cornerVertices += w.cornerVertexCount
            if creases == 0 { break }
            report.newVertices += w.addEdgePoints(&mesh, width: width)
            w.retile(&mesh, report: &report)
        }
        report.seconds = Date().timeIntervalSince(t0)
        return report
    }

    // MARK: - scratch

    /// All scratch arrays, reused between passes and faces.
    struct Work {
        var edgeKeys = [UInt64]()          // sorted unique undirected edges: lo << 32 | hi
        var edgeCrease = [UInt8]()
        var ptLo = [Int32](), ptHi = [Int32]()   // new vertex near the lower / higher end, -1 for none
        var degree = [Int32](), creaseDegree = [Int32]()
        var creaseVertexCount = 0, cornerVertexCount = 0
        // one face's boundary: vertices, and for new points the end they were measured from (else -1)
        var bnd = [Int32](), bndQ = [Int32]()
        var edgePts = [Int32](repeating: 0, count: 8), cornerPos = [Int32](repeating: 0, count: 8)
        var grid = [Int32]()
        var outStart = [Int32](), outVerts = [Int32]()

        @inline(__always) static func key(_ a: Int32, _ b: Int32) -> UInt64 {
            let lo = UInt64(UInt32(bitPattern: min(a, b))), hi = UInt64(UInt32(bitPattern: max(a, b)))
            return lo << 32 | hi
        }

        @inline(__always) func edgeIndex(_ k: UInt64) -> Int {
            var lo = 0, hi = edgeKeys.count
            while lo < hi {
                let mid = (lo + hi) >> 1
                if edgeKeys[mid] < k { lo = mid + 1 } else { hi = mid }
            }
            return lo
        }

        /// Edge table, crease edges, degrees. Returns the number of crease edges.
        mutating func prepare(_ mesh: PolyMesh, onCrease: (SIMD3<Float>) -> Bool) -> Int {
            edgeKeys.removeAll(keepingCapacity: true)
            for f in 0..<mesh.faceCount {
                let s = Int(mesh.faceStart[f]), n = Int(mesh.faceStart[f + 1]) - s
                for k in 0..<n {
                    let a = mesh.faceVerts[s + k], b = mesh.faceVerts[s + (k + 1 == n ? 0 : k + 1)]
                    if a != b { edgeKeys.append(Work.key(a, b)) }
                }
            }
            edgeKeys.sort()
            var m = 0
            for i in 0..<edgeKeys.count where i == 0 || edgeKeys[i] != edgeKeys[i - 1] { edgeKeys[m] = edgeKeys[i]; m += 1 }
            edgeKeys.removeLast(edgeKeys.count - m)
            let vc = mesh.vertexCount
            degree.removeAll(keepingCapacity: true); degree.append(contentsOf: repeatElement(0, count: vc))
            creaseDegree.removeAll(keepingCapacity: true); creaseDegree.append(contentsOf: repeatElement(0, count: vc))
            edgeCrease.removeAll(keepingCapacity: true)
            var creases = 0
            for e in 0..<m {
                let lo = Int(edgeKeys[e] >> 32), hi = Int(edgeKeys[e] & 0xFFFF_FFFF)
                degree[lo] += 1; degree[hi] += 1
                let pa = mesh.position(lo), pb = mesh.position(hi)
                if onCrease(pa) && onCrease(pb) && onCrease((pa + pb) * 0.5) {
                    edgeCrease.append(1); creases += 1
                    creaseDegree[lo] += 1; creaseDegree[hi] += 1
                } else { edgeCrease.append(0) }
            }
            creaseVertexCount = 0; cornerVertexCount = 0
            for v in 0..<vc where creaseDegree[v] > 0 {
                creaseVertexCount += 1
                if creaseDegree[v] == degree[v] { cornerVertexCount += 1 }
            }
            return creases
        }

        /// One new vertex per edge slot that needs one. Returns how many.
        mutating func addEdgePoints(_ mesh: inout PolyMesh, width: Float) -> Int {
            let m = edgeKeys.count
            ptLo.removeAll(keepingCapacity: true); ptLo.append(contentsOf: repeatElement(-1, count: m))
            ptHi.removeAll(keepingCapacity: true); ptHi.append(contentsOf: repeatElement(-1, count: m))
            var added = 0
            for e in 0..<m {
                let lo = Int(edgeKeys[e] >> 32), hi = Int(edgeKeys[e] & 0xFFFF_FFFF)
                let isCrease = edgeCrease[e] != 0
                let atLo = (creaseDegree[lo] > 0 && !isCrease) || (creaseDegree[lo] > 0 && creaseDegree[lo] == degree[lo])
                let atHi = (creaseDegree[hi] > 0 && !isCrease) || (creaseDegree[hi] > 0 && creaseDegree[hi] == degree[hi])
                if !atLo && !atHi { continue }
                let a = mesh.position(lo), b = mesh.position(hi)
                let len = distance(a, b)
                let t: Float = len > 0 ? min(width / len, 0.4) : 0
                if atLo {
                    let p = a + t * (b - a)
                    ptLo[e] = Int32(mesh.vertexCount); added += 1
                    mesh.positions.append(p.x); mesh.positions.append(p.y); mesh.positions.append(p.z)
                }
                if atHi {
                    let p = b + t * (a - b)
                    ptHi[e] = Int32(mesh.vertexCount); added += 1
                    mesh.positions.append(p.x); mesh.positions.append(p.y); mesh.positions.append(p.z)
                }
            }
            return added
        }

        @inline(__always) static func pos(_ mesh: PolyMesh, _ v: Int32) -> SIMD3<Float> { mesh.position(Int(v)) }

        /// Midpoint of the closest points of segments p1-p2 and q1-q2.
        static func crossing(_ p1: SIMD3<Float>, _ p2: SIMD3<Float>, _ q1: SIMD3<Float>, _ q2: SIMD3<Float>) -> SIMD3<Float> {
            let d1 = p2 - p1, d2 = q2 - q1, r = p1 - q1
            let a = dot(d1, d1), e = dot(d2, d2), b = dot(d1, d2), c = dot(d1, r), f = dot(d2, r)
            let denom = a * e - b * b
            var s: Float = 0.5, t: Float = 0.5
            if denom > 1e-9 * a * e && a > 0 && e > 0 {
                s = min(max((b * f - c * e) / denom, 0), 1)
                t = min(max((a * f - b * c) / denom, 0), 1)
            }
            return ((p1 + s * d1) + (q1 + t * d2)) * 0.5
        }

        @inline(__always) mutating func newVertex(_ mesh: inout PolyMesh, _ p: SIMD3<Float>, _ report: inout SupportLoopReport) -> Int32 {
            let id = Int32(mesh.vertexCount)
            mesh.positions.append(p.x); mesh.positions.append(p.y); mesh.positions.append(p.z)
            report.newVertices += 1
            return id
        }

        @inline(__always) mutating func emit(_ a: Int32, _ b: Int32, _ c: Int32, _ d: Int32) {
            outVerts.append(a); outVerts.append(b); outVerts.append(c); outVerts.append(d)
            outStart.append(Int32(outVerts.count))
        }

        /// Re-tiles every face from the points on its boundary.
        mutating func retile(_ mesh: inout PolyMesh, report: inout SupportLoopReport) {
            outStart.removeAll(keepingCapacity: true); outVerts.removeAll(keepingCapacity: true)
            outStart.append(0)
            for f in 0..<mesh.faceCount {
                let s = Int(mesh.faceStart[f]), n = Int(mesh.faceStart[f + 1]) - s
                // boundary with the edge points in order
                bnd.removeAll(keepingCapacity: true); bndQ.removeAll(keepingCapacity: true)
                if edgePts.count < n { edgePts = [Int32](repeating: 0, count: n); cornerPos = edgePts }
                var total = 0
                for i in 0..<n {
                    let a = mesh.faceVerts[s + i], b = mesh.faceVerts[s + (i + 1 == n ? 0 : i + 1)]
                    cornerPos[i] = Int32(bnd.count)
                    bnd.append(a); bndQ.append(-1)
                    var cnt: Int32 = 0
                    if a != b {
                        let e = edgeIndex(Work.key(a, b))
                        let lo = Int32(min(a, b)), hi = Int32(max(a, b))
                        let first = a == lo ? ptLo[e] : ptHi[e], firstQ = a == lo ? lo : hi
                        let second = a == lo ? ptHi[e] : ptLo[e], secondQ = a == lo ? hi : lo
                        if first >= 0 { bnd.append(first); bndQ.append(firstQ); cnt += 1 }
                        if second >= 0 { bnd.append(second); bndQ.append(secondQ); cnt += 1 }
                    }
                    edgePts[i] = cnt
                    total += Int(cnt)
                }
                if total == 0 {
                    for i in s..<(s + n) { outVerts.append(mesh.faceVerts[i]) }
                    outStart.append(Int32(outVerts.count))
                    continue
                }
                if n == 4 {
                    if edgePts[0] == edgePts[2] && edgePts[1] == edgePts[3] {
                        tileGrid(&mesh, a: Int(edgePts[0]), b: Int(edgePts[1]), report: &report)
                        report.gridFaces += 1
                        continue
                    }
                    if total == 2, tileCorner(&mesh, report: &report) {
                        report.cornerFaces += 1
                        continue
                    }
                }
                tileFan(&mesh, report: &report)
                report.fanFaces += 1
            }
            swap(&mesh.faceStart, &outStart)
            swap(&mesh.faceVerts, &outVerts)
        }

        /// (a+1) x (b+1) quads of a quad with a points on edges 0 and 2 and b points on edges 1 and 3.
        mutating func tileGrid(_ mesh: inout PolyMesh, a A: Int, b B: Int, report: inout SupportLoopReport) {
            let W = A + 2, H = B + 2
            grid.removeAll(keepingCapacity: true); grid.append(contentsOf: repeatElement(-1, count: W * H))
            @inline(__always) func at(_ i: Int, _ j: Int) -> Int { j * W + i }
            let c0 = Int(cornerPos[0]), c1 = Int(cornerPos[1]), c2 = Int(cornerPos[2]), c3 = Int(cornerPos[3])
            grid[at(0, 0)] = bnd[c0]; grid[at(A + 1, 0)] = bnd[c1]
            grid[at(A + 1, B + 1)] = bnd[c2]; grid[at(0, B + 1)] = bnd[c3]
            for m in 0..<A {
                grid[at(m + 1, 0)] = bnd[c0 + 1 + m]            // edge 0, from corner 0
                grid[at(A - m, B + 1)] = bnd[c2 + 1 + m]        // edge 2, from corner 2
            }
            for m in 0..<B {
                grid[at(A + 1, m + 1)] = bnd[c1 + 1 + m]        // edge 1, from corner 1
                grid[at(0, B - m)] = bnd[c3 + 1 + m]            // edge 3, from corner 3
            }
            if A > 0 && B > 0 {
                for j in 1...B { for i in 1...A {
                    let p = Work.crossing(Work.pos(mesh, grid[at(i, 0)]), Work.pos(mesh, grid[at(i, B + 1)]),
                                          Work.pos(mesh, grid[at(0, j)]), Work.pos(mesh, grid[at(A + 1, j)]))
                    grid[at(i, j)] = newVertex(&mesh, p, &report)
                } }
            }
            for j in 0...B { for i in 0...A {
                emit(grid[at(i, j)], grid[at(i + 1, j)], grid[at(i + 1, j + 1)], grid[at(i, j + 1)])
            } }
        }

        /// Two points on adjacent edges: a turn around the shared corner, or an L around the opposite corner.
        /// False when the points do not fit the pattern (the caller then fans).
        mutating func tileCorner(_ mesh: inout PolyMesh, report: inout SupportLoopReport) -> Bool {
            var i = -1
            for k in 0..<4 where edgePts[k] == 1 && edgePts[(k + 1) & 3] == 1 { i = k; break }
            if i < 0 { return false }
            let j = (i + 1) & 3
            let p1 = bnd[Int(cornerPos[i]) + 1], q1 = bndQ[Int(cornerPos[i]) + 1]
            let p2 = bnd[Int(cornerPos[j]) + 1], q2 = bndQ[Int(cornerPos[j]) + 1]
            let S = bnd[Int(cornerPos[j])], O = bnd[Int(cornerPos[(i + 3) & 3])]
            // boundary has 6 entries; the start that puts both new points at even positions
            var start = -1
            var idx1 = -1, idx2 = -1
            for k in 0..<6 where bndQ[k] >= 0 { if idx1 < 0 { idx1 = k } else { idx2 = k } }
            for k in 0..<6 where (idx1 - k + 6) % 2 == 0 && (idx2 - k + 6) % 2 == 0 { start = k; break }
            if start < 0 { return false }
            let P1 = Work.pos(mesh, p1), P2 = Work.pos(mesh, p2)
            let m: SIMD3<Float>
            if q1 == S && q2 == S {
                let s = Work.pos(mesh, S)
                m = s + (P1 - s) + (P2 - s)
            } else {
                m = Work.pos(mesh, O) + (P1 - Work.pos(mesh, q1)) + (P2 - Work.pos(mesh, q2))
            }
            let mv = newVertex(&mesh, m, &report)
            let b0 = bnd[start], b1 = bnd[(start + 1) % 6], b2 = bnd[(start + 2) % 6]
            let b3 = bnd[(start + 3) % 6], b4 = bnd[(start + 4) % 6], b5 = bnd[(start + 5) % 6]
            emit(b0, b1, b2, mv); emit(b2, b3, b4, mv); emit(b4, b5, b0, mv)
            return true
        }

        /// Fan of quads around the boundary's centre, new points on the quads' corners where possible.
        mutating func tileFan(_ mesh: inout PolyMesh, report: inout SupportLoopReport) {
            let k = bnd.count
            var best = -1, bestStart = 0
            for st in 0..<k {
                var c = 0, i = 0
                while i < k { if bndQ[(st + i) % k] >= 0 { c += 1 }; i += 2 }
                if c > best { best = c; bestStart = st }
            }
            var sum = SIMD3<Float>(repeating: 0)
            for v in bnd { sum += Work.pos(mesh, v) }
            let mv = newVertex(&mesh, sum / Float(k), &report)
            var i = 0
            while i + 2 <= k {
                emit(bnd[(bestStart + i) % k], bnd[(bestStart + i + 1) % k], bnd[(bestStart + i + 2) % k], mv)
                i += 2
            }
            if i < k {
                outVerts.append(bnd[(bestStart + k - 1) % k]); outVerts.append(bnd[bestStart]); outVerts.append(mv)
                outStart.append(Int32(outVerts.count))
            }
        }
    }
}
