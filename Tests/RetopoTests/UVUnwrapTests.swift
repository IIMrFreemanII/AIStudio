import Foundation
import Testing
@testable import Retopo

@Suite("UV unwrap")
struct UVUnwrapTests {
    static func inUnitSquare(_ uvs: [Float]) -> Bool { uvs.allSatisfy { $0 >= 0 && $0 <= 1 } }

    /// Triangles (fan) whose signed area in (u, 1 − v) is not positive.
    static func nonPositive(_ m: PolyMesh, _ uvs: [Float]) -> Int {
        var bad = 0
        for f in 0..<m.faceCount {
            let s = Int(m.faceStart[f]), e = Int(m.faceStart[f + 1])
            for i in (s + 1)..<(e - 1) {
                let q0 = (Double(uvs[2 * s]), 1 - Double(uvs[2 * s + 1]))
                let q1 = (Double(uvs[2 * i]), 1 - Double(uvs[2 * i + 1]))
                let q2 = (Double(uvs[2 * i + 2]), 1 - Double(uvs[2 * i + 3]))
                if (q1.0 - q0.0) * (q2.1 - q0.1) - (q1.1 - q0.1) * (q2.0 - q0.0) <= 0 { bad += 1 }
            }
        }
        return bad
    }

    /// Texels (of a res × res grid) whose centre lies strictly inside triangles of two different faces.
    static func overlaps(_ m: PolyMesh, _ uvs: [Float], res: Int = 512) -> Int {
        var owner = [Int32](repeating: -1, count: res * res)
        var count = 0
        let r = Double(res)
        for f in 0..<m.faceCount {
            let s = Int(m.faceStart[f]), e = Int(m.faceStart[f + 1])
            for i in (s + 1)..<(e - 1) {
                let a = (Double(uvs[2 * s]) * r, Double(uvs[2 * s + 1]) * r)
                let b = (Double(uvs[2 * i]) * r, Double(uvs[2 * i + 1]) * r)
                let c = (Double(uvs[2 * i + 2]) * r, Double(uvs[2 * i + 3]) * r)
                let area = (b.0 - a.0) * (c.1 - a.1) - (b.1 - a.1) * (c.0 - a.0)
                if abs(area) < 1e-12 { continue }
                let sg = area > 0 ? 1.0 : -1.0
                let x0 = max(0, Int(min(a.0, b.0, c.0).rounded(.down)) - 1), x1 = min(res - 1, Int(max(a.0, b.0, c.0).rounded(.up)) + 1)
                let y0 = max(0, Int(min(a.1, b.1, c.1).rounded(.down)) - 1), y1 = min(res - 1, Int(max(a.1, b.1, c.1).rounded(.up)) + 1)
                if x0 > x1 || y0 > y1 { continue }
                for y in y0...y1 {
                    for x in x0...x1 {
                        let p = (Double(x) + 0.5, Double(y) + 0.5)
                        let w0 = sg * ((b.0 - a.0) * (p.1 - a.1) - (b.1 - a.1) * (p.0 - a.0))
                        let w1 = sg * ((c.0 - b.0) * (p.1 - b.1) - (c.1 - b.1) * (p.0 - b.0))
                        let w2 = sg * ((a.0 - c.0) * (p.1 - c.1) - (a.1 - c.1) * (p.0 - c.0))
                        if w0 > 1e-6 && w1 > 1e-6 && w2 > 1e-6 {
                            let o = owner[y * res + x]
                            if o >= 0 && o != Int32(f) { count += 1 } else { owner[y * res + x] = Int32(f) }
                        }
                    }
                }
            }
        }
        return count
    }

    @Test func quadCubeSixCharts() {
        let m = Fixture.quadCube(8)
        var o = UnwrapOptions(); o.maxChartSize = 0   // no reach limit: one chart per side
        let (l, r) = UVUnwrap.unwrap(m, options: o)
        print("[info] quadCube(8) \(r)")
        #expect(r.charts == 6)
        #expect(l.chartCount == 6)
        #expect(l.uvs.count == m.faceVerts.count * 2)
        #expect(r.flippedTriangles == 0)
        #expect(Self.inUnitSquare(l.uvs))
        #expect(r.angleDistortion < 1.05)
        #expect(r.areaDistortion < 1.05)
        #expect(r.fill > 0.4)
        #expect(Self.nonPositive(m, l.uvs) == 0)
        #expect(Self.overlaps(m, l.uvs) == 0)
    }

    @Test func sphereHasNoFlipsOrOverlap() {
        let m = Fixture.sphere(rings: 32, segments: 64)
        let (l, r) = UVUnwrap.unwrap(m)
        print("[info] sphere(32,64) \(r)")
        #expect(r.flippedTriangles == 0)
        #expect(Self.inUnitSquare(l.uvs))
        #expect(Self.nonPositive(m, l.uvs) == 0)
        #expect(Self.overlaps(m, l.uvs) == 0)
        #expect(r.angleDistortion < 1.5)
    }

    @Test func torusHasNoFlipsOrOverlap() {
        let m = Fixture.torus()
        let (l, r) = UVUnwrap.unwrap(m)
        print("[info] torus \(r)")
        #expect(r.flippedTriangles == 0)
        #expect(Self.inUnitSquare(l.uvs))
        #expect(Self.nonPositive(m, l.uvs) == 0)
        #expect(Self.overlaps(m, l.uvs) == 0)
        #expect(r.angleDistortion < 1.5)
    }

    @Test func faceNeverSplitAndChartCoversEveryFace() {
        let m = Fixture.sphere(rings: 16, segments: 32)
        let (l, r) = UVUnwrap.unwrap(m)
        #expect(l.chartOfFace.count == m.faceCount)
        #expect(l.chartOfFace.allSatisfy { $0 >= 0 && Int($0) < l.chartCount })
        #expect(r.charts == l.chartCount)
        #expect(r.lscmCharts + r.projectedCharts == r.charts)
    }

    @Test func irregularChartsNestInTheAtlas() {
        let m = Fixture.torus()
        var o = UnwrapOptions(); o.maxChartAngle = 30
        let (l, r) = UVUnwrap.unwrap(m, options: o)
        print("[info] torus 30deg \(r)")
        #expect(r.charts > 20)
        #expect(r.flippedTriangles == 0)
        #expect(Self.nonPositive(m, l.uvs) == 0)
        #expect(Self.overlaps(m, l.uvs) == 0)
        #expect(r.fill >= 0.35)
    }

    @Test func timingSphere() {
        let m = Fixture.sphere(rings: 50, segments: 100)   // ~10k triangles; Release numbers come from the bench (--bake)
        let t0 = Date()
        let (l, r) = UVUnwrap.unwrap(m)
        let dt = Date().timeIntervalSince(t0)
        print("[perf] unwrap \(m.faceCount) tris in \(String(format: "%.2f", dt)) s (report \(String(format: "%.2f", r.seconds)) s), charts \(r.charts), lscm \(r.lscmCharts), projected \(r.projectedCharts), flipped \(r.flippedTriangles)")
        #expect(dt < 60)
        #expect(r.flippedTriangles == 0)
        #expect(Self.inUnitSquare(l.uvs))
    }
}
