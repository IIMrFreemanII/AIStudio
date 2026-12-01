import Foundation
import simd

/// The result of a ray query against a `PickingMesh`.
public struct PickHit: Sendable, Equatable {
    public var position: SIMD3<Float>
    /// The interpolated vertex normal at the hit (normalized), flipped to face the ray when the ray hits a back face.
    public var normal: SIMD3<Float>
    public var distance: Float
    public var triangle: Int32
}

/// A BVH over the model's triangles for click picking (and, later, other CPU ray queries). Built once per model.
///
/// Layout (.claude/skills/data-oriented), all flat struct-of-arrays, split by who reads them:
/// - per triangle, in BVH leaf order: `v0`, `e1`, `e2` (what Möller–Trumbore reads) and `normals` (three per
///   triangle, read only for the nearest hit); `triangleIDs` maps back to the asset's triangle numbers;
/// - per node: `boundsMin`, `boundsMax`, `firstOrLeft` and `count`. `count > 0` is a leaf holding that many triangles
///   from `firstOrLeft`; otherwise the children are nodes `firstOrLeft` and `firstOrLeft + 1`.
/// The build is a binned SAH with an explicit stack (no recursion); traversal is iterative with a fixed 64-entry
/// stack, nearest child first, and allocates nothing.
public struct PickingMesh: Sendable {
    static let maxLeafSize = 4
    static let binCount = 12
    /// Past this depth nodes split at the median, which keeps the tree (and the traversal stack) shallow.
    static let maxSAHDepth = 40
    static let stackSize = 64

    var v0: [Float3] = []
    var e1: [Float3] = []
    var e2: [Float3] = []
    var normals: [Float3] = []
    var triangleIDs: [Int32] = []

    var boundsMin: [Float3] = []
    var boundsMax: [Float3] = []
    var firstOrLeft: [UInt32] = []
    var count: [UInt32] = []

    public var triangleCount: Int { triangleIDs.count }
    var nodeCount: Int { count.count }

    public init(_ asset: Model3DAsset) {
        let mesh = asset.mesh
        let vertexCount = mesh.positions.count
        // Triangles whose indices land inside the streams (the others are skipped).
        var tris = [UInt32]()   // original triangle numbers
        tris.reserveCapacity(mesh.indices.count / 3)
        mesh.indices.withUnsafeBufferPointer { ix in
            for t in 0..<ix.count / 3 where Int(max(ix[3 * t], ix[3 * t + 1], ix[3 * t + 2])) < vertexCount {
                tris.append(UInt32(t))
            }
        }
        let n = tris.count
        guard n > 0 else { return }

        // Scratch per triangle (in `tris` order), flat scalars: bounds (min xyz, max xyz) and centroid (xyz).
        let box = UnsafeMutablePointer<Float>.allocate(capacity: n * 6)
        let cen = UnsafeMutablePointer<Float>.allocate(capacity: n * 3)
        defer { box.deallocate(); cen.deallocate() }
        mesh.positions.withUnsafeBufferPointer { pos in
            mesh.indices.withUnsafeBufferPointer { ix in
                for k in 0..<n {
                    let t = Int(tris[k])
                    let a = pos[Int(ix[3 * t])], b = pos[Int(ix[3 * t + 1])], c = pos[Int(ix[3 * t + 2])]
                    let lo = simd_min(a.simd, simd_min(b.simd, c.simd)), hi = simd_max(a.simd, simd_max(b.simd, c.simd))
                    box[6 * k] = lo.x; box[6 * k + 1] = lo.y; box[6 * k + 2] = lo.z
                    box[6 * k + 3] = hi.x; box[6 * k + 4] = hi.y; box[6 * k + 5] = hi.z
                    cen[3 * k] = (lo.x + hi.x) * 0.5; cen[3 * k + 1] = (lo.y + hi.y) * 0.5
                    cen[3 * k + 2] = (lo.z + hi.z) * 0.5
                }
            }
        }

        var order = [Int32](repeating: 0, count: n)
        for i in 0..<n { order[i] = Int32(i) }
        order.withUnsafeMutableBufferPointer { buildNodes(order: $0.baseAddress!, count: n, box: box, centroid: cen) }

        // Leaf-order triangle streams.
        v0.reserveCapacity(n)
        e1.reserveCapacity(n)
        e2.reserveCapacity(n)
        normals.reserveCapacity(n * 3)
        triangleIDs.reserveCapacity(n)
        mesh.positions.withUnsafeBufferPointer { pos in
            mesh.normals.withUnsafeBufferPointer { nrm in
                mesh.indices.withUnsafeBufferPointer { ix in
                    for k in 0..<n {
                        let t = Int(tris[Int(order[k])])
                        let i0 = Int(ix[3 * t]), i1 = Int(ix[3 * t + 1]), i2 = Int(ix[3 * t + 2])
                        let a = pos[i0].simd
                        v0.append(Float3(a))
                        e1.append(Float3(pos[i1].simd - a))
                        e2.append(Float3(pos[i2].simd - a))
                        normals.append(i0 < nrm.count ? nrm[i0] : Float3(0, 0, 0))
                        normals.append(i1 < nrm.count ? nrm[i1] : Float3(0, 0, 0))
                        normals.append(i2 < nrm.count ? nrm[i2] : Float3(0, 0, 0))
                        triangleIDs.append(Int32(t))
                    }
                }
            }
        }
    }

    // MARK: Build

    /// Grows box `d` (min xyz, max xyz) to hold box `s`. Unrolled scalars: this runs per triangle and per bin, and the
    /// build has to be quick in unoptimized (Debug) builds too.
    @inline(__always)
    private static func grow(_ d: UnsafeMutablePointer<Float>, _ s: UnsafePointer<Float>) {
        if s[0] < d[0] { d[0] = s[0] }
        if s[1] < d[1] { d[1] = s[1] }
        if s[2] < d[2] { d[2] = s[2] }
        if s[3] > d[3] { d[3] = s[3] }
        if s[4] > d[4] { d[4] = s[4] }
        if s[5] > d[5] { d[5] = s[5] }
    }

    @inline(__always)
    private static func reset(_ d: UnsafeMutablePointer<Float>) {
        d[0] = .infinity; d[1] = .infinity; d[2] = .infinity
        d[3] = -.infinity; d[4] = -.infinity; d[5] = -.infinity
    }

    /// Binned SAH over `order` (a permutation of triangle slots), iterative, on flat scalar scratch (`box`: six floats
    /// per triangle, `centroid`: three). Fills the node arrays; `order` ends up in leaf order.
    private mutating func buildNodes(order ord: UnsafeMutablePointer<Int32>, count n: Int,
                                     box: UnsafeMutablePointer<Float>, centroid: UnsafeMutablePointer<Float>) {
        let bins = Self.binCount
        boundsMin.reserveCapacity(n)
        boundsMax.reserveCapacity(n)
        firstOrLeft.reserveCapacity(n)
        count.reserveCapacity(n)

        struct Job { var node: Int; var start: Int; var end: Int; var depth: Int }
        var stack = [Job]()
        stack.reserveCapacity(128)

        func newNode() -> Int {
            boundsMin.append(Float3(0, 0, 0))
            boundsMax.append(Float3(0, 0, 0))
            firstOrLeft.append(0)
            count.append(0)
            return count.count - 1
        }
        stack.append(Job(node: newNode(), start: 0, end: n, depth: 0))

        // Per-bin scratch (bounds as min xyz, max xyz), reused by every node.
        let inf = Float.infinity
        let binBox = UnsafeMutablePointer<Float>.allocate(capacity: bins * 6)
        let binCnt = UnsafeMutablePointer<Int>.allocate(capacity: bins)
        let rightArea = UnsafeMutablePointer<Float>.allocate(capacity: bins)
        let rightCnt = UnsafeMutablePointer<Int>.allocate(capacity: bins)
        // Node bounds (6), centroid min (3), centroid max (3) and a running box (6).
        let sc = UnsafeMutablePointer<Float>.allocate(capacity: 18)
        defer { binBox.deallocate(); binCnt.deallocate(); rightArea.deallocate(); rightCnt.deallocate(); sc.deallocate() }
        let nb = sc, cl = sc + 6, ch = sc + 9, ab = sc + 12

        @inline(__always) func area(_ b: UnsafePointer<Float>) -> Float {
            let dx = b[3] - b[0], dy = b[4] - b[1], dz = b[5] - b[2]
            return 2 * (dx * dy + dy * dz + dz * dx)
        }

        while let job = stack.popLast() {
            let start = job.start, end = job.end, size = end - start

            // The node's bounds and its centroid bounds.
            Self.reset(nb)
            cl[0] = inf; cl[1] = inf; cl[2] = inf
            ch[0] = -inf; ch[1] = -inf; ch[2] = -inf
            var i = start
            while i < end {
                let k = Int(ord[i])
                Self.grow(nb, box + 6 * k)
                let c = centroid + 3 * k
                if c[0] < cl[0] { cl[0] = c[0] }
                if c[1] < cl[1] { cl[1] = c[1] }
                if c[2] < cl[2] { cl[2] = c[2] }
                if c[0] > ch[0] { ch[0] = c[0] }
                if c[1] > ch[1] { ch[1] = c[1] }
                if c[2] > ch[2] { ch[2] = c[2] }
                i += 1
            }
            boundsMin[job.node] = Float3(nb[0], nb[1], nb[2])
            boundsMax[job.node] = Float3(nb[3], nb[4], nb[5])

            func leaf() {
                firstOrLeft[job.node] = UInt32(start)
                count[job.node] = UInt32(size)
            }
            if size <= 1 || (size <= Self.maxLeafSize && job.depth >= Self.maxSAHDepth) { leaf(); continue }

            // Choose a split: SAH over the widest centroid axis, or the median.
            var axis = 0
            if ch[1] - cl[1] > ch[axis] - cl[axis] { axis = 1 }
            if ch[2] - cl[2] > ch[axis] - cl[axis] { axis = 2 }
            let extent = ch[axis] - cl[axis]
            if size <= Self.maxLeafSize && !(extent > 1e-12) { leaf(); continue }   // piled on one spot
            var mid = start + size / 2
            var useMedian = job.depth >= Self.maxSAHDepth || !(extent > 1e-12)

            if !useMedian {
                var b = 0
                while b < bins { Self.reset(binBox + 6 * b); binCnt[b] = 0; b += 1 }
                let scale = Float(bins) * (1 - 1e-6) / extent
                let base = cl[axis]
                var i = start
                while i < end {
                    let k = Int(ord[i])
                    var bin = Int((centroid[3 * k + axis] - base) * scale)
                    if bin > bins - 1 { bin = bins - 1 }
                    binCnt[bin] += 1
                    Self.grow(binBox + 6 * bin, box + 6 * k)
                    i += 1
                }
                // Sweep from the right: area and count of bins b...; then from the left.
                Self.reset(ab)
                var rc = 0
                var sweep = bins - 1
                while sweep > 0 {
                    Self.grow(ab, binBox + 6 * sweep)
                    rc += binCnt[sweep]
                    rightArea[sweep] = rc > 0 ? area(ab) : 0
                    rightCnt[sweep] = rc
                    sweep -= 1
                }
                Self.reset(ab)
                var lc = 0
                var bestCost = Float.infinity, bestSplit = -1
                sweep = 0
                while sweep < bins - 1 {
                    Self.grow(ab, binBox + 6 * sweep)
                    lc += binCnt[sweep]
                    let rcnt = rightCnt[sweep + 1]
                    if lc > 0 && rcnt > 0 {
                        let cost = Float(lc) * area(ab) + Float(rcnt) * rightArea[sweep + 1]
                        if cost < bestCost { bestCost = cost; bestSplit = sweep }
                    }
                    sweep += 1
                }
                if bestSplit < 0 {
                    useMedian = true
                } else {
                    let dx = nb[3] - nb[0], dy = nb[4] - nb[1], dz = nb[5] - nb[2]
                    let parent = 2 * (dx * dy + dy * dz + dz * dx)
                    // A leaf costs its triangles; a split costs the traversal step (1) plus the children.
                    let splitCost = 1 + (parent > 0 ? bestCost / parent : Float(size))
                    if size <= Self.maxLeafSize && splitCost >= Float(size) { leaf(); continue }
                    // Partition by bin in place.
                    var i = start, j = end - 1
                    while i <= j {
                        let k = Int(ord[i])
                        var b = Int((centroid[3 * k + axis] - base) * scale)
                        if b > bins - 1 { b = bins - 1 }
                        if b <= bestSplit { i += 1 } else { let t = ord[i]; ord[i] = ord[j]; ord[j] = t; j -= 1 }
                    }
                    mid = i
                    if mid == start || mid == end { useMedian = true; mid = start + size / 2 }
                }
            }
            if useMedian {
                // Median split by centroid along the axis (a sort of the range; rare: degenerate or very deep).
                var range = UnsafeMutableBufferPointer(start: ord + start, count: size)
                range.sort { centroid[3 * Int($0) + axis] < centroid[3 * Int($1) + axis] }
                mid = start + size / 2
            }

            let left = newNode(), right = newNode()
            firstOrLeft[job.node] = UInt32(left)
            count[job.node] = 0
            // Push the right child first so the left is built next (depth-first).
            stack.append(Job(node: right, start: mid, end: end, depth: job.depth + 1))
            stack.append(Job(node: left, start: start, end: mid, depth: job.depth + 1))
        }
    }

    // MARK: Query

    /// The nearest hit along the ray (direction need not be unit), or nil.
    public func intersect(origin: SIMD3<Float>, direction: SIMD3<Float>) -> PickHit? {
        guard nodeCount > 0 else { return nil }
        // Keep the inverse finite for axis-aligned rays.
        var d = direction
        for a in 0..<3 where abs(d[a]) < 1e-20 { d[a] = d[a] < 0 ? -1e-20 : 1e-20 }
        let inv = SIMD3<Float>(1, 1, 1) / d
        var bestT = Float.infinity
        var bestTriangle = -1
        var bestU: Float = 0, bestV: Float = 0

        withUnsafeTemporaryAllocation(of: UInt32.self, capacity: Self.stackSize) { stack in
            boundsMin.withUnsafeBufferPointer { bmin in
            boundsMax.withUnsafeBufferPointer { bmax in
            firstOrLeft.withUnsafeBufferPointer { first in
            count.withUnsafeBufferPointer { cnt in
            v0.withUnsafeBufferPointer { pv0 in
            e1.withUnsafeBufferPointer { pe1 in
            e2.withUnsafeBufferPointer { pe2 in
                /// The distance at which the ray enters the node's box, or infinity when it misses or the box is
                /// farther than the best hit.
                @inline(__always) func entry(_ node: Int) -> Float {
                    let lo = bmin[node], hi = bmax[node]
                    let t1x = (lo.x - origin.x) * inv.x, t2x = (hi.x - origin.x) * inv.x
                    let t1y = (lo.y - origin.y) * inv.y, t2y = (hi.y - origin.y) * inv.y
                    let t1z = (lo.z - origin.z) * inv.z, t2z = (hi.z - origin.z) * inv.z
                    let tNear = max(max(min(t1x, t2x), min(t1y, t2y)), max(min(t1z, t2z), 0))
                    // A hair of slack so rounding can't lose a triangle on the box's edge.
                    let tFar = min(min(max(t1x, t2x), max(t1y, t2y)), max(t1z, t2z)) * 1.0000012
                    return tNear <= tFar && tNear < bestT ? tNear : .infinity
                }
                if entry(0) == .infinity { return }
                var sp = 0
                var node = 0
                while true {
                    let c = Int(cnt[node])
                    if c > 0 {
                        let f = Int(first[node])
                        for k in f..<(f + c) {
                            let a = pv0[k], b = pe1[k], e = pe2[k]
                            let e2v = SIMD3(e.x, e.y, e.z), e1v = SIMD3(b.x, b.y, b.z)
                            let p = simd_cross(d, e2v)
                            let det = simd_dot(e1v, p)
                            if abs(det) < 1e-20 { continue }
                            let invDet = 1 / det
                            let tv = origin - SIMD3(a.x, a.y, a.z)
                            let u = simd_dot(tv, p) * invDet
                            if u < 0 || u > 1 { continue }
                            let q = simd_cross(tv, e1v)
                            let v = simd_dot(d, q) * invDet
                            if v < 0 || u + v > 1 { continue }
                            let t = simd_dot(e2v, q) * invDet
                            if t > 0 && t < bestT {
                                bestT = t
                                bestTriangle = k
                                bestU = u
                                bestV = v
                            }
                        }
                    } else {
                        let l = Int(first[node]), r = l + 1
                        let tl = entry(l), tr = entry(r)
                        if tl != .infinity || tr != .infinity {
                            let leftFirst = tl <= tr
                            let farT = leftFirst ? tr : tl
                            if farT != .infinity && sp < Self.stackSize {
                                stack[sp] = UInt32(leftFirst ? r : l)
                                sp += 1
                            }
                            node = leftFirst ? l : r
                            continue
                        }
                    }
                    // Next pending node that is still closer than the best hit.
                    var next = -1
                    while sp > 0 {
                        sp -= 1
                        let candidate = Int(stack[sp])
                        if entry(candidate) != .infinity { next = candidate; break }
                    }
                    if next < 0 { break }
                    node = next
                }
            }}}}}}}
        }
        guard bestTriangle >= 0 else { return nil }

        // The hit: interpolate the three vertex normals.
        let k = bestTriangle
        let n0 = normals[3 * k].simd, n1 = normals[3 * k + 1].simd, n2 = normals[3 * k + 2].simd
        var n = n0 * (1 - bestU - bestV) + n1 * bestU + n2 * bestV
        if !(simd_length_squared(n) > 1e-20) {
            n = simd_cross(e1[k].simd, e2[k].simd)   // no usable vertex normals: the face normal
        }
        n = simd_length_squared(n) > 0 ? simd_normalize(n) : SIMD3(0, 0, 1)
        if simd_dot(n, d) > 0 { n = -n }
        return PickHit(position: origin + direction * bestT, normal: n,
                       distance: bestT * simd_length(direction), triangle: triangleIDs[k])
    }
}
