import Foundation
import Testing
import simd
@testable import Retopo

@Suite struct DensityTests {
    static func run(_ poly: PolyMesh, scale: Float, _ o: DensityOptions) -> (mesh: TriMesh, sizes: [Float], report: DensityReport) {
        let m = TriMesh(poly)
        let idx = SurfaceIndex(positions: m.positions, triangles: m.tris)
        let r = DensityField.compute(m, index: idx, scale: scale, options: o)
        return (m, r.sizes, r.report)
    }

    static func areas(_ m: TriMesh) -> [Float] {
        var a = [Float](repeating: 0, count: m.vertexCount)
        for t in 0..<m.triangleSlots {
            let i = (0..<3).map { Int(m.tris[t * 3 + $0]) }
            let ar = length(cross(m.position(Int32(i[1])) - m.position(Int32(i[0])), m.position(Int32(i[2])) - m.position(Int32(i[0])))) / 6
            for v in i { a[v] += ar }
        }
        return a
    }

    static func normalisation(_ m: TriMesh, _ s: [Float]) -> Double {
        let a = areas(m)
        var num = 0.0, den = 0.0
        for v in 0..<s.count { num += Double(a[v]) / Double(s[v] * s[v]); den += Double(a[v]) }
        return num / den
    }

    static var sphere: PolyMesh { Fixture.sphere(rings: 40, segments: 80) }

    @Test func inactiveIsOne() {
        let r = Self.run(Self.sphere, scale: 0.2, DensityOptions())
        #expect(r.sizes.allSatisfy { $0 == 1 })
    }

    @Test func sphereIsUniform() {
        var o = DensityOptions(); o.adaptive = 1
        let r = Self.run(Self.sphere, scale: 0.2, o)
        let lo = r.sizes.min()!, hi = r.sizes.max()!
        print("[density] sphere sizes \(lo)...\(hi)")
        #expect(hi / lo < 1.2)
    }

    @Test func torusInnerIsSmaller() {
        var o = DensityOptions(); o.adaptive = 1
        let poly = Fixture.torus(R: 1, r: 0.3, major: 96, minor: 48)
        let r = Self.run(poly, scale: 0.15, o)
        var inner = 0.0, outer = 0.0, ni = 0, no = 0
        for v in 0..<r.sizes.count {
            let p = r.mesh.position(Int32(v))
            let rho = (p.x * p.x + p.z * p.z).squareRoot()
            if rho < 0.8 { inner += Double(r.sizes[v]); ni += 1 }       // inner side: saddle, curvier
            else if rho > 1.2 { outer += Double(r.sizes[v]); no += 1 }
        }
        print("[density] torus inner \(inner / Double(ni)) outer \(outer / Double(no))")
        #expect(inner / Double(ni) < outer / Double(no))
    }

    @Test func bumpIsSmaller() {
        var poly = Self.sphere
        for v in 0..<(poly.positions.count / 3) {
            let p = SIMD3<Float>(poly.positions[v * 3], poly.positions[v * 3 + 1], poly.positions[v * 3 + 2])
            let d = length(p - SIMD3(0, 1, 0))
            if d < 0.5 { let k = 1 + 0.4 * powf(1 - d / 0.5, 2) * 0.5; poly.positions[v * 3 + 1] *= k }
        }
        var o = DensityOptions(); o.adaptive = 1
        let r = Self.run(poly, scale: 0.2, o)
        var a = 0.0, b = 0.0, na = 0, nb = 0
        for v in 0..<r.sizes.count {
            let y = r.mesh.position(Int32(v)).y
            if y > 1.05 { a += Double(r.sizes[v]); na += 1 } else if y < 0 { b += Double(r.sizes[v]); nb += 1 }
        }
        print("[density] bump \(a / Double(max(na, 1))) rest \(b / Double(nb))")
        #expect(na > 0 && a / Double(na) < b / Double(nb))
    }

    @Test func paintHalvesSizes() {
        var o = DensityOptions()
        o.gradation = 10     // let the stamp shape stay
        o.paint.append(SIMD3(0, 1, 0), radius: 0.5, factor: 4)
        let r = Self.run(Self.sphere, scale: 0.2, o)
        var inS = 0.0, outS = 0.0, ni = 0, no = 0
        for v in 0..<r.sizes.count {
            let d = length(r.mesh.position(Int32(v)) - SIMD3(0, 1, 0))
            if d < 0.15 { inS += Double(r.sizes[v]); ni += 1 } else if d > 1.0 { outS += Double(r.sizes[v]); no += 1 }
        }
        let ratio = (inS / Double(ni)) / (outS / Double(no))
        print("[density] paint ratio \(ratio), painted \(r.report.paintedVertices), norm \(Self.normalisation(r.mesh, r.sizes))")
        #expect(ratio > 0.4 && ratio < 0.65)
        #expect(abs(Self.normalisation(r.mesh, r.sizes) - 1) < 0.02)
        #expect(r.report.paintedVertices > 0)
    }

    @Test func maxRatioRespected() {
        var o = DensityOptions()
        o.paint.append(SIMD3(0, 1, 0), radius: 0.6, factor: 100)
        let r = Self.run(Self.sphere, scale: 0.2, o)
        print("[density] maxRatio \(r.report.maxSize / r.report.minSize) (limit \(o.maxRatio))")
        #expect(r.report.maxSize / r.report.minSize <= o.maxRatio * 1.01)
    }

    @Test func gradationRule() {
        var o = DensityOptions()
        o.gradation = 0.3
        o.maxRatio = 16
        o.paint.append(SIMD3(0, 1, 0), radius: 0.4, factor: 16)
        let scale: Float = 0.2
        let r = Self.run(Self.sphere, scale: scale, o)
        var worst: Float = 0
        for t in 0..<r.mesh.triangleSlots {
            for e in 0..<3 {
                let a = Int(r.mesh.tris[t * 3 + e]), b = Int(r.mesh.tris[t * 3 + (e + 1) % 3])
                let L = length(r.mesh.position(Int32(a)) - r.mesh.position(Int32(b)))
                // after normalisation sizes scale by a common factor, so the relative rule is scale-free
                worst = max(worst, r.sizes[a] - r.sizes[b] * (1 + o.gradation * L / scale))
            }
        }
        print("[density] gradation worst excess \(worst)")
        #expect(worst < 1e-3)
        #expect(r.sizes.max()! / r.sizes.min()! > 1.5)
    }

    @Test func thinSlabShrinks() {
        var poly = Self.sphere
        for v in 0..<(poly.positions.count / 3) { poly.positions[v * 3 + 2] *= 0.05 }
        var o = DensityOptions(); o.thickness = true
        let r = Self.run(poly, scale: 0.5, o)
        let nv = r.sizes.count
        print("[density] thin \(r.report.thinVertices)/\(nv), sizes \(r.report.minSize)...\(r.report.maxSize)")
        #expect(r.report.thinVertices > nv / 2)
    }

    @Test func perf100k() {
        let poly = Fixture.sphere(rings: 250, segments: 200)    // ≈100k triangles
        let m = TriMesh(poly)
        let idx = SurfaceIndex(positions: m.positions, triangles: m.tris)
        var o = DensityOptions(); o.adaptive = 1; o.thickness = true
        o.paint.append(SIMD3(0, 1, 0), radius: 0.4, factor: 4)
        let r = DensityField.compute(m, index: idx, scale: 0.05, options: o)
        print("[perf] density: \(m.liveTriangleCount) triangles, \(m.vertexCount) verts: \(String(format: "%.3f", r.report.seconds)) s, sizes \(r.report.minSize)...\(r.report.maxSize)")
        #expect(r.report.seconds < 2)
    }
}
