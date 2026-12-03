import Testing
import Foundation
import simd
@testable import Retopo

@Suite("Cage pick")
struct CagePickTests {
    static let viewport = SIMD2<Float>(800, 600)

    /// Perspective camera at (0, 0, 5) looking down -z; Metal clip z in 0...1.
    static func viewProjection() -> simd_float4x4 {
        let near: Float = 0.1, far: Float = 100, fovy: Float = .pi / 3, aspect: Float = 800 / 600
        let ys = 1 / tan(fovy / 2), xs = ys / aspect
        let proj = simd_float4x4(columns: (
            SIMD4(xs, 0, 0, 0), SIMD4(0, ys, 0, 0),
            SIMD4(0, 0, far / (near - far), -1), SIMD4(0, 0, far * near / (near - far), 0)))
        var view = matrix_identity_float4x4
        view.columns.3 = SIMD4(0, 0, -5, 1)
        return proj * view
    }

    /// 4 x 4 quads, x and y in -2...2, z = 0.
    static func grid() -> PolyMesh {
        var m = PolyMesh()
        for j in 0...4 { for i in 0...4 { m.positions += [Float(i - 2), Float(j - 2), 0] } }
        for j in 0..<4 { for i in 0..<4 {
            let a = Int32(j * 5 + i)
            m.appendFace([a, a + 1, a + 6, a + 5])
        } }
        return m
    }

    static func screenPoint(_ m: PolyMesh, _ v: Int) -> SIMD2<Float> {
        let p = CagePick.project(m.positions, viewProjection: viewProjection(), viewport: viewport)
        return SIMD2(p.xy[v * 2], p.xy[v * 2 + 1])
    }

    @Test func projectsToCentre() {
        let p = CagePick.project([0, 0, 0, 0, 0, 10], viewProjection: Self.viewProjection(), viewport: Self.viewport)
        #expect(abs(p.xy[0] - 400) < 1e-3 && abs(p.xy[1] - 300) < 1e-3)
        #expect(p.onScreen == [true, false])   // behind the camera
    }

    @Test func yIsUp() {
        let p = CagePick.project([0, 1, 0], viewProjection: Self.viewProjection(), viewport: Self.viewport)
        #expect(p.xy[1] > 300)
    }

    @Test func nearestVertexAndRadius() {
        let m = Self.grid(), vp = Self.viewProjection()
        let target = 12   // (0, 0)
        let at = Self.screenPoint(m, target) + SIMD2(3, -2)
        let hit = CagePick.nearestVertex(m, at: at, radius: 10, viewProjection: vp, viewport: Self.viewport) { _ in true }
        #expect(hit == Int32(12))
        let miss = CagePick.nearestVertex(m, at: SIMD2(5, 5), radius: 10, viewProjection: vp, viewport: Self.viewport) { _ in true }
        #expect(miss == nil)
        _ = target
    }

    @Test func visibilityFallsThroughToNext() {
        let m = Self.grid(), vp = Self.viewProjection()
        let at = Self.screenPoint(m, 12) + SIMD2(1, 0)
        var asked = [Int32]()
        let hit = CagePick.nearestVertex(m, at: at, radius: 200, viewProjection: vp, viewport: Self.viewport) { id in
            asked.append(id); return id != 12
        }
        #expect(asked.first == 12 && asked.count == 2)
        #expect(hit == asked[1] && hit != 12)
        #expect(CagePick.nearestVertex(m, at: at, radius: 200, viewProjection: vp, viewport: Self.viewport) { _ in false } == nil)
    }

    @Test func faceUnderPoint() {
        let m = Self.grid(), vp = Self.viewProjection()
        // centre of face (2, 1): x 0...1, y -1...0 -> centroid (0.5, -0.5)
        let a = Self.screenPoint(m, 1 * 5 + 2), b = Self.screenPoint(m, 2 * 5 + 3)
        let f = CagePick.face(m, at: (a + b) / 2, viewProjection: vp, viewport: Self.viewport) { _ in true }
        #expect(f == Int32(1 * 4 + 2))
        #expect(CagePick.face(m, at: SIMD2(2, 2), viewProjection: vp, viewport: Self.viewport) { _ in true } == nil)
        #expect(CagePick.face(m, at: (a + b) / 2, viewProjection: vp, viewport: Self.viewport) { _ in false } == nil)
    }

    @Test func nearerFaceWins() {
        var m = Self.grid()
        // a second, nearer copy of face 0 shifted toward the camera
        let base = Int32(m.vertexCount)
        for v in [0, 1, 6, 5] { let p = m.position(v); m.positions += [p.x, p.y, 1] }
        m.appendFace([base, base + 1, base + 2, base + 3])
        let at = (Self.screenPoint(m, 0) + Self.screenPoint(m, 6)) / 2
        let f = CagePick.face(m, at: at, viewProjection: Self.viewProjection(), viewport: Self.viewport) { _ in true }
        #expect(f == Int32(16))
    }

    @Test func verticesInRect() {
        let m = Self.grid(), vp = Self.viewProjection()
        let lo = Self.screenPoint(m, 6) - SIMD2(1, 1), hi = Self.screenPoint(m, 18) + SIMD2(1, 1)
        let ids = CagePick.vertices(m, inRect: lo, hi, viewProjection: vp, viewport: Self.viewport) { _ in true }
        #expect(ids.count == 9)
        let some = CagePick.vertices(m, inRect: lo, hi, viewProjection: vp, viewport: Self.viewport) { $0 % 2 == 0 }
        #expect(some.count == 5)
        #expect(CagePick.vertices(m, inRect: SIMD2(0, 0), SIMD2(800, 600), viewProjection: vp, viewport: Self.viewport) { _ in true }.count == 25)
    }
}
