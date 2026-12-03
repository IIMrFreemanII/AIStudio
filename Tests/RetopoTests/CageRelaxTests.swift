import Testing
import Foundation
import simd
@testable import Retopo

@Suite("Cage relax")
struct CageRelaxTests {
    /// Mean distance of interior vertices to the average of their neighbours.
    static func laplacianError(_ m: PolyMesh) -> Float {
        let (pairs, boundary, _) = CageEdit.edges(m)
        let n = m.vertexCount
        var bv = [Bool](repeating: false, count: n)
        var sum = [SIMD3<Float>](repeating: .zero, count: n)
        var cnt = [Float](repeating: 0, count: n)
        for e in 0..<(pairs.count / 2) {
            let a = Int(pairs[2 * e]), b = Int(pairs[2 * e + 1])
            if boundary[e] { bv[a] = true; bv[b] = true }
            sum[a] += m.position(b); sum[b] += m.position(a); cnt[a] += 1; cnt[b] += 1
        }
        var total: Float = 0, c: Float = 0
        for v in 0..<n where !bv[v] && cnt[v] > 0 {
            total += simd_length(sum[v] / cnt[v] - m.position(v)); c += 1
        }
        return total / max(c, 1)
    }

    static func jittered() -> PolyMesh {
        var m = CageTestKit.openGrid()
        var s: UInt32 = 12345
        func rnd() -> Float { s = s &* 1664525 &+ 1013904223; return Float(s >> 8) / Float(1 << 24) - 0.5 }
        for v in 0..<m.vertexCount {
            m.positions[v * 3] += rnd() * 0.4
            m.positions[v * 3 + 1] += rnd() * 0.4
        }
        return m
    }

    @Test func relaxSmoothsInterior() {
        var m = Self.jittered()
        let start = m
        let before = Self.laplacianError(m)
        let ids = (0..<m.vertexCount).map { Int32($0) }
        let w = [Float](repeating: 1, count: ids.count)
        for _ in 0..<20 {
            let p = CageRelax.relax(m, ids: ids, weights: w, strength: 0.5)
            CageEdit.move(&m, ids, to: p)
        }
        let after = Self.laplacianError(m)
        print("[relax] laplacian error \(before) -> \(after)")
        #expect(after < before * 0.5)
        let (pairs, boundary, _) = CageEdit.edges(m)
        for e in 0..<(pairs.count / 2) where boundary[e] {
            for v in [Int(pairs[2 * e]), Int(pairs[2 * e + 1])] { #expect(m.position(v) == start.position(v)) }
        }
    }

    @Test func weightsAndBoundaryOption() {
        let m = Self.jittered()
        let ids: [Int32] = [24, 0]   // interior, corner
        let none = CageRelax.relax(m, ids: ids, weights: [0, 1], strength: 1)
        #expect(SIMD3(none[0], none[1], none[2]) == m.position(24))
        #expect(SIMD3(none[3], none[4], none[5]) == m.position(0))
        let full = CageRelax.relax(m, ids: [24], weights: [1], strength: 1)
        let nbrs = [17, 23, 25, 31].map { m.position($0) }
        let avg = nbrs.reduce(SIMD3<Float>.zero, +) / 4
        #expect(simd_length(SIMD3(full[0], full[1], full[2]) - avg) < 1e-5)
        let half = CageRelax.relax(m, ids: [24], weights: [0.5], strength: 1)
        #expect(simd_length(SIMD3(half[0], half[1], half[2]) - (m.position(24) + avg) / 2) < 1e-5)
        // boundary vertex 3 (bottom edge) moves along the boundary only when asked
        let moved = CageRelax.relax(m, ids: [3], weights: [1], strength: 1, boundary: true)
        let ba = (m.position(2) + m.position(4)) / 2
        #expect(simd_length(SIMD3(moved[0], moved[1], moved[2]) - ba) < 1e-5)
    }

    @Test func timing() {
        let m = Fixture.quadCube(58)
        let ids = (0..<m.vertexCount).map { Int32($0) }
        let w = [Float](repeating: 1, count: ids.count)
        let t0 = Date()
        let p = CageRelax.relax(m, ids: ids, weights: w, strength: 0.5)
        let ms = Date().timeIntervalSince(t0) * 1000
        print("[perf] CageRelax all \(ids.count) vertices of \(m.faceCount) quads: \(String(format: "%.1f", ms)) ms")
        #expect(p.count == ids.count * 3)
        #expect(ms < 2000)
    }
}
