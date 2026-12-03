import Foundation
import Metal
import simd

// Texture bake: a low-poly quad mesh with a UV layout + a detailed textured source model -> split-vertex low-poly model with
// normals, glTF tangents and baked base colour / metallic-roughness / tangent-space normal maps.
//
// Streams (struct of arrays, Int32 handles): per texel `texTri` (low-poly triangle, -1 empty) + `texBary` (3 per texel);
// per covered texel (a compact list of texel indices) rays origin/direction, then the hit source triangle + (b1, b2).
// Rays run on Metal (Bake.metal, same rule as SurfaceIndex.rayHits) or on the CPU BVH; both give the same hits.

/// Swift twin of BakeRayParams in Bake.metal (16 bytes).
struct BakeRayParams {
    var count: UInt32
    var center: Float
    var tMax: Float
    var eps: Float
}

public enum Baker {
    // MARK: prepare

    /// `hardAngle` (degrees): split vertices (and their normals) across edges sharper than this; nil = smooth everywhere.
    public static func prepare(_ mesh: PolyMesh, layout: UVLayout, hardAngle: Float? = nil, triangles: Bool = false) -> BakedModel {
        let nf = mesh.faceCount, nc = mesh.faceVerts.count
        let smoothing = hardAngle.map { smoothingGroups(mesh, hardAngle: $0) }   // per corner: the group's root corner
        // Split: one new vertex per (chart, vertex) key, found by sorting the keys.
        var keys = [UInt64](repeating: 0, count: nc)
        for f in 0..<nf {
            let chart = UInt64(f < layout.chartOfFace.count ? max(0, layout.chartOfFace[f]) : 0)
            for i in Int(mesh.faceStart[f])..<Int(mesh.faceStart[f + 1]) {
                keys[i] = chart << 32 | UInt64(UInt32(mesh.faceVerts[i]))
            }
        }
        var order = [Int32](0..<Int32(nc))
        if let group = smoothing {
            order.sort {
                let a = Int($0), b = Int($1)
                return keys[a] != keys[b] ? keys[a] < keys[b] : group[a] < group[b]
            }
        } else {
            order.sort { keys[Int($0)] < keys[Int($1)] }
        }
        var cornerVertex = [Int32](repeating: 0, count: nc)
        var firstCorner = [Int32]()
        for (r, c) in order.enumerated() {
            if r == 0 || keys[Int(c)] != keys[Int(order[r - 1])]
                || (smoothing != nil && smoothing![Int(c)] != smoothing![Int(order[r - 1])]) { firstCorner.append(c) }
            cornerVertex[Int(c)] = Int32(firstCorner.count - 1)
        }
        let nv = firstCorner.count
        var pos = [Float](repeating: 0, count: nv * 3), uvs = [Float](repeating: 0, count: nv * 2)
        var origOf = [Int32](repeating: 0, count: nv)
        for v in 0..<nv {
            let c = Int(firstCorner[v]), o = Int(mesh.faceVerts[c])
            origOf[v] = Int32(o)
            pos[v * 3] = mesh.positions[o * 3]; pos[v * 3 + 1] = mesh.positions[o * 3 + 1]; pos[v * 3 + 2] = mesh.positions[o * 3 + 2]
            if c * 2 + 1 < layout.uvs.count { uvs[v * 2] = layout.uvs[c * 2]; uvs[v * 2 + 1] = layout.uvs[c * 2 + 1] }
        }

        // Normals: Newell (area-weighted) face vectors on the original vertices, then copied to the split vertices.
        // With hardAngle the sums are per smoothing group (indexed by the group's root corner) instead of per vertex.
        var acc = [Float](repeating: 0, count: (smoothing != nil ? nc : mesh.vertexCount) * 3)
        for f in 0..<nf {
            let s = Int(mesh.faceStart[f]), e = Int(mesh.faceStart[f + 1])
            if e - s < 3 { continue }
            var nrm = SIMD3<Float>.zero
            for i in s..<e {
                let a = mesh.position(Int(mesh.faceVerts[i])), b = mesh.position(Int(mesh.faceVerts[i + 1 == e ? s : i + 1]))
                nrm += SIMD3((a.y - b.y) * (a.z + b.z), (a.z - b.z) * (a.x + b.x), (a.x - b.x) * (a.y + b.y))
            }
            if !(nrm.x.isFinite && nrm.y.isFinite && nrm.z.isFinite) || (nrm * nrm).sum() < 1e-30 { continue }
            for i in s..<e {
                let v = (smoothing != nil ? Int(smoothing![i]) : Int(mesh.faceVerts[i])) * 3
                acc[v] += nrm.x; acc[v + 1] += nrm.y; acc[v + 2] += nrm.z
            }
        }
        var normals = [Float](repeating: 0, count: nv * 3)
        for v in 0..<nv {
            let o = (smoothing != nil ? Int(smoothing![Int(firstCorner[v])]) : Int(origOf[v])) * 3
            let a = SIMD3<Float>(acc[o], acc[o + 1], acc[o + 2])
            let l = (a * a).sum().squareRoot()
            let n = l > 1e-20 ? a / l : SIMD3<Float>(0, 1, 0)
            normals[v * 3] = n.x; normals[v * 3 + 1] = n.y; normals[v * 3 + 2] = n.z
        }

        // Triangles: quad pairs when every face is a quad, else a fan per face.
        var tris = [Int32]()
        var allQuads = nf > 0
        for f in 0..<nf where mesh.faceSize(f) != 4 { allQuads = false; break }
        if allQuads && triangles {
            // plain triangles: each quad along its shorter diagonal
            tris.reserveCapacity(nf * 6)
            for f in 0..<nf {
                let s = Int(mesh.faceStart[f])
                let a = cornerVertex[s], b = cornerVertex[s + 1], c = cornerVertex[s + 2], d = cornerVertex[s + 3]
                @inline(__always) func p(_ v: Int32) -> SIMD3<Float> { SIMD3(pos[Int(v) * 3], pos[Int(v) * 3 + 1], pos[Int(v) * 3 + 2]) }
                if distance(p(a), p(c)) <= distance(p(b), p(d)) { tris += [a, b, c, a, c, d] } else { tris += [b, c, d, b, d, a] }
            }
        } else if allQuads {
            tris.reserveCapacity(nf * 6)
            for f in 0..<nf {
                let s = Int(mesh.faceStart[f])
                let a = cornerVertex[s], b = cornerVertex[s + 1], c = cornerVertex[s + 2], d = cornerVertex[s + 3]
                tris += [a, b, c, a, c, d]
            }
        } else {
            for f in 0..<nf {
                let s = Int(mesh.faceStart[f]), e = Int(mesh.faceStart[f + 1])
                if e - s < 3 { continue }
                for i in (s + 1)..<(e - 1) { tris += [cornerVertex[s], cornerVertex[i], cornerVertex[i + 1]] }
            }
        }

        var model = BakedModel(positions: pos, normals: normals, tangents: [], uvs: uvs, triangles: tris, quadPairs: allQuads && !triangles)
        model.tangents = tangentFrames(positions: pos, normals: normals, uvs: uvs, triangles: tris)
        return model
    }

    /// Smoothing groups: per corner the lowest corner index of its group. Around each vertex, faces joined through edges
    /// whose dihedral angle (between unit Newell normals) is below `hardAngle` degrees share a group; degenerate faces
    /// join their neighbours. Directed edges are found by binary search in a sorted key table.
    static func smoothingGroups(_ mesh: PolyMesh, hardAngle: Float) -> [Int32] {
        let nf = mesh.faceCount, nc = mesh.faceVerts.count
        let cosLimit = cos(hardAngle * .pi / 180)
        var faceN = [SIMD3<Float>](repeating: .zero, count: nf)
        var cornerFace = [Int32](repeating: 0, count: nc)
        for f in 0..<nf {
            let s = Int(mesh.faceStart[f]), e = Int(mesh.faceStart[f + 1])
            for i in s..<e { cornerFace[i] = Int32(f) }
            if e - s < 3 { continue }
            var nrm = SIMD3<Float>.zero
            for i in s..<e {
                let a = mesh.position(Int(mesh.faceVerts[i])), b = mesh.position(Int(mesh.faceVerts[i + 1 == e ? s : i + 1]))
                nrm += SIMD3((a.y - b.y) * (a.z + b.z), (a.z - b.z) * (a.x + b.x), (a.x - b.x) * (a.y + b.y))
            }
            let l2 = (nrm * nrm).sum()
            if nrm.x.isFinite && nrm.y.isFinite && nrm.z.isFinite && l2 >= 1e-30 { faceN[f] = nrm / l2.squareRoot() }
        }
        // directed edge a→b (key a<<32|b) → its start corner, sorted
        var keys = [UInt64](repeating: 0, count: nc)
        var edgeOrder = [Int32](0..<Int32(nc))
        @inline(__always) func nextCorner(_ c: Int) -> Int {
            let f = Int(cornerFace[c])
            return c + 1 == Int(mesh.faceStart[f + 1]) ? Int(mesh.faceStart[f]) : c + 1
        }
        for c in 0..<nc {
            keys[c] = UInt64(UInt32(mesh.faceVerts[c])) << 32 | UInt64(UInt32(mesh.faceVerts[nextCorner(c)]))
        }
        edgeOrder.sort { keys[Int($0)] != keys[Int($1)] ? keys[Int($0)] < keys[Int($1)] : $0 < $1 }
        func find(_ k: UInt64) -> Int {
            var lo = 0, hi = nc
            while lo < hi { let m = (lo + hi) / 2; if keys[Int(edgeOrder[m])] < k { lo = m + 1 } else { hi = m } }
            return lo < nc && keys[Int(edgeOrder[lo])] == k ? Int(edgeOrder[lo]) : -1
        }
        // union-find over corners, the smaller index stays the root
        var parent = [Int32](0..<Int32(nc))
        func root(_ x: Int) -> Int {
            var r = x
            while Int(parent[r]) != r { r = Int(parent[r]) }
            var y = x
            while Int(parent[y]) != r { let n = Int(parent[y]); parent[y] = Int32(r); y = n }
            return r
        }
        for c in 0..<nc {
            let f = Int(cornerFace[c]), n = nextCorner(c)
            // the edge c→n has v = verts[c] at its start; across it, the neighbour's edge n→v starts at corner g
            let g = find(UInt64(UInt32(mesh.faceVerts[n])) << 32 | UInt64(UInt32(mesh.faceVerts[c])))
            guard g >= 0, Int(cornerFace[g]) != f else { continue }
            let nb = faceN[Int(cornerFace[g])], me = faceN[f]
            let joined = nb == .zero || me == .zero || (nb * me).sum() >= cosLimit
            if !joined { continue }
            // v's corner in the neighbour is the end of its edge g
            let a = root(c), b = root(nextCorner(g))
            if a != b { if a < b { parent[b] = Int32(a) } else { parent[a] = Int32(b) } }
            // the edge also joins the far end: n's corner in f with g's start corner
            let a2 = root(n), b2 = root(g)
            if a2 != b2 { if a2 < b2 { parent[b2] = Int32(a2) } else { parent[a2] = Int32(b2) } }
        }
        var out = [Int32](repeating: 0, count: nc)
        for c in 0..<nc { out[c] = Int32(root(c)) }
        return out
    }

    /// glTF tangents (xyz + handedness w, 4 per vertex): T = dP/du, bitangent = -dP/dv (v is down), area-weighted per
    /// vertex, Gram-Schmidt against the vertex normal; w = +1 when cross(N, T) agrees with the bitangent.
    static func tangentFrames(positions: [Float], normals: [Float], uvs: [Float], triangles: [Int32]) -> [Float] {
        let nv = positions.count / 3
        var tAcc = [Float](repeating: 0, count: nv * 3), bAcc = [Float](repeating: 0, count: nv * 3)
        for t in 0..<(triangles.count / 3) {
            let i0 = Int(triangles[t * 3]), i1 = Int(triangles[t * 3 + 1]), i2 = Int(triangles[t * 3 + 2])
            let p0 = SIMD3<Float>(positions[i0 * 3], positions[i0 * 3 + 1], positions[i0 * 3 + 2])
            let e1 = SIMD3<Float>(positions[i1 * 3], positions[i1 * 3 + 1], positions[i1 * 3 + 2]) - p0
            let e2 = SIMD3<Float>(positions[i2 * 3], positions[i2 * 3 + 1], positions[i2 * 3 + 2]) - p0
            let du1 = uvs[i1 * 2] - uvs[i0 * 2], dv1 = uvs[i1 * 2 + 1] - uvs[i0 * 2 + 1]
            let du2 = uvs[i2 * 2] - uvs[i0 * 2], dv2 = uvs[i2 * 2 + 1] - uvs[i0 * 2 + 1]
            let det = du1 * dv2 - du2 * dv1
            if abs(det) < 1e-20 { continue }
            let dPdu = (e1 * dv2 - e2 * dv1) / det
            let dPdv = (e2 * du1 - e1 * du2) / det
            let area = 0.5 * simd_length(simd_cross(e1, e2))
            let lt = simd_length(dPdu), lb = simd_length(dPdv)
            if lt < 1e-20 || lb < 1e-20 || !(area > 0) { continue }
            let tu = dPdu / lt * area, bu = -dPdv / lb * area
            for i in [i0, i1, i2] {
                tAcc[i * 3] += tu.x; tAcc[i * 3 + 1] += tu.y; tAcc[i * 3 + 2] += tu.z
                bAcc[i * 3] += bu.x; bAcc[i * 3 + 1] += bu.y; bAcc[i * 3 + 2] += bu.z
            }
        }
        var out = [Float](repeating: 0, count: nv * 4)
        for v in 0..<nv {
            let n = SIMD3<Float>(normals[v * 3], normals[v * 3 + 1], normals[v * 3 + 2])
            var t = SIMD3<Float>(tAcc[v * 3], tAcc[v * 3 + 1], tAcc[v * 3 + 2])
            t -= n * (n * t).sum()
            var w: Float = 1
            if (t * t).sum() > 1e-24 {
                t = simd_normalize(t)
                let bt = SIMD3<Float>(bAcc[v * 3], bAcc[v * 3 + 1], bAcc[v * 3 + 2])
                w = (simd_cross(n, t) * bt).sum() >= 0 ? 1 : -1
            } else {
                t = perpendicular(n)
            }
            out[v * 4] = t.x; out[v * 4 + 1] = t.y; out[v * 4 + 2] = t.z; out[v * 4 + 3] = w
        }
        return out
    }

    @inline(__always)
    static func perpendicular(_ n: SIMD3<Float>) -> SIMD3<Float> {
        let a = SIMD3<Float>(abs(n.x), abs(n.y), abs(n.z))
        let axis: SIMD3<Float> = a.x <= a.y && a.x <= a.z ? SIMD3(1, 0, 0) : (a.y <= a.z ? SIMD3(0, 1, 0) : SIMD3(0, 0, 1))
        let c = simd_cross(n, axis)
        let l = simd_length(c)
        return l > 1e-20 ? c / l : SIMD3(1, 0, 0)
    }

    // MARK: bake

    public static func bake(_ mesh: PolyMesh, layout: UVLayout, source: BakeSource,
                            options: BakeOptions = .init()) -> (model: BakedModel, report: BakeReport) {
        func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
        let t0 = now()
        var report = BakeReport()
        let S = max(1, options.size)
        report.size = S
        var model = prepare(mesh, layout: layout, hardAngle: options.hardAngle, triangles: options.triangles)

        // 1. rasterise the low-poly triangles in UV space
        let (texTri, texBary) = rasterize(model, size: S)
        var covered = [Int32]()
        for i in 0..<(S * S) where texTri[i] >= 0 { covered.append(Int32(i)) }
        let nCov = covered.count
        report.coveredTexels = nCov
        report.rasterSeconds = Double(now() - t0) * 1e-9

        // 2-3. rays
        let t1 = now()
        let srcTriCount = source.triangles.count / 3
        var hitTri = [Int32](repeating: -1, count: nCov), hitBary = [Float](repeating: 0, count: nCov * 2)
        if nCov > 0 && srcTriCount > 0 {
            // X and N per covered texel -> ray origin/direction
            var origins = [Float](repeating: 0, count: nCov * 3), dirs = [Float](repeating: 0, count: nCov * 3)
            var lo = SIMD3<Float>(repeating: .infinity), hi = SIMD3<Float>(repeating: -.infinity)
            for v in 0..<(source.positions.count / 3) {
                let p = SIMD3<Float>(source.positions[v * 3], source.positions[v * 3 + 1], source.positions[v * 3 + 2])
                lo = pointwiseMin(lo, p); hi = pointwiseMax(hi, p)
            }
            let diag = simd_length(hi - lo)
            let cage = max(options.cage ?? 0.02 * diag, 1e-9)
            for k in 0..<nCov {
                let (x, n, _) = lowPoint(model, texel: Int(covered[k]), tri: Int(texTri[Int(covered[k])]), bary: texBary)
                let o = x + n * cage
                origins[k * 3] = o.x; origins[k * 3 + 1] = o.y; origins[k * 3 + 2] = o.z
                dirs[k * 3] = -n.x; dirs[k * 3 + 1] = -n.y; dirs[k * 3 + 2] = -n.z
            }
            let tMax = 2 * cage, eps = tMax * 1e-5
            var gpuResult: (triangles: [Int32], bary: [Float])? = nil
            if options.useGPU {
                gpuResult = BakeGPU.trace(positions: source.positions, triangles: source.triangles, origins: origins,
                                          directions: dirs, center: cage, tMax: tMax, eps: eps)
            }
            report.gpu = gpuResult != nil
            let index = SurfaceIndex(positions: source.positions, triangles: source.triangles)
            let r = gpuResult ?? index.rayHits(origins: origins, directions: dirs, tMax: tMax, center: cage, eps: eps)
            hitTri = r.triangles; hitBary = r.bary
            var misses = [Int]()
            for k in 0..<nCov where hitTri[k] < 0 { misses.append(k) }
            report.rayHits = nCov - misses.count
            report.fallbacks = misses.count
            if !misses.isEmpty {
                var pts = [Float](repeating: 0, count: misses.count * 3)
                for (m, k) in misses.enumerated() {
                    let (x, _, _) = lowPoint(model, texel: Int(covered[k]), tri: Int(texTri[Int(covered[k])]), bary: texBary)
                    pts[m * 3] = x.x; pts[m * 3 + 1] = x.y; pts[m * 3 + 2] = x.z
                }
                let c = index.closest(pts)
                for (m, k) in misses.enumerated() where c.triangles[m] >= 0 {
                    let t = Int(c.triangles[m])
                    let a = vec3(source.positions, Int(source.triangles[t * 3])), b = vec3(source.positions, Int(source.triangles[t * 3 + 1]))
                    let cc = vec3(source.positions, Int(source.triangles[t * 3 + 2]))
                    let q = SIMD3<Float>(c.points[m * 3], c.points[m * 3 + 1], c.points[m * 3 + 2])
                    let (b1, b2) = barycentric(q, a, b, cc)
                    hitTri[k] = Int32(t); hitBary[k * 2] = b1; hitBary[k * 2 + 1] = b2
                }
            }
        } else {
            report.fallbacks = nCov
        }
        report.raySeconds = Double(now() - t1) * 1e-9

        // 4. shade
        let t2 = now()
        var base = [UInt8](repeating: 0, count: S * S * 4)
        var mr = [UInt8](repeating: 0, count: S * S * 3)
        var nm = [UInt8](repeating: 0, count: options.normalMap ? S * S * 3 : 0)
        if nCov > 0 {
            let inputs = ShadeInputs(source: source, model: model, wantNormals: options.normalMap)
            let hT = hitTri, hB = hitBary
            let chunks = (nCov + 4095) / 4096
            base.withUnsafeMutableBufferPointer { bp in
            mr.withUnsafeMutableBufferPointer { mp in
            nm.withUnsafeMutableBufferPointer { np in
                let bp = SendableMutPtr(bp.baseAddress!), mp = SendableMutPtr(mp.baseAddress!), np = SendableMutPtr(np.baseAddress)
                DispatchQueue.concurrentPerform(iterations: chunks) { ci in
                    for k in (ci * 4096)..<min(nCov, (ci + 1) * 4096) {
                        let texel = Int(covered[k])
                        inputs.shade(texel: texel, lowTri: Int(texTri[texel]), lowBary: texBary,
                                     srcTri: Int(hT[k]), b1: hB[k * 2], b2: hB[k * 2 + 1],
                                     base: bp.p! + texel * 4, mr: mp.p! + texel * 3, nm: np.p.map { $0 + texel * 3 })
                    }
                }
            }}}
        }
        report.shadeSeconds = Double(now() - t2) * 1e-9

        // 5. padding: nearest covered texel (8-neighbour BFS), then one gather per map
        let t3 = now()
        if nCov > 0 {
            var src = [Int32](repeating: -1, count: S * S)
            var queue = covered
            queue.reserveCapacity(S * S)
            for k in covered { src[Int(k)] = k }
            var head = 0
            while head < queue.count {
                let i = Int(queue[head]); head += 1
                let x = i % S, y = i / S, s = src[i]
                for dy in -1...1 {
                    let ny = y + dy
                    if ny < 0 || ny >= S { continue }
                    for dx in -1...1 {
                        let nx = x + dx
                        if nx < 0 || nx >= S { continue }
                        let j = ny * S + nx
                        if src[j] < 0 { src[j] = s; queue.append(Int32(j)) }
                    }
                }
            }
            for i in 0..<(S * S) {
                let s = Int(src[i])
                if s == i || s < 0 { continue }
                for c in 0..<4 { base[i * 4 + c] = base[s * 4 + c] }
                for c in 0..<3 { mr[i * 3 + c] = mr[s * 3 + c] }
                if options.normalMap { for c in 0..<3 { nm[i * 3 + c] = nm[s * 3 + c] } }
            }
        } else {
            let f = ShadeInputs.factorTexel(source)
            for i in 0..<(S * S) {
                for c in 0..<4 { base[i * 4 + c] = f.base[c] }
                for c in 0..<3 { mr[i * 3 + c] = f.mr[c] }
                if options.normalMap { nm[i * 3] = 128; nm[i * 3 + 1] = 128; nm[i * 3 + 2] = 255 }
            }
        }
        report.padSeconds = Double(now() - t3) * 1e-9

        model.baseColor = TextureImage(width: S, height: S, channels: 4, pixels: base)
        model.metallicRoughness = TextureImage(width: S, height: S, channels: 3, pixels: mr)
        model.normalMap = options.normalMap ? TextureImage(width: S, height: S, channels: 3, pixels: nm) : nil
        report.seconds = Double(now() - t0) * 1e-9
        return (model, report)
    }

    @inline(__always)
    static func vec3(_ a: [Float], _ i: Int) -> SIMD3<Float> { SIMD3(a[i * 3], a[i * 3 + 1], a[i * 3 + 2]) }

    /// Barycentrics (b1, b2) of q (assumed on the plane) in triangle abc.
    static func barycentric(_ q: SIMD3<Float>, _ a: SIMD3<Float>, _ b: SIMD3<Float>, _ c: SIMD3<Float>) -> (Float, Float) {
        let v0 = b - a, v1 = c - a, v2 = q - a
        let d00 = (v0 * v0).sum(), d01 = (v0 * v1).sum(), d11 = (v1 * v1).sum()
        let d20 = (v2 * v0).sum(), d21 = (v2 * v1).sum()
        let den = d00 * d11 - d01 * d01
        if abs(den) < 1e-30 { return (0, 0) }
        let u = (d11 * d20 - d01 * d21) / den, v = (d00 * d21 - d01 * d20) / den
        return (min(max(u, 0), 1), min(max(v, 0), 1))
    }

    /// Surface point, interpolated unit normal and the three barycentrics of a covered texel on the low-poly model.
    @inline(__always)
    static func lowPoint(_ m: BakedModel, texel: Int, tri: Int, bary: [Float]) -> (SIMD3<Float>, SIMD3<Float>, SIMD3<Float>) {
        let w = SIMD3<Float>(bary[texel * 3], bary[texel * 3 + 1], bary[texel * 3 + 2])
        let i0 = Int(m.triangles[tri * 3]), i1 = Int(m.triangles[tri * 3 + 1]), i2 = Int(m.triangles[tri * 3 + 2])
        let x = vec3(m.positions, i0) * w.x + vec3(m.positions, i1) * w.y + vec3(m.positions, i2) * w.z
        var n = vec3(m.normals, i0) * w.x + vec3(m.normals, i1) * w.y + vec3(m.normals, i2) * w.z
        let l = simd_length(n)
        n = l > 1e-20 ? n / l : SIMD3(0, 1, 0)
        return (x, n, w)
    }

    // MARK: rasterisation

    /// texTri (low-poly triangle per texel, -1 empty) and texBary (3 per texel). Rows are processed in bands in parallel;
    /// each band rasterises the triangles overlapping it in triangle order (last writer wins).
    static func rasterize(_ m: BakedModel, size S: Int) -> (texTri: [Int32], texBary: [Float]) {
        var texTri = [Int32](repeating: -1, count: S * S)
        var texBary = [Float](repeating: 0, count: S * S * 3)
        let nt = m.triangles.count / 3
        if nt == 0 { return (texTri, texBary) }
        let bandRows = 16
        let bands = (S + bandRows - 1) / bandRows
        // per-triangle texel bounding box (rows), counting sort into per-band lists
        var rowLo = [Int32](repeating: 0, count: nt), rowHi = [Int32](repeating: -1, count: nt)
        var bandStart = [Int32](repeating: 0, count: bands + 1)
        let fs = Float(S)
        for t in 0..<nt {
            var mn = Float.infinity, mx = -Float.infinity
            for c in 0..<3 {
                let y = m.uvs[Int(m.triangles[t * 3 + c]) * 2 + 1] * fs
                mn = min(mn, y); mx = max(mx, y)
            }
            guard mn.isFinite && mx.isFinite else { continue }
            let y0 = max(0, Int((mn - 0.5).rounded(.down)) - 1), y1 = min(S - 1, Int((mx - 0.5).rounded(.up)) + 1)
            if y1 < y0 { continue }
            rowLo[t] = Int32(y0); rowHi[t] = Int32(y1)
            for b in (y0 / bandRows)...(y1 / bandRows) { bandStart[b + 1] += 1 }
        }
        for b in 0..<bands { bandStart[b + 1] += bandStart[b] }
        var fill = Array(bandStart[0..<bands])
        var bandTris = [Int32](repeating: 0, count: Int(bandStart[bands]))
        for t in 0..<nt where rowHi[t] >= rowLo[t] {
            for b in (Int(rowLo[t]) / bandRows)...(Int(rowHi[t]) / bandRows) {
                bandTris[Int(fill[b])] = Int32(t); fill[b] += 1
            }
        }
        texTri.withUnsafeMutableBufferPointer { tp in
        texBary.withUnsafeMutableBufferPointer { bp in
            let tp = SendableMutPtr(tp.baseAddress!), bp = SendableMutPtr(bp.baseAddress!)
            DispatchQueue.concurrentPerform(iterations: bands) { b in
                let y0 = b * bandRows, y1 = min(S, y0 + bandRows)
                for li in Int(bandStart[b])..<Int(bandStart[b + 1]) {
                    let t = Int(bandTris[li])
                    let i0 = Int(m.triangles[t * 3]), i1 = Int(m.triangles[t * 3 + 1]), i2 = Int(m.triangles[t * 3 + 2])
                    let ax = m.uvs[i0 * 2] * fs, ay = m.uvs[i0 * 2 + 1] * fs
                    let bx = m.uvs[i1 * 2] * fs, by = m.uvs[i1 * 2 + 1] * fs
                    let cx = m.uvs[i2 * 2] * fs, cy = m.uvs[i2 * 2 + 1] * fs
                    let den = (by - cy) * (ax - cx) + (cx - bx) * (ay - cy)
                    if abs(den) < 1e-12 || !den.isFinite { continue }
                    let inv = 1 / den
                    let xlo = max(0, Int((min(ax, bx, cx) - 0.5).rounded(.down)) - 1)
                    let xhi = min(S - 1, Int((max(ax, bx, cx) - 0.5).rounded(.up)) + 1)
                    if xhi < xlo { continue }
                    for y in max(y0, Int(rowLo[t]))..<min(y1, Int(rowHi[t]) + 1) {
                        let py = Float(y) + 0.5
                        for x in xlo...xhi {
                            let px = Float(x) + 0.5
                            let w0 = ((by - cy) * (px - cx) + (cx - bx) * (py - cy)) * inv
                            let w1 = ((cy - ay) * (px - cx) + (ax - cx) * (py - cy)) * inv
                            let w2 = 1 - w0 - w1
                            if w0 < -1e-4 || w1 < -1e-4 || w2 < -1e-4 { continue }
                            let i = y * S + x
                            tp.p![i] = Int32(t)
                            bp.p![i * 3] = w0; bp.p![i * 3 + 1] = w1; bp.p![i * 3 + 2] = w2
                        }
                    }
                }
            }
        }}
        return (texTri, texBary)
    }
}

// MARK: shading

/// Everything the per-texel shading reads (value type, shared read-only by the worker threads).
struct ShadeInputs {
    let source: BakeSource
    let model: BakedModel
    let wantNormals: Bool
    let hasUV: Bool
    let srcNormals: [Float]      // 3 per source vertex (empty when normals are not wanted)
    let srcTangents: [Float]     // 4 per source vertex (empty unless the source has a normal map)

    init(source: BakeSource, model: BakedModel, wantNormals: Bool) {
        self.source = source; self.model = model; self.wantNormals = wantNormals
        let nv = source.positions.count / 3
        hasUV = source.uvs.count == nv * 2 && nv > 0
        var normals = [Float]()
        if wantNormals { normals = source.normals.count == nv * 3 ? source.normals : Self.smoothNormals(source) }
        srcNormals = normals
        if wantNormals, hasUV, source.normalMap != nil {
            srcTangents = source.tangents.count == nv * 4 ? source.tangents
                : Baker.tangentFrames(positions: source.positions, normals: normals, uvs: source.uvs, triangles: source.triangles)
        } else { srcTangents = [] }
    }

    /// Area-weighted vertex normals over source vertices that share an exact position (found by sorting).
    static func smoothNormals(_ s: BakeSource) -> [Float] {
        let nv = s.positions.count / 3
        var key = [UInt32](repeating: 0, count: nv * 3)
        for i in 0..<(nv * 3) { key[i] = (s.positions[i] + 0).bitPattern }
        var order = [Int32](0..<Int32(nv))
        order.sort { a, b in
            let a = Int(a) * 3, b = Int(b) * 3
            if key[a] != key[b] { return key[a] < key[b] }
            if key[a + 1] != key[b + 1] { return key[a + 1] < key[b + 1] }
            return key[a + 2] < key[b + 2]
        }
        var group = [Int32](repeating: 0, count: nv)
        var g: Int32 = -1
        for (r, v) in order.enumerated() {
            let v3 = Int(v) * 3
            if r == 0 { g += 1 } else {
                let p3 = Int(order[r - 1]) * 3
                if key[v3] != key[p3] || key[v3 + 1] != key[p3 + 1] || key[v3 + 2] != key[p3 + 2] { g += 1 }
            }
            group[Int(v)] = g
        }
        var acc = [Float](repeating: 0, count: (Int(g) + 1) * 3)
        for t in 0..<(s.triangles.count / 3) {
            let i0 = Int(s.triangles[t * 3]), i1 = Int(s.triangles[t * 3 + 1]), i2 = Int(s.triangles[t * 3 + 2])
            let p0 = Baker.vec3(s.positions, i0)
            let n = simd_cross(Baker.vec3(s.positions, i1) - p0, Baker.vec3(s.positions, i2) - p0)
            if !(n.x.isFinite && n.y.isFinite && n.z.isFinite) { continue }
            for i in [i0, i1, i2] {
                let o = Int(group[i]) * 3
                acc[o] += n.x; acc[o + 1] += n.y; acc[o + 2] += n.z
            }
        }
        var out = [Float](repeating: 0, count: nv * 3)
        for v in 0..<nv {
            let o = Int(group[v]) * 3
            let a = SIMD3<Float>(acc[o], acc[o + 1], acc[o + 2])
            let l = simd_length(a)
            let n = l > 1e-20 ? a / l : SIMD3<Float>(0, 1, 0)
            out[v * 3] = n.x; out[v * 3 + 1] = n.y; out[v * 3 + 2] = n.z
        }
        return out
    }

    @inline(__always)
    static func byte(_ v: Float) -> UInt8 { UInt8(min(max(v.rounded(), 0), 255)) }

    /// Texel values from the material factors alone.
    static func factorTexel(_ s: BakeSource) -> (base: [UInt8], mr: [UInt8]) {
        let f = s.baseColorFactor
        return ([byte(255 * f.x), byte(255 * f.y), byte(255 * f.z), 255],
                [255, byte(255 * s.roughnessFactor), byte(255 * s.metallicFactor)])
    }

    /// Bilinear sample (texel centres at (i + 0.5) / size, clamp to edge) -> (r, g, b, a) in 0...255.
    @inline(__always)
    static func sample(_ img: TextureImage, _ u: Float, _ v: Float) -> SIMD4<Float> {
        let W = img.width, H = img.height, ch = img.channels
        let fx = u * Float(W) - 0.5, fy = v * Float(H) - 0.5
        let x0f = fx.rounded(.down), y0f = fy.rounded(.down)
        let tx = fx - x0f, ty = fy - y0f
        let x0 = min(max(Int(x0f), 0), W - 1), x1 = min(max(Int(x0f) + 1, 0), W - 1)
        let y0 = min(max(Int(y0f), 0), H - 1), y1 = min(max(Int(y0f) + 1, 0), H - 1)
        @inline(__always) func texel(_ x: Int, _ y: Int) -> SIMD4<Float> {
            let o = (y * W + x) * ch
            switch ch {
            case 1: let g = Float(img.pixels[o]); return SIMD4(g, g, g, 255)
            case 2: let g = Float(img.pixels[o]); return SIMD4(g, g, g, Float(img.pixels[o + 1]))
            case 3: return SIMD4(Float(img.pixels[o]), Float(img.pixels[o + 1]), Float(img.pixels[o + 2]), 255)
            default: return SIMD4(Float(img.pixels[o]), Float(img.pixels[o + 1]), Float(img.pixels[o + 2]), Float(img.pixels[o + 3]))
            }
        }
        let top = texel(x0, y0) * (1 - tx) + texel(x1, y0) * tx
        let bot = texel(x0, y1) * (1 - tx) + texel(x1, y1) * tx
        return top * (1 - ty) + bot * ty
    }

    /// Shades one covered texel: source attributes at (srcTri, b1, b2), encoded in the low-poly frame at the texel.
    func shade(texel: Int, lowTri: Int, lowBary: [Float], srcTri: Int, b1: Float, b2: Float,
               base: UnsafeMutablePointer<UInt8>, mr: UnsafeMutablePointer<UInt8>, nm: UnsafeMutablePointer<UInt8>?) {
        let f = source.baseColorFactor
        if srcTri < 0 {
            let ft = Self.factorTexel(source)
            for c in 0..<4 { base[c] = ft.base[c] }
            for c in 0..<3 { mr[c] = ft.mr[c] }
            nm?[0] = 128; nm?[1] = 128; nm?[2] = 255
            return
        }
        let b0 = 1 - b1 - b2
        let i0 = Int(source.triangles[srcTri * 3]), i1 = Int(source.triangles[srcTri * 3 + 1]), i2 = Int(source.triangles[srcTri * 3 + 2])
        var u: Float = 0, v: Float = 0
        if hasUV {
            u = b0 * source.uvs[i0 * 2] + b1 * source.uvs[i1 * 2] + b2 * source.uvs[i2 * 2]
            v = b0 * source.uvs[i0 * 2 + 1] + b1 * source.uvs[i1 * 2 + 1] + b2 * source.uvs[i2 * 2 + 1]
        }
        var col = SIMD4<Float>(255, 255, 255, 255)
        if hasUV, let img = source.baseColor { col = Self.sample(img, u, v) }
        base[0] = Self.byte(col.x * f.x); base[1] = Self.byte(col.y * f.y); base[2] = Self.byte(col.z * f.z); base[3] = 255
        var m = SIMD4<Float>(255, 255, 255, 255)
        if hasUV, let img = source.metallicRoughness { m = Self.sample(img, u, v) }
        mr[0] = 255; mr[1] = Self.byte(m.y * source.roughnessFactor); mr[2] = Self.byte(m.z * source.metallicFactor)

        guard let nm else { return }
        // source shading normal (+ optional normal map)
        var n = Baker.vec3(srcNormals, i0) * b0 + Baker.vec3(srcNormals, i1) * b1 + Baker.vec3(srcNormals, i2) * b2
        var l = simd_length(n)
        n = l > 1e-20 ? n / l : SIMD3(0, 1, 0)
        if hasUV, let img = source.normalMap, !srcTangents.isEmpty {
            let t4 = SIMD4<Float>(srcTangents[i0 * 4], srcTangents[i0 * 4 + 1], srcTangents[i0 * 4 + 2], srcTangents[i0 * 4 + 3]) * b0
                + SIMD4<Float>(srcTangents[i1 * 4], srcTangents[i1 * 4 + 1], srcTangents[i1 * 4 + 2], srcTangents[i1 * 4 + 3]) * b1
                + SIMD4<Float>(srcTangents[i2 * 4], srcTangents[i2 * 4 + 1], srcTangents[i2 * 4 + 2], srcTangents[i2 * 4 + 3]) * b2
            var t = SIMD3<Float>(t4.x, t4.y, t4.z)
            t -= n * (n * t).sum()
            l = simd_length(t)
            t = l > 1e-12 ? t / l : Baker.perpendicular(n)
            let bt = simd_cross(n, t) * (t4.w >= 0 ? 1 : -1)
            let s = Self.sample(img, u, v)
            let k = source.normalScale
            let x = (2 * s.x / 255 - 1) * k, y = (2 * s.y / 255 - 1) * k, z = 2 * s.z / 255 - 1
            let p = t * x + bt * y + n * z
            l = simd_length(p)
            if l > 1e-12 { n = p / l }
        }
        // encode in the low-poly frame at the texel
        let w = SIMD3<Float>(lowBary[texel * 3], lowBary[texel * 3 + 1], lowBary[texel * 3 + 2])
        let j0 = Int(model.triangles[lowTri * 3]), j1 = Int(model.triangles[lowTri * 3 + 1]), j2 = Int(model.triangles[lowTri * 3 + 2])
        var ng = Baker.vec3(model.normals, j0) * w.x + Baker.vec3(model.normals, j1) * w.y + Baker.vec3(model.normals, j2) * w.z
        l = simd_length(ng)
        ng = l > 1e-20 ? ng / l : SIMD3(0, 1, 0)
        let T4 = SIMD4<Float>(model.tangents[j0 * 4], model.tangents[j0 * 4 + 1], model.tangents[j0 * 4 + 2], model.tangents[j0 * 4 + 3]) * w.x
            + SIMD4<Float>(model.tangents[j1 * 4], model.tangents[j1 * 4 + 1], model.tangents[j1 * 4 + 2], model.tangents[j1 * 4 + 3]) * w.y
            + SIMD4<Float>(model.tangents[j2 * 4], model.tangents[j2 * 4 + 1], model.tangents[j2 * 4 + 2], model.tangents[j2 * 4 + 3]) * w.z
        var T = SIMD3<Float>(T4.x, T4.y, T4.z)
        T -= ng * (ng * T).sum()
        l = simd_length(T)
        T = l > 1e-12 ? T / l : Baker.perpendicular(ng)
        let B = simd_cross(ng, T) * (T4.w >= 0 ? 1 : -1)
        nm[0] = Self.byte(((n * T).sum() * 0.5 + 0.5) * 255)
        nm[1] = Self.byte(((n * B).sum() * 0.5 + 0.5) * 255)
        nm[2] = Self.byte(((n * ng).sum() * 0.5 + 0.5) * 255)
    }
}

// MARK: Metal ray tracing

private final class BakeGPUContext {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let pipeline: MTLComputePipelineState
    let lock = NSLock()

    static let shared: BakeGPUContext? = try? BakeGPUContext()

    struct Missing: Error {}

    init() throws {
        guard let d = MTLCreateSystemDefaultDevice(), d.supportsRaytracing, let q = d.makeCommandQueue() else { throw Missing() }
        let lib = try d.makeDefaultLibrary(bundle: .module)
        guard let fn = lib.makeFunction(name: "bake_rays") else { throw Missing() }
        device = d; queue = q
        pipeline = try d.makeComputePipelineState(function: fn)
    }
}

enum BakeGPU {
    static var available: Bool { BakeGPUContext.shared != nil }

    /// Same result as SurfaceIndex.rayHits, traced on the GPU in one command buffer (acceleration structure build + trace).
    /// nil when Metal ray tracing is unavailable or anything fails (the caller falls back to the CPU).
    static func trace(positions: [Float], triangles: [Int32], origins: [Float], directions: [Float],
                      center: Float, tMax: Float, eps: Float) -> (triangles: [Int32], bary: [Float])? {
        guard let ctx = BakeGPUContext.shared else { return nil }
        let n = origins.count / 3, nt = triangles.count / 3
        guard n > 0, nt > 0, !positions.isEmpty, n < Int(UInt32.max) else { return nil }
        ctx.lock.lock()
        defer { ctx.lock.unlock() }

        // source triangle normals (unnormalised, CCW corners) for the front-facing rule
        var triNormals = [Float](repeating: 0, count: nt * 3)
        for t in 0..<nt {
            let p0 = Baker.vec3(positions, Int(triangles[t * 3]))
            let c = simd_cross(Baker.vec3(positions, Int(triangles[t * 3 + 1])) - p0, Baker.vec3(positions, Int(triangles[t * 3 + 2])) - p0)
            triNormals[t * 3] = c.x; triNormals[t * 3 + 1] = c.y; triNormals[t * 3 + 2] = c.z
        }
        func buf<T>(_ a: [T]) -> MTLBuffer? {
            a.withUnsafeBytes { ctx.device.makeBuffer(bytes: $0.baseAddress!, length: max($0.count, 4), options: .storageModeShared) }
        }
        guard let bPos = buf(positions), let bIdx = buf(triangles), let bO = buf(origins), let bD = buf(directions),
              let bN = buf(triNormals),
              let bTri = ctx.device.makeBuffer(length: n * 4, options: .storageModeShared),
              let bBary = ctx.device.makeBuffer(length: n * 8, options: .storageModeShared) else { return nil }

        let geo = MTLAccelerationStructureTriangleGeometryDescriptor()
        geo.vertexBuffer = bPos; geo.vertexStride = 12; geo.vertexFormat = .float3
        geo.indexBuffer = bIdx; geo.indexType = .uint32
        geo.triangleCount = nt
        geo.opaque = true
        let desc = MTLPrimitiveAccelerationStructureDescriptor()
        desc.geometryDescriptors = [geo]
        let sizes = ctx.device.accelerationStructureSizes(descriptor: desc)
        guard let accel = ctx.device.makeAccelerationStructure(size: sizes.accelerationStructureSize),
              let scratch = ctx.device.makeBuffer(length: max(sizes.buildScratchBufferSize, 4), options: .storageModePrivate),
              let cb = ctx.queue.makeCommandBuffer(), let ae = cb.makeAccelerationStructureCommandEncoder() else { return nil }
        ae.build(accelerationStructure: accel, descriptor: desc, scratchBuffer: scratch, scratchBufferOffset: 0)
        ae.endEncoding()
        guard let enc = cb.makeComputeCommandEncoder() else { return nil }
        enc.setComputePipelineState(ctx.pipeline)
        var p = BakeRayParams(count: UInt32(n), center: center, tMax: tMax, eps: eps)
        enc.setBytes(&p, length: MemoryLayout<BakeRayParams>.stride, index: 0)
        enc.setBuffer(bO, offset: 0, index: 1)
        enc.setBuffer(bD, offset: 0, index: 2)
        enc.setBuffer(bN, offset: 0, index: 3)
        enc.setBuffer(bTri, offset: 0, index: 4)
        enc.setBuffer(bBary, offset: 0, index: 5)
        enc.setAccelerationStructure(accel, bufferIndex: 6)
        enc.useResource(accel, usage: .read)
        let tg = min(ctx.pipeline.maxTotalThreadsPerThreadgroup, 64)
        enc.dispatchThreads(MTLSize(width: n, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: tg, height: 1, depth: 1))
        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        guard cb.status == .completed else { return nil }
        let tri = Array(UnsafeBufferPointer(start: bTri.contents().assumingMemoryBound(to: Int32.self), count: n))
        let bary = Array(UnsafeBufferPointer(start: bBary.contents().assumingMemoryBound(to: Float.self), count: n * 2))
        return (tri, bary)
    }
}
