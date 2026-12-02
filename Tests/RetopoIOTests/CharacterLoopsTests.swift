import Foundation
import Render3D
import Retopo
import Testing
import simd
@testable import RetopoIO

@Suite struct CharacterLoopsTests {
    // MARK: test meshes

    struct Mesh { var positions: [Float] = []; var triangles: [Int32] = [] }

    /// UV sphere (poles on ±Y).
    static func sphere(radius: Float = 1, rings: Int = 64, segs: Int = 128) -> Mesh {
        var m = Mesh()
        for r in 0...rings {
            let th = Float.pi * Float(r) / Float(rings)
            for s in 0..<segs {
                let ph = 2 * Float.pi * Float(s) / Float(segs)
                m.positions += [radius * sin(th) * cos(ph), radius * cos(th), radius * sin(th) * sin(ph)]
            }
        }
        for r in 0..<rings {
            for s in 0..<segs {
                let a = Int32(r * segs + s), b = Int32(r * segs + (s + 1) % segs)
                let c = a + Int32(segs), d = b + Int32(segs)
                m.triangles += [a, c, b, b, c, d]
            }
        }
        return m
    }

    /// Open cylinder around the Y axis from y0 to y1 at (cx, cz).
    static func cylinder(radius: Float, y0: Float, y1: Float, cx: Float = 0, cz: Float = 0,
                         rings: Int = 8, segs: Int = 64) -> Mesh {
        var m = Mesh()
        for r in 0...rings {
            let y = y0 + (y1 - y0) * Float(r) / Float(rings)
            for s in 0..<segs {
                let ph = 2 * Float.pi * Float(s) / Float(segs)
                m.positions += [cx + radius * cos(ph), y, cz + radius * sin(ph)]
            }
        }
        for r in 0..<rings {
            for s in 0..<segs {
                let a = Int32(r * segs + s), b = Int32(r * segs + (s + 1) % segs)
                let c = a + Int32(segs), d = b + Int32(segs)
                m.triangles += [a, c, b, b, c, d]
            }
        }
        return m
    }

    /// Axis-aligned box with shared corner vertices.
    static func box(min lo: SIMD3<Float>, max hi: SIMD3<Float>) -> Mesh {
        var m = Mesh()
        for k in 0..<8 {
            m.positions += [k & 1 == 0 ? lo.x : hi.x, k & 2 == 0 ? lo.y : hi.y, k & 4 == 0 ? lo.z : hi.z]
        }
        let quads: [[Int32]] = [[0, 1, 3, 2], [4, 6, 7, 5], [0, 4, 5, 1], [2, 3, 7, 6], [0, 2, 6, 4], [1, 5, 7, 3]]
        for q in quads { m.triangles += [q[0], q[1], q[2], q[0], q[2], q[3]] }
        return m
    }

    static func merge(_ meshes: [Mesh]) -> Mesh {
        var out = Mesh()
        for m in meshes {
            let base = Int32(out.positions.count / 3)
            out.positions += m.positions
            out.triangles += m.triangles.map { $0 + base }
        }
        return out
    }

    // MARK: tests

    @Test func rayInvertsProjection() {
        let camera = Camera3D(position: SIMD3(1.2, 0.7, 5), target: SIMD3(0.1, 0.2, 0), fieldOfView: 20, near: 0.1, far: 50)
        let point = SIMD3<Float>(0.3, -0.25, 0.4)
        for (w, h) in [(1024, 1024), (640, 480), (300, 700)] {
            let uv = camera.project(point, aspect: Float(w) / Float(h))!
            let pixel = SIMD2<Float>(uv.x * Float(w), (1 - uv.y) * Float(h))
            let r = CharacterLoops.ray(camera: camera, pixel: pixel, width: w, height: h)
            let toPoint = point - r.origin
            let along = simd_dot(toPoint, r.direction)
            let miss = simd_length(toPoint - r.direction * along)
            #expect(simd_length(r.direction) > 0.9999 && simd_length(r.direction) < 1.0001)
            #expect(miss < 1e-3 * simd_length(toPoint), "\(w)x\(h) miss \(miss)")
        }
        // the image centre looks at the target
        let c = CharacterLoops.ray(camera: camera, pixel: SIMD2(512, 512), width: 1024, height: 1024)
        #expect(simd_length(c.direction - simd_normalize(camera.target - camera.position)) < 1e-5)
    }

    @Test func allHitsOnASphere() {
        let m = Self.sphere()
        let index = SurfaceIndex(positions: m.positions, triangles: m.triangles)
        let o = SIMD3<Float>(0.1, 0.2, 5), d = SIMD3<Float>(0, 0, -1)
        let hits = index.allHits(origin: o, direction: d)
        let half: Float = (1 - 0.1 * 0.1 - 0.2 * 0.2).squareRoot()
        #expect(hits.count == 2)
        if hits.count == 2 {
            #expect(abs(hits[0] - (5 - half)) < 3e-3)
            #expect(abs(hits[1] - (5 + half)) < 3e-3)
        }
        #expect(index.allHits(origin: o, direction: d, maxHits: 1).count == 1)
        #expect(index.allHits(origin: SIMD3(3, 0.2, 5), direction: d).isEmpty)
        // a ray through a vertex or edge still counts each crossing once
        let edge = index.allHits(origin: SIMD3(0, 0, 5), direction: d)
        #expect(edge.count == 2)
        // starting inside: only the exit
        #expect(index.allHits(origin: .zero, direction: d).count == 1)
    }

    @Test func sectionOfACylinder() {
        let r: Float = 0.7
        let m = Self.cylinder(radius: r, y0: -1, y1: 1)
        let loops = CharacterLoops.section(positions: m.positions, triangles: m.triangles,
                                           point: SIMD3(0, 0.13, 0), normal: SIMD3(0, 1, 0))
        #expect(loops.count == 1)
        if let loop = loops.first {
            let p = CharacterLoops.perimeter(loop)
            #expect(abs(p - 2 * .pi * r) < 0.02 * 2 * .pi * r, "perimeter \(p)")
        }
        // a slanted plane gives an ellipse, still one loop
        let slanted = CharacterLoops.section(positions: m.positions, triangles: m.triangles,
                                             point: .zero, normal: simd_normalize(SIMD3(0.3, 1, 0)))
        #expect(slanted.count == 1)
        // a plane missing the mesh gives nothing
        #expect(CharacterLoops.section(positions: m.positions, triangles: m.triangles,
                                       point: SIMD3(0, 5, 0), normal: SIMD3(0, 1, 0)).isEmpty)
    }

    @Test func ringPicksTheSmallestEnclosingLoop() {
        let scene = Self.merge([
            Self.box(min: SIMD3(-4, -1, -4), max: SIMD3(4, 1, 4)),
            Self.cylinder(radius: 0.5, y0: -2, y1: 2),
            Self.cylinder(radius: 0.3, y0: -2, y1: 2, cx: -2),
        ])
        let n = SIMD3<Float>(0, 1, 0)
        let loops = CharacterLoops.section(positions: scene.positions, triangles: scene.triangles, point: .zero, normal: n)
        #expect(loops.count == 3)
        func radius(of loop: [SIMD3<Float>]) -> Float { CharacterLoops.perimeter(loop) }
        let inner = CharacterLoops.ringAround(loops, centre: SIMD3(0.1, 0.4, 0), normal: n)
        #expect(inner != nil && abs(radius(of: inner!) - 2 * .pi * 0.5) < 0.05)
        let small = CharacterLoops.ringAround(loops, centre: SIMD3(-2, 0, 0.05), normal: n)
        #expect(small != nil && abs(radius(of: small!) - 2 * .pi * 0.3) < 0.05)
        let outer = CharacterLoops.ringAround(loops, centre: SIMD3(2, 0, 2), normal: n)
        #expect(outer != nil && abs(radius(of: outer!) - 32) < 0.01)
        #expect(CharacterLoops.ringAround(loops, centre: SIMD3(9, 0, 0), normal: n) == nil)
    }

    @Test func sectionTimingOnAHundredThousandTriangles() {
        let m = Self.cylinder(radius: 0.5, y0: 0, y1: 2, rings: 400, segs: 125)
        #expect(m.triangles.count / 3 == 100_000)
        let clock = ContinuousClock()
        var loops = [[SIMD3<Float>]]()
        let t = clock.measure {
            loops = CharacterLoops.section(positions: m.positions, triangles: m.triangles,
                                           point: SIMD3(0, 1.003, 0), normal: SIMD3(0, 1, 0))
        }
        let ms = Double(t.components.attoseconds) * 1e-15 + Double(t.components.seconds) * 1000
        print("[perf] section of 100k triangles: \(String(format: "%.2f", ms)) ms, \(loops.count) loop(s)")
        #expect(loops.count == 1)
        // and a sphere ray batch
        let s = Self.sphere(rings: 224, segs: 224)   // ~100k triangles
        let index = SurfaceIndex(positions: s.positions, triangles: s.triangles)
        let tr = clock.measure {
            for i in 0..<1000 {
                _ = index.allHits(origin: SIMD3(Float(i % 30) * 0.02 - 0.3, 0.1, 5), direction: SIMD3(0, 0, -1))
            }
        }
        print("[perf] 1000 allHits on \(s.triangles.count / 3) triangles: "
              + String(format: "%.2f", Double(tr.components.attoseconds) * 1e-15 + Double(tr.components.seconds) * 1000) + " ms")
    }

    @Test func eyeLoopLandsOnTheSurface() {
        let m = Self.sphere()
        let index = SurfaceIndex(positions: m.positions, triangles: m.triangles)
        let camera = Camera3D(position: SIMD3(0, 0, 4), target: .zero, fieldOfView: 20, near: 1, far: 10)
        // a flat almond: 60 × 26 pixels around (500, 520)
        let centre = SIMD2<Float>(500, 520)
        let contour: [SIMD2<Float>] = (0..<8).map { i in
            let a = 2 * Float.pi * Float(i) / 8
            return centre + SIMD2(30 * cos(a), 13 * sin(a))
        }
        for (scale, count) in [(Float(1.35), 24), (2.2, 24)] {
            let loop = CharacterLoops.scaledLoop(contour: contour, scale: scale, count: count, camera: camera,
                                                 width: 1024, height: 1024, index: index)
            #expect(loop?.count == count)
            guard let loop else { continue }
            for p in loop { #expect(abs(simd_length(p) - 1) < 3e-3, "off the sphere by \(simd_length(p) - 1)") }
            // roughly round in 3D: around the ring's mean, x extent ≈ 2 × scale × 30 px, y ≈ 2 × scale × 13 px
            let xs = loop.map(\.x), ys = loop.map(\.y)
            let wx = xs.max()! - xs.min()!, wy = ys.max()! - ys.min()!
            let pxToWorld = 2 * 3 * tan(Float(20) * .pi / 360) / 1024
            #expect(abs(wx - 2 * scale * 30 * pxToWorld) < 0.12 * wx)
            #expect(abs(wy - 2 * scale * 13 * pxToWorld) < 0.2 * wy)
        }
        // mostly missing the sphere: dropped
        let off = contour.map { $0 + SIMD2(-2500, 0) }
        #expect(CharacterLoops.scaledLoop(contour: off, scale: 1.35, count: 24, camera: camera,
                                          width: 1024, height: 1024, index: index) == nil)
    }

    @Test func resamplingKeepsTheShape() {
        let square: [SIMD2<Float>] = [SIMD2(0, 0), SIMD2(1, 0), SIMD2(1, 1), SIMD2(0, 1)]
        let r = CharacterLoops.resampleClosed(square, count: 8)
        #expect(r.count == 8)
        #expect(simd_length(r[1] - SIMD2<Float>(0.5, 0)) < 1e-5)
        #expect(simd_length(r[2] - SIMD2<Float>(1, 0)) < 1e-5)
        let open = CharacterLoops.resampleOpen([SIMD2<Float>(0, 0), SIMD2(1, 0), SIMD2(1, 1)], count: 5)
        #expect(open.count == 5)
        #expect(simd_length(open[0]) < 1e-6 && simd_length(open[4] - SIMD2<Float>(1, 1)) < 1e-5)
        #expect(simd_length(open[2] - SIMD2<Float>(1, 0)) < 1e-5)
    }

    /// Opt-in end-to-end run: AISTUDIO_LOOPS_GLB = a .glb, AISTUDIO_LOOPS_DEBUG = a folder for the debug images.
    @Test func findsLoopsOnAModel() throws {
        guard let path = ProcessInfo.processInfo.environment["AISTUDIO_LOOPS_GLB"] else { return }
        var options = LoopOptions()
        if let dir = ProcessInfo.processInfo.environment["AISTUDIO_LOOPS_DEBUG"] {
            options.debugDirectory = URL(fileURLWithPath: dir, isDirectory: true)
        }
        let found = try CharacterLoops.find(model: URL(fileURLWithPath: path), options: options)
        print("[loops] \(path)")
        print("[loops] face \(found.faceFound) body \(found.bodyFound) views \(found.views) "
              + String(format: "%.2f s", found.seconds))
        print("[loops] labels: \(found.guides.labels)")
        print("[loops] landmarks: \(found.landmarks.keys.sorted())")
        #expect(found.guides.start.count == found.guides.count + 1)
    }
}
