import Foundation

/// Generalized winding numbers of a triangle soup (Barill et al. 2018): 1 inside a closed, outward-oriented surface,
/// 0 outside, and a smooth value in between across holes and gaps.
public struct WindingIndex: Sendable {
    /// 6 floats per node: min xyz, max xyz.
    let nodeBounds: [Float]
    /// Interior: index of the left child (the right child is the next node). Leaf: first triangle (in leaf order).
    let leftOrFirst: [Int32]
    /// 0 = interior node, otherwise the leaf's triangle count.
    let triCount: [Int32]
    /// 3 floats per node: area-weighted normal sum of its triangles (the dipole).
    let dipoleN: [Float]
    /// 3 floats per node: area-weighted centroid.
    let dipoleP: [Float]
    /// 1 float per node: largest distance from the centroid to any corner below the node.
    let dipoleR: [Float]
    /// 9 floats per triangle, in leaf order.
    let corners: [Float]

    static let leafSize = 8
    static let chunk = 1024

    public var triangleCount: Int { corners.count / 9 }

    public init(positions: [Float], triangles: [Int32]) {
        let nt = triangles.count / 3
        if nt == 0 {
            nodeBounds = []; leftOrFirst = []; triCount = []
            dipoleN = []; dipoleP = []; dipoleR = []; corners = []
            return
        }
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
            if n <= Self.leafSize || (ext[axis] <= 0 && n <= 64) {
                left[it.node] = Int32(it.lo); count[it.node] = Int32(n)
                continue
            }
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

        // dipoles, bottom-up: children always have larger indices than their parent
        let nn = count.count
        var dn = [Float](repeating: 0, count: nn * 3)
        var dp = [Float](repeating: 0, count: nn * 3)
        var dr = [Float](repeating: 0, count: nn)
        var area = [Float](repeating: 0, count: nn)
        @inline(__always) func v3(_ a: [Float], _ i: Int) -> SIMD3<Float> { SIMD3(a[i * 3], a[i * 3 + 1], a[i * 3 + 2]) }
        for node in stride(from: nn - 1, through: 0, by: -1) {
            let cnt = Int(count[node])
            var nSum = SIMD3<Float>.zero, wc = SIMD3<Float>.zero, ar: Float = 0
            let bc = SIMD3<Float>((bounds[node * 6] + bounds[node * 6 + 3]) * 0.5,
                                  (bounds[node * 6 + 1] + bounds[node * 6 + 4]) * 0.5,
                                  (bounds[node * 6 + 2] + bounds[node * 6 + 5]) * 0.5)
            if cnt > 0 {
                let first = Int(left[node])
                var plain = SIMD3<Float>.zero
                for t in first..<(first + cnt) {
                    let a = v3(cor, t * 3), bb = v3(cor, t * 3 + 1), c = v3(cor, t * 3 + 2)
                    let nrm = 0.5 * simd_cross3(bb - a, c - a)
                    let w = (nrm * nrm).sum().squareRoot()
                    let ctr = (a + bb + c) / 3
                    nSum += nrm; wc += w * ctr; ar += w; plain += ctr
                }
                let p = ar > 1e-30 ? wc / ar : plain / Float(cnt)
                var r: Float = 0
                for t in first..<(first + cnt) {
                    for k in 0..<3 {
                        let d = v3(cor, t * 3 + k) - p
                        r = max(r, (d * d).sum().squareRoot())
                    }
                }
                dn[node * 3] = nSum.x; dn[node * 3 + 1] = nSum.y; dn[node * 3 + 2] = nSum.z
                dp[node * 3] = p.x; dp[node * 3 + 1] = p.y; dp[node * 3 + 2] = p.z
                dr[node] = r; area[node] = ar
            } else {
                let l = Int(left[node])
                for c in l...(l + 1) {
                    nSum += v3(dn, c); ar += area[c]; wc += area[c] * v3(dp, c)
                }
                let p = ar > 1e-30 ? wc / ar : bc
                var r: Float = 0
                for c in l...(l + 1) {
                    let d = p - v3(dp, c)
                    r = max(r, (d * d).sum().squareRoot() + dr[c])
                }
                dn[node * 3] = nSum.x; dn[node * 3 + 1] = nSum.y; dn[node * 3 + 2] = nSum.z
                dp[node * 3] = p.x; dp[node * 3 + 1] = p.y; dp[node * 3 + 2] = p.z
                dr[node] = r; area[node] = ar
            }
        }
        nodeBounds = bounds; leftOrFirst = left; triCount = count
        dipoleN = dn; dipoleP = dp; dipoleR = dr; corners = cor
    }

    /// Winding numbers at the points (xyz packed), batched and parallel. `beta` trades accuracy for speed: a node is
    /// approximated by its dipole when the query is farther than beta × the node's radius from its centre (2 is the
    /// paper's default). `beta = .infinity` evaluates every triangle exactly.
    public func windingNumbers(_ points: [Float], beta: Float = 2) -> [Float] {
        let n = points.count / 3
        var out = [Float](repeating: 0, count: n)
        if n == 0 || triCount.isEmpty { return out }
        let chunks = (n + Self.chunk - 1) / Self.chunk
        let inv4pi = 1 / (4 * Float.pi)
        points.withUnsafeBufferPointer { pp in
        out.withUnsafeMutableBufferPointer { op in
        leftOrFirst.withUnsafeBufferPointer { lf in
        triCount.withUnsafeBufferPointer { tc in
        dipoleN.withUnsafeBufferPointer { dn in
        dipoleP.withUnsafeBufferPointer { dp in
        dipoleR.withUnsafeBufferPointer { dr in
        corners.withUnsafeBufferPointer { cr in
            let pp = SendablePtr(pp.baseAddress!), op = SendableMutPtr(op.baseAddress!)
            let lf = SendablePtr(lf.baseAddress!), tc = SendablePtr(tc.baseAddress!)
            let dn = SendablePtr(dn.baseAddress!), dp = SendablePtr(dp.baseAddress!)
            let dr = SendablePtr(dr.baseAddress!), cr = SendablePtr(cr.baseAddress!)
            DispatchQueue.concurrentPerform(iterations: chunks) { ci in
                withUnsafeTemporaryAllocation(of: Int32.self, capacity: 128) { stack in
                    let s0 = ci * Self.chunk, s1 = min(n, s0 + Self.chunk)
                    for i in s0..<s1 {
                        let q = SIMD3<Float>(pp.p[i * 3], pp.p[i * 3 + 1], pp.p[i * 3 + 2])
                        var sum: Float = 0
                        var sp = 1
                        stack[0] = 0
                        while sp > 0 {
                            sp -= 1
                            let node = Int(stack[sp])
                            let cnt = Int(tc.p[node])
                            if cnt == 0 {
                                let pc = SIMD3<Float>(dp.p[node * 3], dp.p[node * 3 + 1], dp.p[node * 3 + 2])
                                let d = pc - q
                                let d2 = (d * d).sum()
                                let rb = beta * dr.p[node]
                                if d2 > rb * rb {
                                    let nv = SIMD3<Float>(dn.p[node * 3], dn.p[node * 3 + 1], dn.p[node * 3 + 2])
                                    let dist = d2.squareRoot()
                                    sum += (nv * d).sum() / (d2 * dist)
                                } else {
                                    let l = Int(lf.p[node])
                                    stack[sp] = Int32(l + 1); stack[sp + 1] = Int32(l)
                                    sp += 2
                                }
                            } else {
                                let first = Int(lf.p[node])
                                for t in first..<(first + cnt) {
                                    let o = t * 9
                                    let a = SIMD3<Float>(cr.p[o], cr.p[o + 1], cr.p[o + 2]) - q
                                    let b = SIMD3<Float>(cr.p[o + 3], cr.p[o + 4], cr.p[o + 5]) - q
                                    let c = SIMD3<Float>(cr.p[o + 6], cr.p[o + 7], cr.p[o + 8]) - q
                                    let la = (a * a).sum().squareRoot(), lb = (b * b).sum().squareRoot()
                                    let lc = (c * c).sum().squareRoot()
                                    let num = (a * simd_cross3(b, c)).sum()
                                    let den = la * lb * lc + (a * b).sum() * lc + (b * c).sum() * la + (c * a).sum() * lb
                                    sum += 2 * atan2(num, den)
                                }
                            }
                        }
                        op.p![i] = sum * inv4pi
                    }
                }
            }
        }}}}}}}}
        return out
    }
}

@inline(__always)
private func simd_cross3(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> SIMD3<Float> {
    SIMD3(a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x)
}
