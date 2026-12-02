import Foundation
import Testing
import simd
@testable import Retopo

@Suite struct GuideTests {
    /// A circle on the unit sphere: the cut by a plane with unit normal `axis` at distance `h` from the centre.
    static func sphereCircle(axis: SIMD3<Float>, h: Float, points: Int = 48) -> [SIMD3<Float>] {
        let n = normalize(axis)
        let u = normalize(cross(n, abs(n.y) < 0.9 ? SIMD3<Float>(0, 1, 0) : SIMD3<Float>(1, 0, 0)))
        let v = cross(n, u)
        let r = (1 - h * h).squareRoot()
        return (0..<points).map { k in
            let a = Float(k) / Float(points) * 2 * .pi
            return n * h + (u * cos(a) + v * sin(a)) * r
        }
    }

    @Test func curvesEditAndCode() throws {
        var g = GuideCurves()
        g.append([SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(1, 1, 0)], closed: true, label: "a")
        g.append([SIMD3(2, 0, 0), SIMD3(3, 0, 0)], closed: false)
        g.append([SIMD3(9, 9, 9)], closed: false)               // too short: ignored
        g.append([SIMD3(4, 0, 0), SIMD3(5, 0, 0)], closed: false, label: "c")
        #expect(g.count == 3 && g.pointCount == 7)
        let back = try JSONDecoder().decode(GuideCurves.self, from: JSONEncoder().encode(g))
        #expect(back == g)
        g.remove(1)
        #expect(g.count == 2 && g.labels == ["a", "c"] && g.curve(1) == [SIMD3(4, 0, 0), SIMD3(5, 0, 0)])
        g.filter { $0 != "a" }
        #expect(g.count == 1 && g.start == [0, 2])
        let broken = try JSONDecoder().decode(GuideCurves.self, from: Data(#"{"points":[1,2],"start":[0,5],"closed":[true]}"#.utf8))
        #expect(broken.isEmpty)
    }

    @Test func nearestSegment() {
        var g = GuideCurves()
        g.append([SIMD3(0, 0, 0), SIMD3(1, 0, 0)], closed: false)
        let lines = GuideLines(g, spacing: 0.1, cell: 0.3)
        #expect(lines.segmentCount == 10)
        let hit = lines.nearest(SIMD3(0.55, 0.2, 0), radius: 0.3)
        #expect(hit != nil && abs(hit!.distance - 0.2) < 1e-5 && abs(hit!.point.x - 0.55) < 1e-5)
        #expect(lines.nearest(SIMD3(0.5, 0.31, 0), radius: 0.3) == nil)
    }

    /// A tilted loop on a sphere is not a natural edge loop; with it as a guide the remesh puts quad edges along it.
    @Test func remeshFollowsALoop() {
        let sphere = Fixture.sphere(rings: 48, segments: 72)
        var guides = GuideCurves()
        guides.append(Self.sphereCircle(axis: SIMD3(0.5, 0.8, 0.3), h: 0.45), closed: true)
        guides.append(Self.sphereCircle(axis: SIMD3(-0.7, 0.1, 0.7), h: 0.75, points: 24), closed: true)   // small, eye-sized
        var o = RemeshOptions()
        o.targetFaces = 1500
        o.field.useGPU = false
        let t0 = Date()
        let (plain, rp) = QuadRemesher.remesh(sphere, options: o)
        let plainFit = GuideField.alignment(plain, guides: guides, scale: rp.scale)
        o.guides = guides
        let t1 = Date()
        let (guided, rg) = QuadRemesher.remesh(sphere, options: o)
        let t2 = Date()
        print(String(format: "[perf] remesh plain %.2f s, guided %.2f s; coverage %.2f → %.2f, distance %.3f → %.3f; guided vertices %d, line vertices %d, faces %d",
                     t1.timeIntervalSince(t0), t2.timeIntervalSince(t1), plainFit.coverage, rg.guideCoverage,
                     plainFit.distance, rg.guideDistance, rg.guidedVertices, rg.position.lineVertices, guided.faceCount))
        for c in 0..<guides.count {
            var one = GuideCurves(); one.append(guides.curve(c), closed: true)
            let f = GuideField.alignment(guided, guides: one, scale: rg.scale)
            print(String(format: "[info] curve %d coverage %.2f distance %.3f", c, f.coverage, f.distance))
        }
        #expect(rg.guideCurves == 2 && rg.guidedVertices > 100 && rg.position.lineVertices > 20)
        #expect(rg.guideCoverage > 0.85)
        #expect(rg.guideCoverage > plainFit.coverage + 0.3)
        #expect(abs(guided.faceCount - 1500) < 300)
        // still all quads and closed
        var und = [UInt64: Int]()
        for f in 0..<guided.faceCount {
            #expect(guided.faceSize(f) == 4)
            let s = Int(guided.faceStart[f]), e = Int(guided.faceStart[f + 1])
            for k in s..<e {
                let a = guided.faceVerts[k], b = guided.faceVerts[k + 1 == e ? s : k + 1]
                und[UInt64(UInt32(min(a, b))) << 32 | UInt64(UInt32(max(a, b))), default: 0] += 1
            }
        }
        #expect(und.values.allSatisfy { $0 == 2 })
    }

    /// With symmetry, a loop drawn on one side also shapes the other (mirrored), and the result stays symmetric.
    @Test func guidesWithSymmetry() {
        let egg = SymmetryTests.leaningEgg()
        var guides = GuideCurves()
        // a loop on the +x side only (the egg is symmetric about x = 0.2)
        let c = Self.sphereCircle(axis: SIMD3(1, 0.2, 0.4), h: 0.7, points: 32).map { $0 + SIMD3<Float>(0.2, 0, 0) }
        var o = RemeshOptions()
        o.targetFaces = 1200
        o.autoSymmetry = true
        o.field.useGPU = false
        // put the circle on the egg's surface first (the egg is a deformed sphere)
        let tm = TriMesh(egg)
        let idx = SurfaceIndex(positions: tm.positions, triangles: tm.tris)
        let flat = c.flatMap { [$0.x, $0.y, $0.z] }
        let on = idx.closestPoints(flat).points
        guides.append((0..<c.count).map { SIMD3(on[$0 * 3], on[$0 * 3 + 1], on[$0 * 3 + 2]) }, closed: true)
        o.guides = guides
        let (m, r) = QuadRemesher.remesh(egg, options: o)
        print(String(format: "[info] symmetric guided: %d faces, coverage %.2f, seam %d", m.faceCount, r.guideCoverage, r.seamVertices))
        #expect(r.symmetry == .x)
        #expect(r.guideCoverage > 0.8)
        // the mirrored loop is followed too
        var mirrored = GuideCurves()
        mirrored.append(guides.curve(0).map { SIMD3(2 * r.symmetryOffset - $0.x, $0.y, $0.z) }, closed: true)
        let fit = GuideField.alignment(m, guides: mirrored, scale: r.scale)
        #expect(fit.coverage > 0.8)
    }
}
