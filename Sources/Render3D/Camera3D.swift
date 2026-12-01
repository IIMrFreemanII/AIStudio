import Foundation
import simd

/// A perspective camera looking at `target`, in a right-handed, y-up world (glTF's). The projection maps view-space
/// depth to Metal's 0…1 clip range with reversed Z (near → 1, far → 0) for precision; render passes clear depth to 0
/// and test `greater`.
public struct Camera3D: Sendable, Equatable {
    public var position: SIMD3<Float>
    public var target: SIMD3<Float>
    public var up: SIMD3<Float>
    /// Field of view in degrees across the narrower side of the image (so a tall view doesn't crop the model).
    public var fieldOfView: Float
    public var near: Float
    public var far: Float

    public init(position: SIMD3<Float>, target: SIMD3<Float>, up: SIMD3<Float> = SIMD3(0, 1, 0),
                fieldOfView: Float = 40, near: Float = 0.01, far: Float = 100) {
        self.position = position
        self.target = target
        self.up = up
        self.fieldOfView = fieldOfView
        self.near = near
        self.far = far
    }

    /// Frames a bounding sphere from `azimuth` (radians right of the front, +Z) at `elevation` (radians up), with
    /// a little margin, and near/far planes that hold it.
    public static func framing(_ bounds: Bounds3D, azimuth: Float = .pi / 4, elevation: Float = 15 * .pi / 180,
                               fieldOfView: Float = 40) -> Camera3D {
        let r = max(bounds.radius, 1e-4)
        let distance = framingDistance(radius: r, fieldOfView: fieldOfView)
        let dir = SIMD3<Float>(cos(elevation) * sin(azimuth), sin(elevation), cos(elevation) * cos(azimuth))
        return Camera3D(position: bounds.center + dir * distance, target: bounds.center, fieldOfView: fieldOfView,
                        near: max(distance - r * 4, distance * 0.01), far: distance + r * 8)
    }

    /// How far a camera with `fieldOfView` stands from a sphere of `radius` to fit it, with 8 % margin.
    public static func framingDistance(radius: Float, fieldOfView: Float = 40) -> Float {
        radius / sin(fieldOfView * .pi / 360) * 1.08
    }

    /// Where `point` lands in an image of `aspect` = width / height: x and y in 0…1 from the bottom-left (outside
    /// 0…1 when off-image); nil when it's at or behind the camera.
    public func project(_ point: SIMD3<Float>, aspect: Float) -> SIMD2<Float>? {
        let clip = projectionMatrix(aspect: aspect) * viewMatrix * SIMD4(point, 1)
        guard clip.w > 1e-6 else { return nil }
        return SIMD2(clip.x, clip.y) / clip.w * 0.5 + 0.5
    }

    /// World → view (camera at the origin looking down −Z).
    public var viewMatrix: simd_float4x4 {
        let f = simd_normalize(target - position)
        var s = simd_cross(f, up)
        if simd_length(s) < 1e-6 { s = simd_cross(f, abs(f.y) < 0.99 ? SIMD3(0, 1, 0) : SIMD3(1, 0, 0)) }
        s = simd_normalize(s)
        let u = simd_cross(s, f)
        return simd_float4x4(rows: [
            SIMD4(s.x, s.y, s.z, -simd_dot(s, position)),
            SIMD4(u.x, u.y, u.z, -simd_dot(u, position)),
            SIMD4(-f.x, -f.y, -f.z, simd_dot(f, position)),
            SIMD4(0, 0, 0, 1),
        ])
    }

    /// View → clip for an image `aspect` = width / height, reversed Z.
    public func projectionMatrix(aspect: Float) -> simd_float4x4 {
        let half = fieldOfView * .pi / 360
        // The field of view spans the narrower side.
        let ys: Float = aspect >= 1 ? 1 / tan(half) : aspect / tan(half)
        let xs = ys / aspect
        let n = near, f = far
        return simd_float4x4(rows: [
            SIMD4(xs, 0, 0, 0),
            SIMD4(0, ys, 0, 0),
            SIMD4(0, 0, n / (f - n), f * n / (f - n)),
            SIMD4(0, 0, -1, 0),
        ])
    }
}
