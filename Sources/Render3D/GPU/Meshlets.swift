import simd

/// One meshlet's GPU row. Mirrored by `MeshletGPU` in Shaders/PBR.metal. 48 bytes.
struct MeshletGPU {
    var sphere: SIMD4<Float>    // bounding sphere: centre xyz (model space), radius w
    var cone: SIMD4<Float>      // back-face cone: unit axis xyz, cutoff w (sin of the cone's half-angle); w > 1: never cull by cone
    var vertexOffset: UInt32    // first entry of this meshlet in MeshletData.vertices
    var triangleOffset: UInt32  // first entry in MeshletData.triangles
    var vertexCount: UInt16
    var triangleCount: UInt16
    var draw: UInt32            // the draw's row in the model's draw list / draw table
}

/// The meshlets of a model's draws, struct of arrays, in draw order (each draw's meshlets are contiguous).
struct MeshletData {
    static let maxVertices = 64
    static let maxTriangles = 124
    var vertices: [UInt32] = []      // global vertex indices, per meshlet in local-index order
    var triangles: [UInt32] = []     // local corner indices packed a | b << 8 | c << 16 (winding kept)
    var meshlets: [MeshletGPU] = []
    var firstMeshlet: [UInt32] = []  // per draw
    var meshletCount: [UInt32] = []  // per draw

    /// Meshlets for each draw d: the triangles indices[firstIndex[d] ..< firstIndex[d] + indexCount[d]] (global vertex
    /// indices into `positions`); `doubleSided[d]` gives that draw's meshlets no cone (w = 2).
    static func build(positions: [Float3], indices: [UInt32], firstIndex: [UInt32], indexCount: [UInt32],
                      doubleSided: [Bool]) -> MeshletData {
        var out = MeshletData()
        let drawCount = firstIndex.count
        out.firstMeshlet.reserveCapacity(drawCount)
        out.meshletCount.reserveCapacity(drawCount)
        var totalTriangles = 0
        for d in 0..<drawCount { totalTriangles += Int(indexCount[d]) / 3 }
        let estimate = totalTriangles / 100 + drawCount + 1
        out.meshlets.reserveCapacity(estimate)
        out.vertices.reserveCapacity(estimate * 48)
        out.triangles.reserveCapacity(totalTriangles + 1)

        var localOf = [Int32](repeating: -1, count: positions.count)
        var stampOf = [Int32](repeating: -1, count: positions.count)
        // Unsafe buffers in the per-triangle loop: bounds checks dominate it in unoptimized (test) builds, about 70×
        // slower than optimized; the indices were validated by GPUModel.
        indices.withUnsafeBufferPointer { idx in
            localOf.withUnsafeMutableBufferPointer { localOf in
                stampOf.withUnsafeMutableBufferPointer { stampOf in
                    for d in 0..<drawCount {
                        let first = out.meshlets.count
                        out.firstMeshlet.append(UInt32(first))
                        var start = Int(firstIndex[d])
                        let end = start + Int(indexCount[d]) / 3 * 3
                        // The open meshlet.
                        var vertexStart = out.vertices.count
                        var triangleStart = out.triangles.count
                        var vertexCount = 0, triangleCount = 0
                        var id = Int32(out.meshlets.count)
                        while start < end {
                            let i0 = Int(idx[start]), i1 = Int(idx[start + 1]), i2 = Int(idx[start + 2])
                            start += 3
                            if i0 == i1 || i1 == i2 || i0 == i2 { continue }
                            let fresh = (stampOf[i0] != id ? 1 : 0) + (stampOf[i1] != id ? 1 : 0)
                                + (stampOf[i2] != id ? 1 : 0)
                            if triangleCount > 0 && (vertexCount + fresh > maxVertices || triangleCount == maxTriangles) {
                                out.finish(draw: d, vertexStart: vertexStart, triangleStart: triangleStart,
                                           doubleSided: doubleSided[d], positions: positions)
                                vertexStart = out.vertices.count
                                triangleStart = out.triangles.count
                                vertexCount = 0
                                triangleCount = 0
                                id = Int32(out.meshlets.count)
                            }
                            if stampOf[i0] != id {
                                stampOf[i0] = id; localOf[i0] = Int32(vertexCount); vertexCount += 1
                                out.vertices.append(UInt32(i0))
                            }
                            if stampOf[i1] != id {
                                stampOf[i1] = id; localOf[i1] = Int32(vertexCount); vertexCount += 1
                                out.vertices.append(UInt32(i1))
                            }
                            if stampOf[i2] != id {
                                stampOf[i2] = id; localOf[i2] = Int32(vertexCount); vertexCount += 1
                                out.vertices.append(UInt32(i2))
                            }
                            let packed = UInt32(localOf[i0]) | UInt32(localOf[i1]) << 8 | UInt32(localOf[i2]) << 16
                            out.triangles.append(packed)
                            triangleCount += 1
                        }
                        if triangleCount > 0 {
                            out.finish(draw: d, vertexStart: vertexStart, triangleStart: triangleStart,
                                       doubleSided: doubleSided[d], positions: positions)
                        }
                        out.meshletCount.append(UInt32(out.meshlets.count - first))
                    }
                }
            }
        }
        return out
    }

    /// Closes the open meshlet whose rows start at `vertexStart` / `triangleStart` and computes its bounds and cone.
    private mutating func finish(draw: Int, vertexStart: Int, triangleStart: Int, doubleSided: Bool,
                                 positions: [Float3]) {
        let vEnd = vertices.count, tEnd = triangles.count
        var lo = SIMD3<Float>(repeating: .infinity), hi = SIMD3<Float>(repeating: -.infinity)
        for i in vertexStart..<vEnd {
            let p = positions[Int(vertices[i])].simd
            lo = simd_min(lo, p)
            hi = simd_max(hi, p)
        }
        let centre = (lo + hi) * 0.5
        var radius: Float = 0
        for i in vertexStart..<vEnd {
            radius = max(radius, simd_distance(positions[Int(vertices[i])].simd, centre))
        }

        var cone = SIMD4<Float>(0, 0, 0, 2)
        if !doubleSided {
            var sum = SIMD3<Float>(repeating: 0)
            for t in triangleStart..<tEnd {
                let n = triangleNormal(triangles[t], vertexStart, positions)
                sum += n
            }
            let len = simd_length(sum)
            if len >= 1e-6 {
                let axis = sum / len
                var mindp: Float = 1
                for t in triangleStart..<tEnd {
                    mindp = min(mindp, simd_dot(triangleNormal(triangles[t], vertexStart, positions), axis))
                }
                if mindp > 0.1 { cone = SIMD4(axis, (1 - mindp * mindp).squareRoot()) }
            }
        }
        meshlets.append(MeshletGPU(
            sphere: SIMD4(centre, radius), cone: cone,
            vertexOffset: UInt32(vertexStart), triangleOffset: UInt32(triangleStart),
            vertexCount: UInt16(vEnd - vertexStart), triangleCount: UInt16(tEnd - triangleStart),
            draw: UInt32(draw)))
    }

    /// Unit geometric normal of a packed triangle (zero for zero area).
    @inline(__always)
    private func triangleNormal(_ packed: UInt32, _ vertexStart: Int, _ positions: [Float3]) -> SIMD3<Float> {
        let a = Int(packed & 0xFF), b = Int((packed >> 8) & 0xFF), c = Int((packed >> 16) & 0xFF)
        let p0 = positions[Int(vertices[vertexStart + a])].simd
        let p1 = positions[Int(vertices[vertexStart + b])].simd
        let p2 = positions[Int(vertices[vertexStart + c])].simd
        let n = simd_cross(p1 - p0, p2 - p0)
        let len = simd_length(n)
        return len > 0 ? n / len : .zero
    }
}

/// The culling test the object shader runs, on the CPU (tests and reference).
enum MeshletCulling {
    /// The inward planes (xyz normal, w distance; a point p is inside when dot(xyz, p) + w >= 0) of a reversed-Z Metal
    /// view-projection (clip space −w ≤ x, y ≤ w, 0 ≤ z ≤ w), unnormalized, in this order: left r3+r0, right r3−r0,
    /// bottom r3+r1, top r3−r1, near r3−r2 (reversed Z: z ≤ w), far r2 (z ≥ 0). r_i is matrix row i.
    static func frustumPlanes(_ viewProjection: simd_float4x4) -> [SIMD4<Float>] {
        let m = viewProjection
        func row(_ i: Int) -> SIMD4<Float> { SIMD4(m.columns.0[i], m.columns.1[i], m.columns.2[i], m.columns.3[i]) }
        let r0 = row(0), r1 = row(1), r2 = row(2), r3 = row(3)
        return [r3 + r0, r3 - r0, r3 + r1, r3 - r1, r3 - r2, r2]
    }

    /// Visible unless the sphere is fully outside a plane (dot(n, c) + w < −r·|n|) or the cone says every triangle
    /// faces away: cone.w ≤ 1 and dot(c − camera, axis) ≥ cone.w · |c − camera| + r.
    static func visible(_ m: MeshletGPU, planes: [SIMD4<Float>], cameraPosition: SIMD3<Float>) -> Bool {
        let c = SIMD3<Float>(m.sphere.x, m.sphere.y, m.sphere.z)
        let r = m.sphere.w
        for p in planes {
            let n = SIMD3<Float>(p.x, p.y, p.z)
            if simd_dot(n, c) + p.w < -r * simd_length(n) { return false }
        }
        if m.cone.w <= 1 {
            let axis = SIMD3<Float>(m.cone.x, m.cone.y, m.cone.z)
            let d = c - cameraPosition
            if simd_dot(d, axis) >= m.cone.w * simd_length(d) + r { return false }
        }
        return true
    }
}
