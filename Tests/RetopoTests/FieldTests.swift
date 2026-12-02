import Foundation
import simd
import Testing
@testable import Retopo

extension Fixture {
    /// Flat n x n quad grid in the xz plane (side `size`, centred), triangulated, normals +y, open boundary.
    static func grid(n: Int, size: Float) -> PolyMesh {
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

@Suite("Orientation field")
struct FieldTests {
    static func mesh(_ p: PolyMesh) -> TriMesh { TriMesh(p) }

    static func opts(sharp: Float = 0) -> FieldOptions {
        var o = FieldOptions(); o.sharpAngle = sharp; o.useGPU = false; return o
    }

    @Test func hierarchyInvariants() {
        let m = Self.mesh(Fixture.sphere(rings: 32, segments: 64))
        let h = FieldHierarchy.build(m, options: Self.opts())
        #expect(h.levels.count > 3)
        let area0 = h.levels[0].areas.reduce(0.0) { $0 + Double($1) }
        for (li, L) in h.levels.enumerated() {
            // adjacency symmetric with equal weights
            var symmetric = true
            for i in 0..<L.count {
                for k in Int(L.adjStart[i])..<Int(L.adjStart[i + 1]) {
                    let j = Int(L.adj[k])
                    var found = false
                    for kk in Int(L.adjStart[j])..<Int(L.adjStart[j + 1]) where Int(L.adj[kk]) == i {
                        found = abs(L.adjWeight[kk] - L.adjWeight[k]) <= 1e-4 * L.adjWeight[k]
                    }
                    if !found || j == i { symmetric = false }
                    if k > Int(L.adjStart[i]) && L.adj[k] <= L.adj[k - 1] { symmetric = false }
                }
            }
            #expect(symmetric, "level \(li) adjacency")
            // colours
            let colors = L.colorStart.count - 1
            var color = [Int](repeating: -1, count: L.count)
            for c in 0..<colors {
                var prev: Int32 = -1
                for idx in Int(L.colorStart[c])..<Int(L.colorStart[c + 1]) {
                    let v = L.colorOrder[idx]
                    color[Int(v)] = c
                    #expect(v > prev); prev = v
                }
            }
            #expect(L.colorOrder.count == L.count && !color.contains(-1), "level \(li) colorOrder permutation")
            var clash = false
            for i in 0..<L.count {
                for k in Int(L.adjStart[i])..<Int(L.adjStart[i + 1]) where color[Int(L.adj[k])] == color[i] { clash = true }
            }
            #expect(!clash, "level \(li) colouring")
            // area
            let area = L.areas.reduce(0.0) { $0 + Double($1) }
            #expect(abs(area - area0) <= 1e-3 * area0, "level \(li) area")
            // guide
            #expect(L.guide.count == L.count * 3 && L.guideWeight.count == L.count)
            var guideOK = true
            for v in 0..<L.count {
                let w = L.guideWeight[v]
                let g = SIMD3<Float>(L.guide[v * 3], L.guide[v * 3 + 1], L.guide[v * 3 + 2])
                if !(w >= 0 && w <= 1) { guideOK = false }
                if w > 0 ? abs(length(g) - 1) > 1e-3 : g != .zero { guideOK = false }
            }
            #expect(guideOK, "level \(li) guide")
            // maps
            if li < h.levels.count - 1 {
                let C = h.levels[li + 1]
                #expect(L.toCoarse.count == L.count && C.toFine.count == C.count * 2)
                var ok = true
                for f in 0..<L.count {
                    let c = Int(L.toCoarse[f])
                    if C.toFine[c * 2] != Int32(f) && C.toFine[c * 2 + 1] != Int32(f) { ok = false }
                }
                for c in 0..<C.count {
                    if C.toFine[c * 2] < 0 { ok = false }
                    for s in 0..<2 where C.toFine[c * 2 + s] >= 0 && L.toCoarse[Int(C.toFine[c * 2 + s])] != Int32(c) { ok = false }
                }
                #expect(ok, "level \(li) toCoarse/toFine")
            } else {
                #expect(L.toCoarse.isEmpty)
                #expect(L.count <= FieldOptions().coarsestVertices || h.levels.count == FieldHierarchy.maxLevels)
            }
        }
        #expect(h.levels[0].toFine.isEmpty)
        print("[info] field hierarchy sphere: levels \(h.levels.map { $0.count }), colors \(h.levels.map { $0.colorStart.count - 1 })")
    }

    @Test func sphere() {
        let m = Self.mesh(Fixture.sphere(rings: 32, segments: 64))
        let (f, r) = OrientationField.solve(m, options: Self.opts())
        print("[info] field sphere: +\(r.positiveSingularities) -\(r.negativeSingularities) meanEdgeAngle \(r.meanEdgeAngle) levels \(r.levels) colors \(r.colors)")
        #expect(f.singularity.count == m.triangleSlots)
        #expect(r.positiveSingularities - r.negativeSingularities == 8)
        #expect(r.positiveSingularities <= 10)
        #expect(r.meanEdgeAngle < 5)
    }

    @Test func torus() {
        let m = Self.mesh(Fixture.torus())
        let (_, r) = OrientationField.solve(m, options: Self.opts())
        print("[info] field torus: guided \(r.guidedVertices) +\(r.positiveSingularities) -\(r.negativeSingularities) meanEdgeAngle \(r.meanEdgeAngle)")
        #expect(r.positiveSingularities == r.negativeSingularities)
        #expect(r.positiveSingularities + r.negativeSingularities <= 4)
    }

    @Test func torusGuideAlignsWithRing() {
        let m = Self.mesh(Fixture.torus())
        let L = FieldHierarchy.build(m, options: Self.opts()).levels[0]
        var align = 0.0, weight = 0.0
        for v in 0..<L.count {
            let p = m.position(Int32(v))
            let eu = normalize(SIMD3<Float>(-p.z, 0, p.x))
            let n = SIMD3<Float>(L.normals[v * 3], L.normals[v * 3 + 1], L.normals[v * 3 + 2])
            let g = SIMD3<Float>(L.guide[v * 3], L.guide[v * 3 + 1], L.guide[v * 3 + 2])
            align += Double(max(abs(dot(g, eu)), abs(dot(cross(n, g), eu))))
            weight += Double(L.guideWeight[v])
        }
        align /= Double(L.count); weight /= Double(L.count)
        print("[info] field torus guide: alignment \(align), mean weight \(weight)")
        #expect(align > 0.98)
        #expect(weight > 0.15)   // confidence 1 × curvatureWeight 0.2
    }

    @Test func sphereGuideIsWeak() {
        let m = Self.mesh(Fixture.sphere(rings: 32, segments: 64))
        let L = FieldHierarchy.build(m, options: Self.opts()).levels[0]
        let w = L.guideWeight.reduce(0.0) { $0 + Double($1) } / Double(L.count)
        print("[info] field sphere guide mean weight \(w)")
        #expect(w < 0.2)
    }

    @Test func torusWithoutCurvature() {
        var o = Self.opts(); o.curvatureWeight = 0
        let (_, r) = OrientationField.solve(Self.mesh(Fixture.torus()), options: o)
        print("[info] field torus curvatureWeight 0: +\(r.positiveSingularities) -\(r.negativeSingularities) meanEdgeAngle \(r.meanEdgeAngle) guided \(r.guidedVertices)")
    }

    @Test func cube() {
        let m = Self.mesh(Fixture.triCube(8))
        let o = Self.opts(sharp: 40)
        let (f, r) = OrientationField.solve(m, options: o)
        print("[info] field cube: constrained \(r.constrainedVertices) feature vertices \(r.featureVertices) features \(r.featureEdges) +\(r.positiveSingularities) -\(r.negativeSingularities) meanEdgeAngle \(r.meanEdgeAngle)")
        #expect(r.constrainedVertices == 0)   // sharp edges are a soft guide; only boundaries are hard
        #expect(r.featureVertices == 84)
        #expect(r.featureEdges == 96)
        #expect(r.positiveSingularities == 8)
        #expect(r.negativeSingularities == 0)
        let L = FieldHierarchy.build(m, options: o).levels[0]
        var worst: Float = 0
        for v in 0..<L.count {
            if L.guideWeight[v] < 0.999 { continue }   // feature vertices carry featureWeight 1
            let c = SIMD3<Float>(L.guide[v * 3], L.guide[v * 3 + 1], L.guide[v * 3 + 2])
            let d = SIMD3<Float>(f.directions[v * 3], f.directions[v * 3 + 1], f.directions[v * 3 + 2])
            // angle to the nearest multiple of 90 degrees
            let ang = acos(min(1, abs(dot(c, d)))) * 180 / .pi
            worst = max(worst, min(ang, 90 - ang))
        }
        // Sharp edges are a soft pull (featureWeight 1), so vertices next to the corners bend a little.
        print("[info] field cube: feature deviation mean \(r.featureDeviation) worst \(worst)")
        #expect(r.featureDeviation < 1.5)
        #expect(worst < 12)
    }

    @Test func flatGrid() {
        let m = Self.mesh(Fixture.grid(n: 20, size: 2))
        let (f, r) = OrientationField.solve(m, options: Self.opts(sharp: 40))
        print("[info] field grid: +\(r.positiveSingularities) -\(r.negativeSingularities) meanEdgeAngle \(r.meanEdgeAngle) boundary \(r.boundaryEdges)")
        #expect(r.positiveSingularities == 0 && r.negativeSingularities == 0)
        #expect(r.meanEdgeAngle < 1)
        let s = sin(Float(1) * .pi / 180)
        var ok = true
        for v in 0..<m.vertexCount {
            let x = f.directions[v * 3], y = f.directions[v * 3 + 1], z = f.directions[v * 3 + 2]
            if abs(y) > s || min(abs(x), abs(z)) > s { ok = false }
        }
        #expect(ok)
    }

    @Test func openCylinder() {
        let m = Self.mesh(Fixture.openCylinder(rows: 20, segments: 48))
        let (_, r) = OrientationField.solve(m, options: Self.opts(sharp: 40))
        print("[info] field cylinder: +\(r.positiveSingularities) -\(r.negativeSingularities) meanEdgeAngle \(r.meanEdgeAngle) boundary \(r.boundaryEdges)")
        #expect(r.positiveSingularities == 0 && r.negativeSingularities == 0)
    }

    @Test func sharpNoiseIsFiltered() {
        let m = Self.mesh(Fixture.sphere(rings: 32, segments: 64))
        var o = Self.opts(sharp: 1)
        let (_, r1) = OrientationField.solve(m, options: o)
        print("[info] field sphere sharp 1: features \(r1.featureEdges) constrained \(r1.constrainedVertices)")
        o.minFeatureEdges = 1_000_000
        let (_, r2) = OrientationField.solve(m, options: o)
        #expect(r2.featureEdges == 0)
    }

    @Test func deterministicAndParallelEqualsSerial() {
        let m = Self.mesh(Fixture.sphere(rings: 128, segments: 256))
        let o = Self.opts()
        let h = FieldHierarchy.build(m, options: o)
        let big = (0..<(h.levels[0].colorStart.count - 1)).map { Int(h.levels[0].colorStart[$0 + 1] - h.levels[0].colorStart[$0]) }.max() ?? 0
        #expect(big > 4096)
        let init0 = OrientationField.initialDirections(h.levels[h.levels.count - 1], seed: o.seed)
        let par = OrientationField.solveCPU(h, initial: init0, options: o)
        let par2 = OrientationField.solveCPU(h, initial: init0, options: o)
        let ser = OrientationField.solveCPU(h, initial: init0, options: o, parallelThreshold: Int.max)
        #expect(par == par2)
        #expect(par == ser)
        let small = Self.mesh(Fixture.sphere(rings: 16, segments: 32))
        let a = OrientationField.solve(small, options: o).field
        let b = OrientationField.solve(small, options: o).field
        #expect(a == b)
    }

    @Test func timing() {
        let m = Self.mesh(Fixture.sphere(rings: 100, segments: 200))
        let (_, r) = OrientationField.solve(m, options: Self.opts())
        print(String(format: "[perf] field: %d verts, %d levels, hierarchy %.2f s, solve %.2f s", r.vertices, r.levels, r.hierarchySeconds, r.solveSeconds))
        #expect(r.solveSeconds < 20)
    }
}
