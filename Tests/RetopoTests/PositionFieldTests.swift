import Foundation
import simd
import Testing
@testable import Retopo

extension Fixture {
    /// Flat n x n quad grid in the xz plane (side `size`, centred), triangulated, normals +y.
    static func posGrid(n: Int, size: Float) -> PolyMesh {
        var pos = [Float]()
        for i in 0...n {
            for j in 0...n { pos += [size * (Float(i) / Float(n) - 0.5), 0, size * (Float(j) / Float(n) - 0.5)] }
        }
        func vid(_ i: Int, _ j: Int) -> Int32 { Int32(i * (n + 1) + j) }
        var tris = [Int32]()
        for i in 0..<n {
            for j in 0..<n {
                let a = vid(i, j), b = vid(i + 1, j), c = vid(i, j + 1), d = vid(i + 1, j + 1)
                tris += [a, c, b, b, c, d]
            }
        }
        return PolyMesh(positions: pos, triangles: tris)
    }
}

@Suite("Position field")
struct PositionFieldTests {
    static func opts() -> FieldOptions {
        var o = FieldOptions(); o.sharpAngle = 0; o.useGPU = false; return o
    }

    /// Hierarchy + orientation field for a mesh (CPU).
    static func prepare(_ p: PolyMesh) -> (FieldHierarchy, [Float]) {
        let m = TriMesh(p)
        let h = FieldHierarchy.build(m, options: opts())
        let f = OrientationField.solve(h, mesh: m, options: opts()).field
        return (h, f.directions)
    }

    @Test func helpers() {
        let n = SIMD3<Float>(0, 1, 0), q = SIMD3<Float>(1, 0, 0), t = cross(n, q)
        let scale: Float = 0.1, inv = 1 / scale
        let o = SIMD3<Float>(0.03, 0, -0.02)
        for k in 0..<50 {
            let p = SIMD3<Float>(Float(k) * 0.137 - 3, 0, Float(k) * -0.071 + 1)
            let r = PoSy.round4(o, q, n, p, scale, inv)
            #expect(abs(dot(r - p, q)) <= scale / 2 + 1e-4 && abs(dot(r - p, t)) <= scale / 2 + 1e-4)
            let f = PoSy.floor4(o, q, n, p, scale, inv)
            let d = p - f
            #expect(dot(d, q) >= -1e-4 && dot(d, q) < scale + 1e-4)
            #expect(dot(d, t) >= -1e-4 && dot(d, t) < scale + 1e-4)
        }
        let p0 = SIMD3<Float>(0, 0, 0), p1 = SIMD3<Float>(0.07, 0, 0.03)
        let o0 = SIMD3<Float>(0.01, 0, 0.02)
        let o1 = o0 + q * (scale * 3) + t * (scale * -2)
        let (a, b) = PoSy.compatPosition4(p0, n, q, o0, p1, n, q, o1, scale, inv)
        #expect(length(a - b) < 1e-4)
    }

    @Test func flatGrid() {
        let (h, dirs) = Self.prepare(Fixture.posGrid(n: 40, size: 2))
        let scale: Float = 0.1
        let (o, r) = PositionField.solve(h, directions: dirs, scale: scale)
        print("[info] position grid: meanMisfit \(r.meanMisfit)")
        let L = h.levels[0]
        let x = SIMD3<Float>(1, 0, 0), z = SIMD3<Float>(0, 0, 1)
        var worstInt: Float = 0, worstOff: Float = 0
        for i in 0..<L.count {
            let oi = SIMD3<Float>(o[i * 3], o[i * 3 + 1], o[i * 3 + 2])
            let pi = SIMD3<Float>(L.positions[i * 3], L.positions[i * 3 + 1], L.positions[i * 3 + 2])
            worstOff = max(worstOff, abs(dot(oi - pi, x)) - scale / 2, abs(dot(oi - pi, z)) - scale / 2)
            for k in Int(L.adjStart[i])..<Int(L.adjStart[i + 1]) {
                let j = Int(L.adj[k])
                let d = SIMD3<Float>(o[j * 3], o[j * 3 + 1], o[j * 3 + 2]) - oi
                for s in [dot(d, x) / scale, dot(d, z) / scale] { worstInt = max(worstInt, abs(s - s.rounded())) }
            }
        }
        print("[info] position grid: worst non-integer \(worstInt), worst offset excess \(worstOff)")
        #expect(worstInt < 1e-3)
        #expect(worstOff <= 1e-4)
        #expect(r.meanMisfit < 0.01)
    }

    @Test func sphere() {
        let (h, dirs) = Self.prepare(Fixture.sphere(rings: 48, segments: 96))
        let (_, r) = PositionField.solve(h, directions: dirs, scale: 0.15)
        print("[info] position sphere: meanMisfit \(r.meanMisfit)")
        #expect(r.meanMisfit < 0.1)
    }

    @Test func restrictLevels() {
        let (h, dirs) = Self.prepare(Fixture.sphere(rings: 32, segments: 64))
        let qs = PositionField.restrict(h, directions: dirs)
        #expect(qs.count == h.levels.count)
        #expect(qs[0] == dirs)
        for (li, L) in h.levels.enumerated() {
            #expect(qs[li].count == L.count * 3)
            var ok = true
            for v in 0..<L.count {
                let q = SIMD3<Float>(qs[li][v * 3], qs[li][v * 3 + 1], qs[li][v * 3 + 2])
                let n = SIMD3<Float>(L.normals[v * 3], L.normals[v * 3 + 1], L.normals[v * 3 + 2])
                if abs(length(q) - 1) > 1e-3 || abs(dot(q, n)) > 1e-3 { ok = false }
            }
            #expect(ok, "level \(li) unit tangents")
        }
    }

    @Test func deterministicAndParallelEqualsSerial() {
        let (h, dirs) = Self.prepare(Fixture.sphere(rings: 128, segments: 256))
        let big = (0..<(h.levels[0].colorStart.count - 1)).map { Int(h.levels[0].colorStart[$0 + 1] - h.levels[0].colorStart[$0]) }.max() ?? 0
        #expect(big > 4096)
        let po = PositionOptions()
        let par = PositionField.solve(h, directions: dirs, scale: 0.05, options: po, parallelThreshold: 4096).origins
        let par2 = PositionField.solve(h, directions: dirs, scale: 0.05, options: po, parallelThreshold: 4096).origins
        let ser = PositionField.solve(h, directions: dirs, scale: 0.05, options: po, parallelThreshold: Int.max).origins
        #expect(par == par2)
        #expect(par == ser)
    }

    @Test func timing() {
        let (h, dirs) = Self.prepare(Fixture.sphere(rings: 100, segments: 200))
        let (_, r) = PositionField.solve(h, directions: dirs, scale: 0.03)
        print(String(format: "[perf] position: %d verts, %d levels, %.2f s, misfit %.4f", h.levels[0].count, h.levels.count, r.seconds, r.meanMisfit))
        #expect(r.seconds < 90)   // Debug, under parallel load from the other heavy suites (≈ 1.5 s in Release)
    }
}
