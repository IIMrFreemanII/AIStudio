import Foundation
import simd

/// Guide curves on the model's surface that the quad edges should follow: closed loops (around an eye, a mouth, an
/// elbow) or open curves (a nose-to-mouth fold). Stored as surface points in the model's own space (the GLB's world
/// space, as GLTFLoader and BakeSource give it), so they survive remeshes of the same model.
///
/// Layout: one flat point stream and a CSR range table; `closed` and `labels` are per curve (labels are cold: "" for a
/// curve the user drew, a name such as "eye.left.inner" for one CharacterLoops found).
public struct GuideCurves: Sendable, Equatable, Codable {
    public var points: [Float] = []     // xyz per point
    public var start: [Int32] = [0]     // curve c = points start[c] ..< start[c + 1]; count + 1 entries
    public var closed: [Bool] = []      // per curve: a loop (last point joins the first) or an open curve
    public var labels: [String] = []    // per curve

    public init() {}

    public var count: Int { closed.count }
    public var isEmpty: Bool { closed.isEmpty }
    public var pointCount: Int { points.count / 3 }

    /// Point range of curve `c`.
    public func range(_ c: Int) -> Range<Int> { Int(start[c])..<Int(start[c + 1]) }

    public func point(_ i: Int) -> SIMD3<Float> { SIMD3(points[i * 3], points[i * 3 + 1], points[i * 3 + 2]) }

    /// The points of curve `c`.
    public func curve(_ c: Int) -> [SIMD3<Float>] { range(c).map(point) }

    /// Adds a curve (fewer than 2 points, or fewer than 3 for a loop, is ignored).
    public mutating func append(_ curve: [SIMD3<Float>], closed isClosed: Bool, label: String = "") {
        guard curve.count >= (isClosed ? 3 : 2) else { return }
        points.reserveCapacity(points.count + curve.count * 3)
        for p in curve { points.append(p.x); points.append(p.y); points.append(p.z) }
        start.append(Int32(points.count / 3))
        closed.append(isClosed)
        labels.append(label)
    }

    /// Adds every curve of `other`.
    public mutating func append(contentsOf other: GuideCurves) {
        for c in 0..<other.count { append(other.curve(c), closed: other.closed[c], label: other.labels[c]) }
    }

    /// Removes curve `c`.
    public mutating func remove(_ c: Int) {
        let r = range(c)
        points.removeSubrange(r.lowerBound * 3..<r.upperBound * 3)
        start.remove(at: c + 1)
        for k in (c + 1)..<start.count { start[k] -= Int32(r.count) }
        closed.remove(at: c)
        labels.remove(at: c)
    }

    /// Keeps the curves for which `keep(label)` is true.
    public mutating func filter(labels keep: (String) -> Bool) {
        var out = GuideCurves()
        for c in 0..<count where keep(labels[c]) { out.append(curve(c), closed: closed[c], label: labels[c]) }
        self = out
    }

    // Lenient decoding: a missing or malformed table decodes as no curves.
    private enum CodingKeys: String, CodingKey { case points, start, closed, labels }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let points = try c.decodeIfPresent([Float].self, forKey: .points) ?? []
        let start = try c.decodeIfPresent([Int32].self, forKey: .start) ?? [0]
        let closed = try c.decodeIfPresent([Bool].self, forKey: .closed) ?? []
        var labels = try c.decodeIfPresent([String].self, forKey: .labels) ?? []
        if labels.count != closed.count { labels = Array(repeating: "", count: closed.count) }
        guard start.count == closed.count + 1, start.first == 0, Int(start.last ?? 0) * 3 == points.count,
              zip(start, start.dropFirst()).allSatisfy({ $0 <= $1 }) else { return }
        self.points = points; self.start = start; self.closed = closed; self.labels = labels
    }
}

/// How strongly guide curves steer the remesh. Distances are in quad sizes (the target quad edge).
public struct GuideOptions: Sendable, Equatable {
    /// Directions within this distance of a guide are pulled along it (soft, fading out with distance).
    public var band: Float = 1.0
    /// Pull at the guide itself, relative to all neighbours together (sharp edges use 1).
    public var weight: Float = 4
    /// Dense vertices this close (in dense edge lengths) are locked to the guide's direction.
    public var hard: Float = 0.75
    /// After the remesh, quad vertices within this distance of a guide move onto it.
    public var snap: Float = 0.3
    public init() {}
}
