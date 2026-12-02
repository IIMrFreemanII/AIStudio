import Foundation
import simd
import Testing
@testable import Retopo

@Suite("Orientation field GPU")
struct FieldGPUTests {
    static func opts(sharp: Float = 40) -> FieldOptions {
        var o = FieldOptions(); o.sharpAngle = sharp; o.useGPU = false; return o
    }

    @Test func paramsLayout() {
        #expect(MemoryLayout<FieldSmoothParams>.size == 16 && MemoryLayout<FieldSmoothParams>.stride == 16)
        #expect(MemoryLayout<FieldProlongParams>.size == 16 && MemoryLayout<FieldProlongParams>.stride == 16)
    }

    /// Angle (degrees) between two 4-fold directions: the best of the four rotations.
    static func angle(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ n: SIMD3<Float>) -> Float {
        let a1 = cross(n, a)
        let d = max(abs(dot(a, b)), abs(dot(a1, b)))
        return acos(min(1, d)) * 180 / .pi
    }

    @Test(arguments: ["sphere", "torus", "triCube"])
    func gpuMatchesCPU(_ name: String) {
        let poly: PolyMesh
        switch name {
        case "sphere": poly = Fixture.sphere(rings: 32, segments: 64)
        case "torus": poly = Fixture.torus()
        default: poly = Fixture.triCube(8)
        }
        let m = TriMesh(poly)
        var o = Self.opts()
        // The sphere is isotropic, so its curvature guide is noise and the guided solve is chaotic: the CPU against
        // itself with a 1e-6 nudge differs as much as the GPU does. Compare it exactly without the guide; the guided
        // sphere is checked statistically in solveUsesGPU.
        if name == "sphere" { o.curvatureWeight = 0 }
        let h = FieldHierarchy.build(m, options: o)
        let top = h.levels[h.levels.count - 1]
        let initial = OrientationField.initialDirections(top, seed: o.seed)
        let cpu = OrientationField.solveCPU(h, initial: initial, options: o)
        guard let gpu = FieldGPU.solve(h, initial: initial, options: o) else {
            print("[skip] no GPU for \(name)"); return
        }
        let L = h.levels[0]
        #expect(gpu.count == cpu.count)
        var angles = [Float]()
        for v in 0..<L.count {
            let n = SIMD3<Float>(L.normals[v * 3], L.normals[v * 3 + 1], L.normals[v * 3 + 2])
            let a = SIMD3<Float>(cpu[v * 3], cpu[v * 3 + 1], cpu[v * 3 + 2])
            let b = SIMD3<Float>(gpu[v * 3], gpu[v * 3 + 1], gpu[v * 3 + 2])
            angles.append(Self.angle(a, b, n))
        }
        let within = angles.filter { $0 <= 0.5 }.count
        let frac = Double(within) / Double(max(angles.count, 1))
        let maxA = angles.max() ?? 0
        print("[gpu] \(name): \(L.count) verts, \(String(format: "%.3f", frac * 100))% within 0.5 deg, max \(maxA) deg")
        #expect(frac >= 0.99)
        #expect(maxA <= 5)
        let sc = OrientationField.singularities(m, normals: L.normals, directions: cpu)
        let sg = OrientationField.singularities(m, normals: L.normals, directions: gpu)
        func counts(_ s: [Int8]) -> (Int, Int) { (s.filter { $0 == 1 }.count, s.filter { $0 == 3 }.count) }
        print("[gpu] \(name): singularities cpu \(counts(sc)) gpu \(counts(sg))")
        #expect(counts(sc) == counts(sg))
    }

    @Test(arguments: ["sphere", "torus"])
    func solveUsesGPU(_ name: String) {
        let m = TriMesh(name == "sphere" ? Fixture.sphere(rings: 32, segments: 64) : Fixture.torus())
        var og = Self.opts(); og.useGPU = true
        let oc = Self.opts()
        let g = OrientationField.solve(m, options: og)
        let c = OrientationField.solve(m, options: oc)
        if !g.report.gpu { print("[skip] no GPU"); return }
        #expect(g.report.gpu && !c.report.gpu)
        #expect(g.report.positiveSingularities == c.report.positiveSingularities)
        #expect(g.report.negativeSingularities == c.report.negativeSingularities)
        print("[gpu] \(name) solve: mean angle gpu \(g.report.meanEdgeAngle) cpu \(c.report.meanEdgeAngle)")
        #expect(abs(g.report.meanEdgeAngle - c.report.meanEdgeAngle) < 0.3)
    }

    @Test func timing() {
        let m = TriMesh(Fixture.sphere(rings: 200, segments: 400))
        let o = Self.opts()
        let h = FieldHierarchy.build(m, options: o)
        let top = h.levels[h.levels.count - 1]
        let initial = OrientationField.initialDirections(top, seed: o.seed)
        let c0 = Date()
        _ = OrientationField.solveCPU(h, initial: initial, options: o)
        let cpuS = Date().timeIntervalSince(c0)
        guard FieldGPU.solve(h, initial: initial, options: o) != nil else { print("[skip] no GPU"); return }   // warm-up
        let g0 = Date()
        _ = FieldGPU.solve(h, initial: initial, options: o)
        let gpuS = Date().timeIntervalSince(g0)
        print("[perf] field gpu: \(h.levels[0].count) verts, \(h.levels.count) levels, cpu \(String(format: "%.3f", cpuS)) s, gpu \(String(format: "%.3f", gpuS)) s")
        #expect(gpuS < 10)
    }
}
