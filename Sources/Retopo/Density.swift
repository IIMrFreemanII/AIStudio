import Foundation
import simd

/// Detail the user painted on the model: round stamps on the surface that make quads smaller (factor > 1) or larger
/// (factor < 1) around them. In the model's own space, like GuideCurves. `factor` multiplies the quad density
/// (quads per area): 4 = edges half as long, 0.25 = twice as long.
public struct DensityPaint: Sendable, Equatable, Codable {
    public var points: [Float] = []     // xyz per stamp
    public var radius: [Float] = []     // per stamp, model units
    public var factor: [Float] = []     // per stamp

    public init() {}

    public var count: Int { radius.count }
    public var isEmpty: Bool { radius.isEmpty }
    public func point(_ i: Int) -> SIMD3<Float> { SIMD3(points[i * 3], points[i * 3 + 1], points[i * 3 + 2]) }

    public mutating func append(_ p: SIMD3<Float>, radius r: Float, factor f: Float) {
        guard r > 0, f > 0 else { return }
        points.append(p.x); points.append(p.y); points.append(p.z)
        radius.append(r); factor.append(f)
    }

    public mutating func removeLast() {
        guard !isEmpty else { return }
        points.removeLast(3); radius.removeLast(); factor.removeLast()
    }

    /// A copy mirrored through `plane` (unit normal xyz, offset w), appended to the original stamps.
    func withMirror(_ plane: SIMD4<Float>) -> DensityPaint {
        var out = self
        let n = SIMD3<Float>(plane.x, plane.y, plane.z)
        for i in 0..<count {
            var p = point(i)
            p -= 2 * (dot(n, p) - plane.w) * n
            out.append(p, radius: radius[i], factor: factor[i])
        }
        return out
    }

    private enum CodingKeys: String, CodingKey { case points, radius, factor }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let p = try c.decodeIfPresent([Float].self, forKey: .points) ?? []
        let r = try c.decodeIfPresent([Float].self, forKey: .radius) ?? []
        let f = try c.decodeIfPresent([Float].self, forKey: .factor) ?? []
        guard p.count == r.count * 3, f.count == r.count else { return }
        points = p; radius = r; factor = f
    }
}

/// Where the remesh puts more (or fewer) quads. The result is a relative edge length per vertex (1 = the uniform
/// size); the face count stays at the target, so detail in one place costs quads elsewhere.
public struct DensityOptions: Sendable, Equatable {
    /// 0 = even quads everywhere; 1 = strongly smaller quads where the surface curves (detail) and larger on flat areas.
    public var adaptive: Float = 0
    /// Parts thinner than two quads get quads small enough to keep their shape.
    public var thickness = false
    /// The largest edge is at most this many times the smallest.
    public var maxRatio: Float = 4
    /// How fast the size may change: at most this much (relative) per unit of distance ÷ local size (≈ per quad).
    public var gradation: Float = 0.3
    public var paint = DensityPaint()
    public init() {}

    /// Whether anything makes the sizes uneven.
    public var isActive: Bool { adaptive > 0 || thickness || !paint.isEmpty }
}

public struct DensityReport: Sendable, Codable, Equatable {
    public var minSize: Float = 1, maxSize: Float = 1   // relative edge lengths after normalisation
    public var thinVertices = 0                         // vertices the thickness rule shrank
    public var paintedVertices = 0                      // vertices inside a paint stamp
    public var seconds = 0.0
    public init() {}
}

public enum DensityField {
    /// Relative edge length per vertex of `mesh` (1 = the uniform size `scale`), normalised so the area-weighted mean
    /// of 1/size² is 1 (the face count stays). `index` is a ray/closest index over the same surface (thickness rays).
    public static func compute(_ mesh: TriMesh, index: SurfaceIndex, scale: Float,
                               options: DensityOptions) -> (sizes: [Float], report: DensityReport) {
        // stub: implemented by the density task
        ([Float](repeating: 1, count: mesh.vertexCount), DensityReport())
    }
}
