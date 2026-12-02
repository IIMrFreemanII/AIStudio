import Foundation
import simd

/// An orbit camera as a plain value: it looks at `target` from `distance`, turned by `yaw` and `pitch`. Every change
/// is a pure function returning a new value (no AppKit), so gestures, animations, documents and tests share it.
/// `camera` turns it into the renderer's `Camera3D`.
public struct OrbitCamera: Sendable, Equatable, Codable {
    public var target: SIMD3<Float>
    public var distance: Float
    /// Radians around +Y; 0 looks from +Z toward −Z.
    public var yaw: Float
    /// Radians, clamped to ±89°.
    public var pitch: Float
    public var fieldOfView: Float = 40
    /// The model's bounding radius (zoom limits, near/far).
    public var radius: Float

    public init(target: SIMD3<Float>, distance: Float, yaw: Float, pitch: Float, fieldOfView: Float = 40,
                radius: Float) {
        self.target = target
        self.distance = distance
        self.yaw = yaw
        self.pitch = Self.clampPitch(pitch)
        self.fieldOfView = fieldOfView
        self.radius = radius
    }

    static let maxPitch: Float = 89 * .pi / 180
    static let framingYaw: Float = .pi / 4
    static let framingPitch: Float = 15 * .pi / 180

    private static func clampPitch(_ p: Float) -> Float { min(max(p, -maxPitch), maxPitch) }

    /// Frames `bounds` from yaw 45°, pitch 15° at Camera3D.framingDistance.
    public static func framing(_ bounds: Bounds3D) -> OrbitCamera {
        let radius = max(bounds.radius, 1e-4)
        return OrbitCamera(target: bounds.center, distance: Camera3D.framingDistance(radius: radius),
                           yaw: framingYaw, pitch: framingPitch, radius: radius)
    }

    /// A drag of `d` points: 0.01 rad per point by default; dragging right turns the model right (yaw −= dx·k),
    /// dragging down tilts it down (the camera rises, pitch += dy·k).
    public func orbited(by d: SIMD2<Float>, radiansPerPoint: Float = 0.01) -> OrbitCamera {
        var c = self
        c.yaw -= d.x * radiansPerPoint
        c.pitch = Self.clampPitch(pitch + d.y * radiansPerPoint)
        return c
    }

    /// Two-finger scroll of `d` points (x right, y down, natural scrolling): the model follows the fingers. Moves the
    /// target in the view plane by distance·2·tan(fov/2)/viewHeight per point (fov across the narrower side, so
    /// the divisor is the narrower side of `viewSize`).
    public func panned(by d: SIMD2<Float>, viewSize: SIMD2<Float>) -> OrbitCamera {
        let side = max(min(viewSize.x, viewSize.y), 1)
        let perPoint = distance * 2 * tan(fieldOfView * .pi / 360) / side
        let (right, up) = basis
        var c = self
        c.target += (-right * d.x + up * d.y) * perPoint
        return c
    }

    /// factor > 1 moves closer; distance clamped to 0.2…25 × radius.
    public func zoomed(by factor: Float) -> OrbitCamera {
        var c = self
        let r = max(radius, 1e-4)
        c.distance = min(max(distance / max(factor, 1e-4), 0.2 * r), 25 * r)
        return c
    }

    /// Frames `bounds` again from the same direction (target = centre, distance = framing distance).
    public func framed(_ bounds: Bounds3D) -> OrbitCamera {
        var c = self
        c.radius = max(bounds.radius, 1e-4)
        c.target = bounds.center
        c.distance = Camera3D.framingDistance(radius: c.radius, fieldOfView: fieldOfView)
        return c
    }

    /// Linear blend of target, distance and angles (yaw the short way round), for the F animation.
    public func interpolated(to other: OrbitCamera, _ t: Float) -> OrbitCamera {
        if t <= 0 { return self }
        if t >= 1 { return other }
        let dYaw = other.yaw - yaw
        let shortest = atan2(sin(dYaw), cos(dYaw))
        return OrbitCamera(target: target + (other.target - target) * t,
                           distance: distance + (other.distance - distance) * t,
                           yaw: yaw + shortest * t, pitch: pitch + (other.pitch - pitch) * t,
                           fieldOfView: fieldOfView + (other.fieldOfView - fieldOfView) * t,
                           radius: radius + (other.radius - radius) * t)
    }

    /// The direction from the target to the eye.
    private var direction: SIMD3<Float> {
        let p = min(max(pitch, -Self.maxPitch), Self.maxPitch)
        return SIMD3(cos(p) * sin(yaw), sin(p), cos(p) * cos(yaw))
    }

    /// The view plane's right and up axes in world space.
    private var basis: (right: SIMD3<Float>, up: SIMD3<Float>) {
        let forward = -direction
        let right = simd_normalize(simd_cross(forward, SIMD3(0, 1, 0)))
        return (right, simd_cross(right, forward))
    }

    /// The camera: position from yaw/pitch/distance, up +Y, near = distance·0.01, far = distance + radius·4.
    public var camera: Camera3D {
        Camera3D(position: target + direction * distance, target: target, up: SIMD3(0, 1, 0),
                 fieldOfView: fieldOfView, near: distance * 0.01, far: distance + radius * 4)
    }
}

/// A camera as an agent or a document describes it: degrees around the model, degrees up, and a zoom against the
/// framing distance. Plain data; `orbit(_:)` turns it into an `OrbitCamera` on a model's bounds, `init(_:)` reads one
/// back (the target's pan is not kept: a shot always looks at the bounds' centre).
public struct CameraShot: Sendable, Equatable, Codable {
    /// Degrees right of the front (+Z) around +Y, in −180…180 (90 looks from +X, the model's right side).
    public var azimuth: Float
    /// Degrees up, −89…89.
    public var elevation: Float
    /// 1 frames the whole model; 2 is twice as close; 0.25…8.
    public var zoom: Float

    public static let zoomRange: ClosedRange<Float> = 0.25...8

    public init(azimuth: Float = 45, elevation: Float = 15, zoom: Float = 1) {
        let a = azimuth.truncatingRemainder(dividingBy: 360)
        self.azimuth = a > 180 ? a - 360 : (a <= -180 ? a + 360 : a)
        self.elevation = min(max(elevation, -89), 89)
        self.zoom = min(max(zoom, Self.zoomRange.lowerBound), Self.zoomRange.upperBound)
    }

    /// The shot's camera around `bounds` (same direction convention as `Camera3D.framing`).
    public func orbit(_ bounds: Bounds3D, fieldOfView: Float = 40) -> OrbitCamera {
        let radius = max(bounds.radius, 1e-4)
        return OrbitCamera(target: bounds.center,
                           distance: Camera3D.framingDistance(radius: radius, fieldOfView: fieldOfView) / zoom,
                           yaw: azimuth * .pi / 180, pitch: elevation * .pi / 180, fieldOfView: fieldOfView,
                           radius: radius)
    }

    /// The shot of `orbit` (its zoom against the framing distance of its own radius).
    public init(_ orbit: OrbitCamera) {
        let framing = Camera3D.framingDistance(radius: max(orbit.radius, 1e-4), fieldOfView: orbit.fieldOfView)
        self.init(azimuth: orbit.yaw * 180 / .pi, elevation: orbit.pitch * 180 / .pi,
                  zoom: framing / max(orbit.distance, 1e-6))
    }
}
