import Foundation
import simd

/// Screen-space picking on an editable cage. View coordinates follow AppKit: (0, 0) bottom-left, y up, in points.
/// `viewProjection` maps world to Metal clip space (z in 0...w, w > 0 in front of the camera).
public enum CagePick {
    /// Clip-space position of a point.
    @inline(__always)
    private static func clip(_ vp: simd_float4x4, _ x: Float, _ y: Float, _ z: Float) -> SIMD4<Float> {
        vp.columns.0 * x + vp.columns.1 * y + vp.columns.2 * z + vp.columns.3
    }

    /// Screen position of a clip point, and whether it is in front of the camera and inside the view.
    @inline(__always)
    private static func screen(_ c: SIMD4<Float>, _ viewport: SIMD2<Float>) -> (x: Float, y: Float, on: Bool) {
        if !(c.w > 1e-9) { return (0, 0, false) }
        let inv = 1 / c.w
        let nx = c.x * inv, ny = c.y * inv, nz = c.z * inv
        let on = nx >= -1 && nx <= 1 && ny >= -1 && ny <= 1 && nz >= 0 && nz <= 1
        return ((nx + 1) * 0.5 * viewport.x, (ny + 1) * 0.5 * viewport.y, on)
    }

    /// Screen positions of all vertices (x, y flat) and a per-vertex flag: in front of the camera and inside the view.
    public static func project(_ positions: [Float], viewProjection: simd_float4x4, viewport: SIMD2<Float>) -> (xy: [Float], onScreen: [Bool]) {
        let n = positions.count / 3
        var xy = [Float](repeating: 0, count: n * 2)
        var on = [Bool](repeating: false, count: n)
        positions.withUnsafeBufferPointer { p in
            for v in 0..<n {
                let s = screen(clip(viewProjection, p[v * 3], p[v * 3 + 1], p[v * 3 + 2]), viewport)
                xy[v * 2] = s.x; xy[v * 2 + 1] = s.y; on[v] = s.on
            }
        }
        return (xy, on)
    }

    /// The vertex nearest to `point` within `radius` points whose `isVisible(id)` is true. Candidates go in order of
    /// screen distance, and isVisible is only called until one passes. nil if none.
    public static func nearestVertex(_ m: PolyMesh, at point: SIMD2<Float>, radius: Float, viewProjection: simd_float4x4,
                                     viewport: SIMD2<Float>, isVisible: (Int32) -> Bool) -> Int32? {
        let (xy, on) = project(m.positions, viewProjection: viewProjection, viewport: viewport)
        let r2 = radius * radius
        var cand = [(d2: Float, id: Int32)]()
        for v in 0..<on.count where on[v] {
            let dx = xy[v * 2] - point.x, dy = xy[v * 2 + 1] - point.y
            let d2 = dx * dx + dy * dy
            if d2 <= r2 { cand.append((d2, Int32(v))) }
        }
        cand.sort { $0.d2 != $1.d2 ? $0.d2 < $1.d2 : $0.id < $1.id }
        for c in cand where isVisible(c.id) { return c.id }
        return nil
    }

    /// The face under `point`: all of its vertices on screen and the point inside its projected polygon (even-odd test on
    /// the polygon outline). Among those, the one whose centroid is nearest the camera (smallest clip w) with
    /// `isVisible(centroid)` true. nil if none.
    public static func face(_ m: PolyMesh, at point: SIMD2<Float>, viewProjection: simd_float4x4, viewport: SIMD2<Float>,
                            isVisible: (SIMD3<Float>) -> Bool) -> Int32? {
        let (xy, on) = project(m.positions, viewProjection: viewProjection, viewport: viewport)
        var hits = [(w: Float, f: Int32)]()
        for f in 0..<m.faceCount {
            let s = Int(m.faceStart[f]), e = Int(m.faceStart[f + 1])
            if e - s < 3 { continue }
            var inside = false, allOn = true
            var j = Int(m.faceVerts[e - 1])
            for i in s..<e {
                let k = Int(m.faceVerts[i])
                if !on[k] { allOn = false; break }
                let xi = xy[k * 2], yi = xy[k * 2 + 1], xj = xy[j * 2], yj = xy[j * 2 + 1]
                if (yi > point.y) != (yj > point.y) && point.x < (xj - xi) * (point.y - yi) / (yj - yi) + xi { inside.toggle() }
                j = k
            }
            if !allOn || !inside { continue }
            var c = SIMD3<Float>.zero
            for i in s..<e { c += m.position(Int(m.faceVerts[i])) }
            c /= Float(e - s)
            hits.append((clip(viewProjection, c.x, c.y, c.z).w, Int32(f)))
        }
        hits.sort { $0.w != $1.w ? $0.w < $1.w : $0.f < $1.f }
        for h in hits {
            let s = Int(m.faceStart[Int(h.f)]), e = Int(m.faceStart[Int(h.f) + 1])
            var c = SIMD3<Float>.zero
            for i in s..<e { c += m.position(Int(m.faceVerts[i])) }
            if isVisible(c / Float(e - s)) { return h.f }
        }
        return nil
    }

    /// Vertices inside a screen rectangle (min/max corners), on screen and visible.
    public static func vertices(_ m: PolyMesh, inRect lo: SIMD2<Float>, _ hi: SIMD2<Float>, viewProjection: simd_float4x4,
                                viewport: SIMD2<Float>, isVisible: (Int32) -> Bool) -> [Int32] {
        let (xy, on) = project(m.positions, viewProjection: viewProjection, viewport: viewport)
        var out = [Int32]()
        for v in 0..<on.count where on[v] {
            let x = xy[v * 2], y = xy[v * 2 + 1]
            if x >= lo.x && x <= hi.x && y >= lo.y && y <= hi.y && isVisible(Int32(v)) { out.append(Int32(v)) }
        }
        return out
    }

    /// The edge nearest to `point` within `radius` (screen distance to the projected segment), whose midpoint passes
    /// isVisible. Both ends must be on screen. Returns (a, b) with a < b, or nil.
    public static func nearestEdge(_ m: PolyMesh, at point: SIMD2<Float>, radius: Float, viewProjection: simd_float4x4,
                                   viewport: SIMD2<Float>, isVisible: (SIMD3<Float>) -> Bool) -> (Int32, Int32)? {
        let (xy, on) = project(m.positions, viewProjection: viewProjection, viewport: viewport)
        let (pairs, _, _) = CageEdit.edges(m)
        let r2 = radius * radius
        var cand = [(d2: Float, e: Int32)]()
        for e in 0..<(pairs.count / 2) {
            let a = Int(pairs[2 * e]), b = Int(pairs[2 * e + 1])
            if !on[a] || !on[b] { continue }
            let ax = xy[a * 2], ay = xy[a * 2 + 1]
            let dx = xy[b * 2] - ax, dy = xy[b * 2 + 1] - ay
            let len2 = dx * dx + dy * dy
            var t: Float = 0
            if len2 > 1e-12 { t = min(1, max(0, ((point.x - ax) * dx + (point.y - ay) * dy) / len2)) }
            let ex = ax + dx * t - point.x, ey = ay + dy * t - point.y
            let d2 = ex * ex + ey * ey
            if d2 <= r2 { cand.append((d2, Int32(e))) }
        }
        cand.sort { $0.d2 != $1.d2 ? $0.d2 < $1.d2 : $0.e < $1.e }
        for c in cand {
            let a = Int(pairs[2 * Int(c.e)]), b = Int(pairs[2 * Int(c.e) + 1])
            if isVisible((m.position(a) + m.position(b)) * 0.5) { return (Int32(a), Int32(b)) }
        }
        return nil
    }
}
