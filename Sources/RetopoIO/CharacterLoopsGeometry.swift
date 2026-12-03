import Foundation
import Render3D
import Retopo
import simd

/// The geometry under CharacterLoops: pixel rays, plane sections and polyline resampling. Flat arrays and batch
/// loops; nothing here allocates per triangle.
extension CharacterLoops {
    // MARK: rays

    /// The world ray through `pixel` of a `width` × `height` image drawn by `camera`: continuous pixel coordinates from
    /// the top-left, y down (so the centre of pixel (i, j) is (i + 0.5, j + 0.5), and a Vision point with normalised
    /// (nx, ny) from the bottom-left is (nx × width, (1 − ny) × height)). Exactly inverts `Camera3D.project`.
    /// The direction is a unit vector.
    static func ray(camera: Camera3D, pixel: SIMD2<Float>, width: Int, height: Int)
        -> (origin: SIMD3<Float>, direction: SIMD3<Float>) {
        let aspect = Float(width) / Float(height)
        let proj = camera.projectionMatrix(aspect: aspect)
        let ndcX = pixel.x / Float(width) * 2 - 1
        let ndcY = 1 - pixel.y / Float(height) * 2
        // view space: x = ndcX / xs, y = ndcY / ys at depth 1 along −Z
        let dView = SIMD4<Float>(ndcX / proj[0][0], ndcY / proj[1][1], -1, 0)
        let inv = camera.viewMatrix.inverse
        let d = inv * dView
        return (camera.position, simd_normalize(SIMD3(d.x, d.y, d.z)))
    }

    // MARK: resampling

    /// `count` points evenly by arc length along the closed polygon `pts`, starting at its first point.
    static func resampleClosed<V: SIMD>(_ pts: [V], count: Int) -> [V] where V.Scalar == Float {
        guard pts.count >= 2, count > 0 else { return pts }
        return resample(pts, count: count, closed: true)
    }

    /// `count` points evenly by arc length along the open polyline `pts`, first and last point included.
    static func resampleOpen<V: SIMD>(_ pts: [V], count: Int) -> [V] where V.Scalar == Float {
        guard pts.count >= 2, count >= 2 else { return pts }
        return resample(pts, count: count, closed: false)
    }

    private static func resample<V: SIMD>(_ pts: [V], count: Int, closed: Bool) -> [V] where V.Scalar == Float {
        let n = pts.count
        let segs = closed ? n : n - 1
        var cum = [Float](repeating: 0, count: segs + 1)
        for i in 0..<segs {
            let d = pts[(i + 1) % n] - pts[i]
            cum[i + 1] = cum[i] + (d * d).sum().squareRoot()
        }
        let total = cum[segs]
        guard total > 0 else { return Array(repeating: pts[0], count: count) }
        var out = [V](); out.reserveCapacity(count)
        var s = 0
        let step = closed ? total / Float(count) : total / Float(count - 1)
        for k in 0..<count {
            let target = min(step * Float(k), total)
            while s < segs - 1 && cum[s + 1] < target { s += 1 }
            let len = cum[s + 1] - cum[s]
            let t = len > 0 ? (target - cum[s]) / len : 0
            let a = pts[s], b = pts[(s + 1) % n]
            out.append(a + (b - a) * min(max(t, 0), 1))
        }
        return out
    }

    /// Perimeter of a closed 3D polygon.
    static func perimeter(_ pts: [SIMD3<Float>]) -> Float {
        var sum: Float = 0
        for i in 0..<pts.count { sum += simd_length(pts[(i + 1) % pts.count] - pts[i]) }
        return sum
    }

    // MARK: pixels to the surface

    /// Casts each pixel onto the surface (nearest hit). Points whose ray misses are left out; `missed` counts them.
    static func castPixels(_ pixels: [SIMD2<Float>], camera: Camera3D, width: Int, height: Int,
                           index: SurfaceIndex) -> (points: [SIMD3<Float>], missed: Int) {
        var out = [SIMD3<Float>](); out.reserveCapacity(pixels.count)
        var missed = 0
        for px in pixels {
            let r = ray(camera: camera, pixel: px, width: width, height: height)
            if let t = index.allHits(origin: r.origin, direction: r.direction, maxHits: 1).first {
                out.append(r.origin + r.direction * t)
            } else {
                missed += 1
            }
        }
        return (out, missed)
    }

    /// A ring around a 2D contour: the contour scaled by `scale` about its centroid, resampled to `count` points
    /// (closed) and cast onto the surface. nil when more than 25 % of the rays miss or the result is degenerate.
    static func scaledLoop(contour: [SIMD2<Float>], scale: Float, count: Int, camera: Camera3D, width: Int, height: Int,
                           index: SurfaceIndex) -> [SIMD3<Float>]? {
        guard contour.count >= 3 else { return nil }
        let c = centroid(contour)
        let scaled = contour.map { c + ($0 - c) * scale }
        return castClosed(resampleClosed(scaled, count: count), camera: camera, width: width, height: height, index: index)
    }

    /// An ellipse of `count` points around `centre` (pixels), cast onto the surface like `scaledLoop`.
    static func ellipseLoop(centre: SIMD2<Float>, halfWidth: Float, halfHeight: Float, count: Int, camera: Camera3D,
                            width: Int, height: Int, index: SurfaceIndex) -> [SIMD3<Float>]? {
        guard halfWidth > 0, halfHeight > 0 else { return nil }
        let px = (0..<count).map { i -> SIMD2<Float> in
            let a = 2 * Float.pi * Float(i) / Float(count)
            return centre + SIMD2(halfWidth * cos(a), halfHeight * sin(a))
        }
        return castClosed(px, camera: camera, width: width, height: height, index: index)
    }

    /// Casts a closed pixel loop; nil when more than 25 % of the rays miss.
    static func castClosed(_ px: [SIMD2<Float>], camera: Camera3D, width: Int, height: Int,
                           index: SurfaceIndex) -> [SIMD3<Float>]? {
        let cast = castPixels(px, camera: camera, width: width, height: height, index: index)
        guard Float(cast.missed) <= 0.25 * Float(px.count), cast.points.count >= 3 else { return nil }
        return cast.points
    }

    static func centroid(_ pts: [SIMD2<Float>]) -> SIMD2<Float> {
        var s = SIMD2<Float>.zero
        for p in pts { s += p }
        return s / Float(max(pts.count, 1))
    }

    // MARK: plane sections

    /// See `PlaneSection.section`.
    static func section(positions: [Float], triangles: [Int32], point: SIMD3<Float>, normal: SIMD3<Float>)
        -> [[SIMD3<Float>]] {
        PlaneSection.section(positions: positions, triangles: triangles, point: point, normal: normal)
    }

    /// See `PlaneSection.ringAround`.
    static func ringAround(_ loops: [[SIMD3<Float>]], centre: SIMD3<Float>, normal: SIMD3<Float>) -> [SIMD3<Float>]? {
        PlaneSection.ringAround(loops, centre: centre, normal: normal)
    }

    /// See `PlaneSection.weld`.
    static func weld(positions: [Float], triangles: [Int32]) -> [Int32] {
        PlaneSection.weld(positions: positions, triangles: triangles)
    }
}
