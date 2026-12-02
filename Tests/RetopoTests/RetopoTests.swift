import Foundation
import Testing
@testable import Retopo

@Suite("Retopo")
struct RetopoTests {
    @Test func objRoundTrip() throws {
        var m = Fixture.quadCube(2)
        m.appendFace([0, 1, 2])
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("retopo-\(UUID().uuidString).obj")
        defer { try? FileManager.default.removeItem(at: url) }
        try OBJ.write(m, to: url)
        let r = try OBJ.read(url)
        #expect(r.faceStart == m.faceStart)
        #expect(r.faceVerts == m.faceVerts)
        #expect(r.positions.count == m.positions.count)
        for i in 0..<m.positions.count { #expect(abs(r.positions[i] - m.positions[i]) < 1e-6) }
    }

    @Test func objTokensAndNegativeIndices() throws {
        let text = """
        # comment
        v 0 0 0
        v 1.5e0 0 0
        v 1 -1.25 0
        v 0 1 0
        vt 0 0
        vn 0 0 1
        f 1/1/1 2/1/1 3/1/1
        f 1//1 3//1 4//1
        f -4 -3 -2 -1
        o ignored
        """
        let m = try OBJ.parse(text)
        #expect(m.vertexCount == 4)
        #expect(m.faceCount == 3)
        #expect(m.faceVerts == [0, 1, 2, 0, 2, 3, 0, 1, 2, 3])
        #expect(m.position(1).x == 1.5)
        #expect(m.position(2).y == -1.25)
        #expect(throws: RetopoError.self) { try OBJ.parse("v 1 2\n") }
        #expect(throws: RetopoError.self) { try OBJ.parse("v 0 0 0\nf 1 2 3\n") }
    }

    @Test func weldExact() {
        let n = 4
        let split = Fixture.splitCube(n)
        #expect(split.vertexCount == 6 * n * n * 4)
        let w = split.welded()
        #expect(w.faceCount == 6 * n * n)
        #expect(w.vertexCount == 6 * n * n + 2)
        #expect(EdgeTable(w).boundaryEdges == 0)
    }

    @Test func weldTolerance() {
        let n = 4
        let split = Fixture.splitCube(n, jitter: 1e-6)
        #expect(split.welded().vertexCount > 6 * n * n + 2)
        let w = split.welded(tolerance: 1e-5)
        #expect(w.vertexCount == 6 * n * n + 2)
        #expect(w.faceCount == 6 * n * n)
    }

    @Test func weldDropsDegenerateFaces() {
        var m = PolyMesh(positions: [0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 0, 5, 5, 5])
        m.appendFace([0, 1, 2])
        m.appendFace([0, 3, 1, 3])   // collapses to 2 distinct vertices after the weld
        let w = m.welded()
        #expect(w.faceCount == 1)
        #expect(w.vertexCount == 3)
    }

    @Test func edgeTableCube() {
        let n = 3
        let m = Fixture.quadCube(n)
        let e = EdgeTable(m)
        #expect(e.boundaryEdges == 0)
        #expect(e.nonManifoldEdges == 0)
        var threes = 0
        for v in 0..<m.vertexCount {
            let p = m.position(v)
            let corner = abs(p.x) == 1 && abs(p.y) == 1 && abs(p.z) == 1
            if corner { #expect(e.valence[v] == 3); threes += 1 } else { #expect(e.valence[v] == 4) }
        }
        #expect(threes == 8)

        // remove one face: its 4 sides become boundary
        var open = PolyMesh(positions: m.positions)
        for f in 1..<m.faceCount {
            open.appendFace(Array(m.faceVerts[Int(m.faceStart[f])..<Int(m.faceStart[f + 1])]))
        }
        #expect(EdgeTable(open).boundaryEdges == 4)
    }

    @Test func scoreCubeAgainstItself() {
        let cube = Fixture.quadCube(4)
        let s = Metrics.score(cube, source: cube)
        #expect(s.poles == 8)
        #expect(s.quads == 96 && s.faces == 96 && s.triangles == 0 && s.otherFaces == 0)
        #expect(s.vertices == 98)
        #expect(s.meanError < 1e-4 && s.worstError < 1e-4)
        #expect(abs(s.areaRatio - 1) < 1e-9)
        #expect(s.sliverPercent == 0)
        #expect(s.folds == 0)
        #expect(s.boundaryEdges == 0 && s.nonManifoldEdges == 0)
        #expect(abs(s.minAngleP1 - 90) < 0.01)
        #expect(abs(s.poleShare - 8.0 / 98.0 * 100) < 1e-9)
    }

    @Test func scoreCubeAgainstSphere() {
        let cube = Fixture.quadCube(6)
        let sphere = Fixture.sphere(rings: 40, segments: 80)
        var o = ScoreOptions(); o.samples = 8_000
        let s = Metrics.score(cube, source: sphere, options: o)
        #expect(s.meanError > 0.5 && s.meanError < 15)
        #expect(s.worstError > 10 && s.worstError < 30)
        #expect(s.areaRatio > 1.2 && s.areaRatio < 2)
        #expect(Metrics.score(cube, source: sphere, options: o) == s)   // deterministic
    }

    @Test func sliverAndFold() {
        let rect = PolyMesh(positions: [0, 0, 0, 1, 0, 0, 1, 0.1, 0, 0, 0.1, 0], faceStart: [0, 4], faceVerts: [0, 1, 2, 3])
        var o = ScoreOptions(); o.samples = 200
        let s = Metrics.score(rect, source: rect, options: o)
        #expect(s.quads == 1 && s.sliverPercent == 100)

        let sq = PolyMesh(positions: [0, 0, 0, 1, 0, 0, 1, 1, 0, 0, 1, 0], faceStart: [0, 4], faceVerts: [0, 1, 2, 3])
        #expect(Metrics.score(sq, source: sq, options: o).sliverPercent == 0)

        var fold = PolyMesh(positions: [0, 0, 0, 1, 0, 0, 1, 1, 0, 0, 1, 0, 2, 1, 0, 2, 0, 0])
        fold.appendFace([0, 1, 2, 3])
        fold.appendFace([2, 4, 5, 1])
        let f = Metrics.score(fold, source: fold, options: o)
        #expect(f.folds == 1)
        #expect(f.boundaryEdges == 6)

        var flat = fold
        flat.faceVerts.replaceSubrange(4..<8, with: [1, 5, 4, 2])   // consistent orientation
        #expect(Metrics.score(flat, source: flat, options: o).folds == 0)
    }

    @Test func closestDistancesMatchBruteForce() {
        let sphere = Fixture.sphere(rings: 24, segments: 48)
        let tris = sphere.triangulated()
        let index = SurfaceIndex(positions: sphere.positions, triangles: tris)
        var rng = SplitMix64(seed: 7)
        var pts = [Float](repeating: 0, count: 6000)
        for i in 0..<pts.count { pts[i] = (rng.nextFloat() - 0.5) * 3 }
        let fast = index.closestDistances(pts)
        let both = index.closestPoints(pts)
        #expect(both.distances == fast)
        for i in 0..<2000 {
            let p = SIMD3<Float>(pts[i * 3], pts[i * 3 + 1], pts[i * 3 + 2])
            var best = Float.infinity
            for t in 0..<(tris.count / 3) {
                let q = SurfaceIndex.closestOnTriangle(p, sphere.position(Int(tris[t * 3])),
                                                       sphere.position(Int(tris[t * 3 + 1])),
                                                       sphere.position(Int(tris[t * 3 + 2])))
                let d = q - p
                best = min(best, (d * d).sum().squareRoot())
            }
            #expect(abs(best - fast[i]) < 1e-5)
            let c = SIMD3<Float>(both.points[i * 3], both.points[i * 3 + 1], both.points[i * 3 + 2])
            #expect(abs((c - p).x * (c - p).x + (c - p).y * (c - p).y + (c - p).z * (c - p).z - best * best) < 1e-4)
        }
    }

    @Test func samplingIsAreaWeightedAndDeterministic() {
        let cube = Fixture.triCube(2)
        let a = Sampling.uniformPoints(positions: cube.positions, triangles: cube.triangulated(), count: 500, seed: 3)
        let b = Sampling.uniformPoints(positions: cube.positions, triangles: cube.triangulated(), count: 500, seed: 3)
        #expect(a == b)
        #expect(abs(Sampling.area(positions: cube.positions, triangles: cube.triangulated()) - 24) < 1e-4)
        // every sample lies on the cube surface: max |coordinate| == 1
        for i in 0..<500 {
            let m = max(abs(a[i * 3]), abs(a[i * 3 + 1]), abs(a[i * 3 + 2]))
            #expect(abs(m - 1) < 1e-5)
        }
    }

    @Test func performance() throws {
        let sphere = Fixture.sphere(rings: 100, segments: 200)
        let quads = Fixture.quadCube(50)
        #expect(sphere.faceCount > 39_000 && quads.faceCount == 15_000)
        let t0 = Date()
        let s = Metrics.score(quads, source: sphere)
        let ms = Date().timeIntervalSince(t0) * 1000
        print("[perf] retopo score 40k tris vs 15k quads: \(Int(ms)) ms")
        #expect(ms < 16000)   // Debug, and loose: other timing tests run alongside
        #expect(s.quads == 15_000)

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("retopo-perf-\(UUID().uuidString).obj")
        defer { try? FileManager.default.removeItem(at: url) }
        try OBJ.write(quads, to: url)
        let t1 = Date()
        let r = try OBJ.read(url)
        let ms2 = Date().timeIntervalSince(t1) * 1000
        print("[perf] OBJ read 15k quads: \(Int(ms2)) ms")
        #expect(ms2 < 1000)
        #expect(r.faceCount == 15_000)
    }
}
