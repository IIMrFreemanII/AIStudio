import Foundation
import Testing
@testable import Retopo

@Suite("Winding numbers")
struct WindingTests {
    static func sphereMesh(_ rings: Int = 40, _ segs: Int = 60) -> (pos: [Float], tris: [Int32]) {
        let s = Fixture.sphere(rings: rings, segments: segs)
        return (s.positions, s.faceVerts)
    }

    static func directions(_ n: Int) -> [SIMD3<Float>] {
        var g = SystemRandomNumberGenerator()
        return (0..<n).map { _ in
            var v: SIMD3<Float>
            repeat { v = SIMD3(Float.random(in: -1...1, using: &g), Float.random(in: -1...1, using: &g), Float.random(in: -1...1, using: &g)) }
            while (v * v).sum() < 0.01
            return v / (v * v).sum().squareRoot()
        }
    }

    static func flat(_ v: [SIMD3<Float>]) -> [Float] { v.flatMap { [$0.x, $0.y, $0.z] } }

    @Test func sphereInsideOutside() {
        let (pos, tris) = Self.sphereMesh()
        let idx = WindingIndex(positions: pos, triangles: tris)
        #expect(idx.triangleCount == tris.count / 3)
        let dirs = Self.directions(20)
        let inside = idx.windingNumbers(Self.flat(dirs.map { $0 * 0.5 }))
        let outside = idx.windingNumbers(Self.flat(dirs.map { $0 * 2 }))
        for w in inside { #expect(abs(w - 1) < 0.01) }
        for w in outside { #expect(abs(w) < 0.01) }
        #expect(abs(idx.windingNumbers([0, 0, 0], beta: .infinity)[0] - 1) < 0.001)
        #expect(abs(idx.windingNumbers([0, 0, 0])[0] - 1) < 0.02)

        var rev = tris
        for t in 0..<(tris.count / 3) { rev.swapAt(t * 3 + 1, t * 3 + 2) }
        let ridx = WindingIndex(positions: pos, triangles: rev)
        for w in ridx.windingNumbers(Self.flat(dirs.map { $0 * 0.5 })) { #expect(abs(w + 1) < 0.01) }
    }

    @Test func approximateMatchesExact() {
        let (pos, tris) = Self.sphereMesh()
        let idx = WindingIndex(positions: pos, triangles: tris)
        var g = SystemRandomNumberGenerator()
        let pts = (0..<6000).map { _ in Float.random(in: -1.5...1.5, using: &g) }
        let a = idx.windingNumbers(pts, beta: 2)
        let e = idx.windingNumbers(pts, beta: .infinity)
        var maxDiff: Float = 0
        for i in 0..<a.count { maxDiff = max(maxDiff, abs(a[i] - e[i])) }
        print("[info] winding beta 2 vs exact max difference: \(maxDiff)")
        #expect(maxDiff <= 0.03)
    }

    @Test func holeTolerance() {
        let (pos, tris) = Self.sphereMesh()
        var kept = [Int32]()
        for t in 0..<(tris.count / 3) {
            let y = (0..<3).map { pos[Int(tris[t * 3 + $0]) * 3 + 1] }.reduce(0, +) / 3
            if y <= 0.8 { kept += [tris[t * 3], tris[t * 3 + 1], tris[t * 3 + 2]] }
        }
        #expect(kept.count < tris.count)
        let idx = WindingIndex(positions: pos, triangles: kept)
        let w = idx.windingNumbers([0, 0, 0, 0, 3, 0, 0, 0.8, 0])
        #expect(w[0] > 0.9)
        #expect(w[1] < 0.1)
        #expect(w[2] > 0.3 && w[2] < 0.7)
    }

    @Test func cube() {
        let c = Fixture.triCube(4)
        let idx = WindingIndex(positions: c.positions, triangles: c.faceVerts)
        let w = idx.windingNumbers([0.9, 0.9, 0.9, 1.1, 0, 0])
        #expect(abs(w[0] - 1) < 0.02)
        #expect(abs(w[1]) < 0.02)
    }

    @Test func emptyMesh() {
        let idx = WindingIndex(positions: [], triangles: [])
        #expect(idx.windingNumbers([1, 2, 3]) == [0])
    }

    @Test func timing() {
        let (pos, tris) = Self.sphereMesh(160, 125)
        let idx = WindingIndex(positions: pos, triangles: tris)
        let n = 100
        var pts = [Float](); pts.reserveCapacity(n * n * n * 3)
        for z in 0..<n { for y in 0..<n { for x in 0..<n {
            pts += [-1.2 + 2.4 * Float(x) / Float(n - 1), -1.2 + 2.4 * Float(y) / Float(n - 1), -1.2 + 2.4 * Float(z) / Float(n - 1)]
        } } }
        let t0 = Date()
        let w = idx.windingNumbers(pts, beta: 2)
        let dt = Date().timeIntervalSince(t0)
        print("[perf] winding \(idx.triangleCount / 1000)k tris × 1M points: \(String(format: "%.2f", dt)) s")
        let inside = w.reduce(0) { $0 + ($1 > 0.5 ? 1 : 0) }
        print("[info] winding inside count: \(inside) of \(w.count) (\(100 * inside / w.count) %)")
        #expect(dt < 90)   // Debug, under parallel load from the other heavy suites
        #expect(inside > 250_000 && inside < 350_000)
    }
}
