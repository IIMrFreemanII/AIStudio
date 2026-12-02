import Foundation

/// BVH over the triangles of a mesh for closest-point queries. Flat arrays; leaves read contiguous triangle corners.
public struct SurfaceIndex: Sendable {
    /// 6 floats per node: min xyz, max xyz.
    let nodeBounds: [Float]
    /// Interior: index of the left child (the right child is the next node). Leaf: first triangle (in leaf order).
    let leftOrFirst: [Int32]
    /// 0 = interior node, otherwise the leaf's triangle count.
    let triCount: [Int32]
    /// 9 floats per triangle, in leaf order.
    let corners: [Float]

    static let leafSize = 4
    static let chunk = 1024

    public var triangleCount: Int { corners.count / 9 }

    public init(positions: [Float], triangles: [Int32]) {
        let nt = triangles.count / 3
        var cent = [Float](repeating: 0, count: nt * 3)
        var lo = [Float](repeating: 0, count: nt * 3), hi = [Float](repeating: 0, count: nt * 3)
        for t in 0..<nt {
            for k in 0..<3 {
                var mn = Float.infinity, mx = -Float.infinity
                for c in 0..<3 {
                    let v = positions[Int(triangles[t * 3 + c]) * 3 + k]
                    mn = min(mn, v); mx = max(mx, v)
                }
                lo[t * 3 + k] = mn; hi[t * 3 + k] = mx; cent[t * 3 + k] = (mn + mx) * 0.5
            }
        }
        var order = [Int32](0..<Int32(nt))
        var bounds = [Float](); bounds.reserveCapacity(max(1, nt / 2) * 6)
        var left = [Int32](), count = [Int32]()
        left.reserveCapacity(max(1, nt / 2)); count.reserveCapacity(max(1, nt / 2))

        if nt == 0 {
            nodeBounds = []; leftOrFirst = []; triCount = []; corners = []
            return
        }
        // work stack of (node, lo, hi); nodes are allocated as the build goes
        struct Item { var node: Int; var lo: Int; var hi: Int }
        bounds.append(contentsOf: [0, 0, 0, 0, 0, 0]); left.append(0); count.append(0)
        var stack = [Item(node: 0, lo: 0, hi: nt)]
        while let it = stack.popLast() {
            var mn = SIMD3<Float>(repeating: .infinity), mx = SIMD3<Float>(repeating: -.infinity)
            var cmn = SIMD3<Float>(repeating: .infinity), cmx = SIMD3<Float>(repeating: -.infinity)
            for i in it.lo..<it.hi {
                let t = Int(order[i]) * 3
                mn = pointwiseMin(mn, SIMD3(lo[t], lo[t + 1], lo[t + 2]))
                mx = pointwiseMax(mx, SIMD3(hi[t], hi[t + 1], hi[t + 2]))
                let c = SIMD3(cent[t], cent[t + 1], cent[t + 2])
                cmn = pointwiseMin(cmn, c); cmx = pointwiseMax(cmx, c)
            }
            let b = it.node * 6
            bounds[b] = mn.x; bounds[b + 1] = mn.y; bounds[b + 2] = mn.z
            bounds[b + 3] = mx.x; bounds[b + 4] = mx.y; bounds[b + 5] = mx.z
            let n = it.hi - it.lo
            let ext = cmx - cmn
            let axis = ext.x >= ext.y && ext.x >= ext.z ? 0 : (ext.y >= ext.z ? 1 : 2)
            if n <= Self.leafSize || ext[axis] <= 0 {
                if n <= Self.leafSize || n <= 64 {
                    left[it.node] = Int32(it.lo); count[it.node] = Int32(n)
                    continue
                }
            }
            // median split on centroid along the longest axis
            order[it.lo..<it.hi].sort { cent[Int($0) * 3 + axis] < cent[Int($1) * 3 + axis] }
            let mid = it.lo + n / 2
            let l = bounds.count / 6
            bounds.append(contentsOf: [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])
            left.append(0); left.append(0); count.append(0); count.append(0)
            left[it.node] = Int32(l); count[it.node] = 0
            stack.append(Item(node: l + 1, lo: mid, hi: it.hi))
            stack.append(Item(node: l, lo: it.lo, hi: mid))
        }
        var cor = [Float](repeating: 0, count: nt * 9)
        for i in 0..<nt {
            let t = Int(order[i])
            for c in 0..<3 {
                let v = Int(triangles[t * 3 + c]) * 3
                cor[i * 9 + c * 3] = positions[v]; cor[i * 9 + c * 3 + 1] = positions[v + 1]; cor[i * 9 + c * 3 + 2] = positions[v + 2]
            }
        }
        nodeBounds = bounds; leftOrFirst = left; triCount = count; corners = cor
    }

    public func closestDistances(_ points: [Float]) -> [Float] {
        query(points, wantPoints: false).distances
    }

    public func closestPoints(_ points: [Float]) -> (points: [Float], distances: [Float]) {
        let r = query(points, wantPoints: true)
        return (r.points, r.distances)
    }

    private func query(_ points: [Float], wantPoints: Bool) -> (points: [Float], distances: [Float]) {
        let n = points.count / 3
        var dist = [Float](repeating: .infinity, count: n)
        var outPts = [Float](repeating: 0, count: wantPoints ? n * 3 : 0)
        if n == 0 || triCount.isEmpty { return (outPts, dist) }
        let chunks = (n + Self.chunk - 1) / Self.chunk
        points.withUnsafeBufferPointer { pp in
        dist.withUnsafeMutableBufferPointer { dp in
        outPts.withUnsafeMutableBufferPointer { op in
        nodeBounds.withUnsafeBufferPointer { nb in
        leftOrFirst.withUnsafeBufferPointer { lf in
        triCount.withUnsafeBufferPointer { tc in
        corners.withUnsafeBufferPointer { cr in
            let pp = SendablePtr(pp.baseAddress!), dp = SendableMutPtr(dp.baseAddress!)
            let op = SendableMutPtr(wantPoints ? op.baseAddress : nil), nb = SendablePtr(nb.baseAddress!)
            let lf = SendablePtr(lf.baseAddress!), tc = SendablePtr(tc.baseAddress!), cr = SendablePtr(cr.baseAddress!)
            DispatchQueue.concurrentPerform(iterations: chunks) { ci in
                withUnsafeTemporaryAllocation(of: Int32.self, capacity: 128) { stack in
                    let s0 = ci * Self.chunk, s1 = min(n, s0 + Self.chunk)
                    for i in s0..<s1 {
                        let p = SIMD3<Float>(pp.p[i * 3], pp.p[i * 3 + 1], pp.p[i * 3 + 2])
                        var best = Float.infinity
                        var bestPt = SIMD3<Float>.zero
                        var sp = 0
                        stack[0] = 0; sp = 1
                        while sp > 0 {
                            sp -= 1
                            let node = Int(stack[sp])
                            let b = node * 6
                            let dx = max(max(nb.p[b] - p.x, p.x - nb.p[b + 3]), 0)
                            let dy = max(max(nb.p[b + 1] - p.y, p.y - nb.p[b + 4]), 0)
                            let dz = max(max(nb.p[b + 2] - p.z, p.z - nb.p[b + 5]), 0)
                            if dx * dx + dy * dy + dz * dz >= best { continue }
                            let cnt = Int(tc.p[node])
                            if cnt == 0 {
                                let l = Int(lf.p[node])
                                // visit the nearer child first (pushed last)
                                let lc = l * 6, rc = (l + 1) * 6
                                let dl = Self.boxDist2(nb.p, lc, p), dr = Self.boxDist2(nb.p, rc, p)
                                if dl <= dr { stack[sp] = Int32(l + 1); stack[sp + 1] = Int32(l) }
                                else { stack[sp] = Int32(l); stack[sp + 1] = Int32(l + 1) }
                                sp += 2
                            } else {
                                let first = Int(lf.p[node])
                                for t in first..<(first + cnt) {
                                    let o = t * 9
                                    let a = SIMD3<Float>(cr.p[o], cr.p[o + 1], cr.p[o + 2])
                                    let bb = SIMD3<Float>(cr.p[o + 3], cr.p[o + 4], cr.p[o + 5])
                                    let c = SIMD3<Float>(cr.p[o + 6], cr.p[o + 7], cr.p[o + 8])
                                    let q = Self.closestOnTriangle(p, a, bb, c)
                                    let d = q - p
                                    let d2 = (d * d).sum()
                                    if d2 < best { best = d2; bestPt = q }
                                }
                            }
                        }
                        dp.p![i] = best.squareRoot()
                        if let o = op.p {
                            o[i * 3] = bestPt.x; o[i * 3 + 1] = bestPt.y; o[i * 3 + 2] = bestPt.z
                        }
                    }
                }
            }
        }}}}}}}
        return (outPts, dist)
    }

    @inline(__always)
    static func boxDist2(_ nb: UnsafePointer<Float>, _ b: Int, _ p: SIMD3<Float>) -> Float {
        let dx = max(max(nb[b] - p.x, p.x - nb[b + 3]), 0)
        let dy = max(max(nb[b + 1] - p.y, p.y - nb[b + 4]), 0)
        let dz = max(max(nb[b + 2] - p.z, p.z - nb[b + 5]), 0)
        return dx * dx + dy * dy + dz * dz
    }

    /// Ericson, Real-Time Collision Detection: closest point on triangle abc to p.
    @inline(__always)
    static func closestOnTriangle(_ p: SIMD3<Float>, _ a: SIMD3<Float>, _ b: SIMD3<Float>, _ c: SIMD3<Float>) -> SIMD3<Float> {
        let ab = b - a, ac = c - a, ap = p - a
        let d1 = (ab * ap).sum(), d2 = (ac * ap).sum()
        if d1 <= 0 && d2 <= 0 { return a }
        let bp = p - b
        let d3 = (ab * bp).sum(), d4 = (ac * bp).sum()
        if d3 >= 0 && d4 <= d3 { return b }
        let vc = d1 * d4 - d3 * d2
        if vc <= 0 && d1 >= 0 && d3 <= 0 {
            let v = d1 / (d1 - d3)
            return a + v * ab
        }
        let cp = p - c
        let d5 = (ab * cp).sum(), d6 = (ac * cp).sum()
        if d6 >= 0 && d5 <= d6 { return c }
        let vb = d5 * d2 - d1 * d6
        if vb <= 0 && d2 >= 0 && d6 <= 0 {
            let w = d2 / (d2 - d6)
            return a + w * ac
        }
        let va = d3 * d6 - d5 * d4
        if va <= 0 && (d4 - d3) >= 0 && (d5 - d6) >= 0 {
            let w = (d4 - d3) / ((d4 - d3) + (d5 - d6))
            return b + w * (c - b)
        }
        let denom = 1 / (va + vb + vc)
        let v = vb * denom, w = vc * denom
        return a + ab * v + ac * w
    }
}

struct SendablePtr<T>: @unchecked Sendable {
    let p: UnsafePointer<T>
    init(_ p: UnsafePointer<T>) { self.p = p }
}
struct SendableMutPtr<T>: @unchecked Sendable {
    let p: UnsafeMutablePointer<T>?
    init(_ p: UnsafeMutablePointer<T>?) { self.p = p }
}
