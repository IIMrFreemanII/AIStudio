/// Deterministic SplitMix64 generator.
struct SplitMix64 {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    /// Uniform in [0, 1).
    mutating func nextFloat() -> Float { Float(next() >> 40) * (1.0 / 16_777_216.0) }
    mutating func nextDouble() -> Double { Double(next() >> 11) * (1.0 / 9_007_199_254_740_992.0) }
}

public enum Sampling {
    public static func area(positions: [Float], triangles: [Int32]) -> Double {
        var total = 0.0
        positions.withUnsafeBufferPointer { p in
            for t in 0..<(triangles.count / 3) {
                total += triangleArea(p, triangles, t)
            }
        }
        return total
    }

    @inline(__always)
    static func triangleArea(_ p: UnsafeBufferPointer<Float>, _ tri: [Int32], _ t: Int) -> Double {
        let a = Int(tri[t * 3]) * 3, b = Int(tri[t * 3 + 1]) * 3, c = Int(tri[t * 3 + 2]) * 3
        let ux = Double(p[b] - p[a]), uy = Double(p[b + 1] - p[a + 1]), uz = Double(p[b + 2] - p[a + 2])
        let vx = Double(p[c] - p[a]), vy = Double(p[c + 1] - p[a + 1]), vz = Double(p[c + 2] - p[a + 2])
        let x = uy * vz - uz * vy, y = uz * vx - ux * vz, z = ux * vy - uy * vx
        return 0.5 * (x * x + y * y + z * z).squareRoot()
    }

    /// Area-weighted uniform surface samples, xyz packed.
    public static func uniformPoints(positions: [Float], triangles: [Int32], count: Int, seed: UInt64) -> [Float] {
        let nt = triangles.count / 3
        guard nt > 0, count > 0 else { return [] }
        var cum = [Double](repeating: 0, count: nt)
        var acc = 0.0
        positions.withUnsafeBufferPointer { p in
            for t in 0..<nt { acc += triangleArea(p, triangles, t); cum[t] = acc }
        }
        var out = [Float](repeating: 0, count: count * 3)
        var rng = SplitMix64(seed: seed)
        positions.withUnsafeBufferPointer { p in
            for s in 0..<count {
                var t = 0
                if acc > 0 {
                    let r = rng.nextDouble() * acc
                    var lo = 0, hi = nt - 1
                    while lo < hi {
                        let mid = (lo + hi) >> 1
                        if cum[mid] < r { lo = mid + 1 } else { hi = mid }
                    }
                    t = lo
                } else { t = Int(rng.next() % UInt64(nt)) }
                let r1 = rng.nextFloat().squareRoot(), r2 = rng.nextFloat()
                let wa = 1 - r1, wb = r1 * (1 - r2), wc = r1 * r2
                let a = Int(triangles[t * 3]) * 3, b = Int(triangles[t * 3 + 1]) * 3, c = Int(triangles[t * 3 + 2]) * 3
                out[s * 3] = wa * p[a] + wb * p[b] + wc * p[c]
                out[s * 3 + 1] = wa * p[a + 1] + wb * p[b + 1] + wc * p[c + 1]
                out[s * 3 + 2] = wa * p[a + 2] + wb * p[b + 2] + wc * p[c + 2]
            }
        }
        return out
    }
}
