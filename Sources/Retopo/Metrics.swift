import Foundation
import simd

public struct RetopoScore: Sendable, Codable, Equatable {
    public var faces = 0, quads = 0, triangles = 0, otherFaces = 0, vertices = 0
    /// Interior used vertices with valence other than 4.
    public var poles = 0
    /// poles / interior used vertices x 100.
    public var poleShare = 0.0
    public var boundaryEdges = 0, nonManifoldEdges = 0, folds = 0
    public var sliverPercent = 0.0
    /// 1st percentile over quads of each quad's minimum corner angle, degrees.
    public var minAngleP1 = 0.0
    /// Percent of the source bounding-box diagonal.
    public var meanError = 0.0, worstError = 0.0
    /// Result area / source area (fan-triangulated).
    public var areaRatio = 0.0
    /// Time the method took, filled by callers.
    public var seconds: Double?

    public init() {}
}

public struct ScoreOptions: Sendable, Equatable {
    public var samples = 60_000
    public var seed: UInt64 = 0
    public init() {}
}

@inline(__always)
private func edgeKey(_ a: Int32, _ b: Int32) -> UInt64 {
    UInt64(UInt32(min(a, b))) << 32 | UInt64(UInt32(max(a, b)))
}

/// Angle in degrees between two edge vectors leaving a corner; 0 when an edge is degenerate.
@inline(__always)
private func cornerAngle(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ la: Float, _ lb: Float) -> Float {
    let d = la * lb
    if d <= 0 { return 0 }
    return acos(max(-1, min(1, (a * b).sum() / d))) * 180 / .pi
}

public enum Metrics {
    public static func score(_ result: PolyMesh, source: PolyMesh, sourceIndex: SurfaceIndex? = nil,
                             options: ScoreOptions = .init()) -> RetopoScore {
        var s = RetopoScore()
        let nf = result.faceCount
        s.faces = nf
        let edges = EdgeTable(result)
        s.boundaryEdges = edges.boundaryEdges
        s.nonManifoldEdges = edges.nonManifoldEdges

        // used vertices
        var used = [Bool](repeating: false, count: result.vertexCount)
        for v in result.faceVerts { used[Int(v)] = true }
        var usedCount = 0, interior = 0, poles = 0
        for v in 0..<used.count where used[v] {
            usedCount += 1
            if !edges.boundaryVertex[v] {
                interior += 1
                if edges.valence[v] != 4 { poles += 1 }
            }
        }
        s.vertices = usedCount
        s.poles = poles
        s.poleShare = interior > 0 ? Double(poles) / Double(interior) * 100 : 0

        // per-face classification and quad quality
        var quadIndex = [Int32]()          // face ids of quads
        var minAngles = [Float]()
        var slivers = 0
        var quadNormals = [Float]()
        var sideKeys = [(key: UInt64, quad: Int32)]()
        result.positions.withUnsafeBufferPointer { P in
            @inline(__always) func pos(_ v: Int32) -> SIMD3<Float> {
                SIMD3(P[Int(v) * 3], P[Int(v) * 3 + 1], P[Int(v) * 3 + 2])
            }
            for f in 0..<nf {
                let st = Int(result.faceStart[f]), n = Int(result.faceStart[f + 1]) - st
                if n == 3 {
                    let a = result.faceVerts[st], b = result.faceVerts[st + 1], c = result.faceVerts[st + 2]
                    if a != b && b != c && a != c { s.triangles += 1 } else { s.otherFaces += 1 }
                } else if n == 4 {
                    let v0 = result.faceVerts[st], v1 = result.faceVerts[st + 1]
                    let v2 = result.faceVerts[st + 2], v3 = result.faceVerts[st + 3]
                    if v0 == v1 || v0 == v2 || v0 == v3 || v1 == v2 || v1 == v3 || v2 == v3 {
                        s.otherFaces += 1; continue
                    }
                    s.quads += 1
                    let q = Int32(quadIndex.count)
                    quadIndex.append(Int32(f))
                    let p0 = pos(v0), p1 = pos(v1), p2 = pos(v2), p3 = pos(v3)
                    let e0 = p1 - p0, e1 = p2 - p1, e2 = p3 - p2, e3 = p0 - p3
                    let l0 = (e0 * e0).sum().squareRoot(), l1 = (e1 * e1).sum().squareRoot()
                    let l2 = (e2 * e2).sum().squareRoot(), l3 = (e3 * e3).sum().squareRoot()
                    // corner angles: at vi between the edge to the previous and next vertex
                    let minA = min(min(cornerAngle(-e3, e0, l3, l0), cornerAngle(-e0, e1, l0, l1)),
                                   min(cornerAngle(-e1, e2, l1, l2), cornerAngle(-e2, e3, l2, l3)))
                    minAngles.append(minA)
                    let den = l1 + l3, num = l0 + l2
                    var aspect = Float.infinity
                    if den > 0 && num > 0 { let r = num / den; aspect = max(r, 1 / r) }
                    if minA < 35 || aspect > 3 { slivers += 1 }
                    var nrm = cross(p2 - p0, p3 - p1)
                    let nl = (nrm * nrm).sum().squareRoot()
                    nrm = nl > 0 ? nrm / nl : .zero
                    quadNormals.append(nrm.x); quadNormals.append(nrm.y); quadNormals.append(nrm.z)
                    sideKeys.append((edgeKey(v0, v1), q)); sideKeys.append((edgeKey(v1, v2), q))
                    sideKeys.append((edgeKey(v2, v3), q)); sideKeys.append((edgeKey(v3, v0), q))
                } else {
                    s.otherFaces += 1
                }
            }
        }
        s.sliverPercent = s.quads > 0 ? Double(slivers) / Double(s.quads) * 100 : 0
        if !minAngles.isEmpty {
            minAngles.sort()
            let pos = 0.01 * Double(minAngles.count - 1)
            let lo = Int(pos), hi = min(lo + 1, minAngles.count - 1)
            let fr = pos - Double(lo)
            s.minAngleP1 = Double(minAngles[lo]) * (1 - fr) + Double(minAngles[hi]) * fr
        }

        // folds: edges shared by exactly two quads whose normals oppose
        sideKeys.sort { $0.key < $1.key }
        var i = 0
        while i < sideKeys.count {
            var j = i + 1
            while j < sideKeys.count && sideKeys[j].key == sideKeys[i].key { j += 1 }
            if j - i == 2 {
                let a = Int(sideKeys[i].quad) * 3, b = Int(sideKeys[i + 1].quad) * 3
                let d = quadNormals[a] * quadNormals[b] + quadNormals[a + 1] * quadNormals[b + 1]
                    + quadNormals[a + 2] * quadNormals[b + 2]
                if d < -0.3 { s.folds += 1 }
            }
            i = j
        }

        // geometric error
        let srcTris = source.triangulated()
        let resTris = result.triangulated()
        let srcArea = Sampling.area(positions: source.positions, triangles: srcTris)
        let resArea = Sampling.area(positions: result.positions, triangles: resTris)
        s.areaRatio = srcArea > 0 ? resArea / srcArea : 0
        let diag = Double(max(source.diagonal, 1e-12))
        if resTris.isEmpty || srcTris.isEmpty {
            s.meanError = 100; s.worstError = 100
            return s
        }
        let srcIdx = sourceIndex ?? SurfaceIndex(positions: source.positions, triangles: srcTris)
        let resIdx = SurfaceIndex(positions: result.positions, triangles: resTris)
        let srcPts = Sampling.uniformPoints(positions: source.positions, triangles: srcTris,
                                            count: options.samples, seed: options.seed)
        let resPts = Sampling.uniformPoints(positions: result.positions, triangles: resTris,
                                            count: options.samples, seed: options.seed &+ 1)
        let dOut = resIdx.closestDistances(srcPts)
        let dIn = srcIdx.closestDistances(resPts)
        func stats(_ d: [Float]) -> (mean: Double, max: Double) {
            var sum = 0.0, mx: Float = 0
            for x in d { sum += Double(x); mx = max(mx, x) }
            return (d.isEmpty ? 0 : sum / Double(d.count), Double(mx))
        }
        let so = stats(dOut), si = stats(dIn)
        s.meanError = max(so.mean, si.mean) / diag * 100
        s.worstError = max(so.max, si.max) / diag * 100
        return s
    }
}
