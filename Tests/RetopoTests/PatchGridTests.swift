import Foundation
import simd
import Testing
@testable import Retopo

@Suite("Patch gridding")
struct PatchGridTests {
    /// An (N+1)² vertex lattice over (u, v) ∈ [0, 1]², triangulated CCW in (u, v), mapped by `f`, as one region.
    /// Side 0 = v 0, side 1 = u 1, side 2 = v 1, side 3 = u 0; `split` cuts side 0 into two segments at that index.
    static func patch(N: Int, split: Int? = nil, _ f: (Float, Float) -> SIMD3<Float>) -> (TriMesh, PatchLayout) {
        let W = N + 1
        var p = [Float]()
        for j in 0...N { for i in 0...N {
            let q = f(Float(i) / Float(N), Float(j) / Float(N)); p += [q.x, q.y, q.z]
        } }
        var tris = [Int32]()
        for j in 0..<N { for i in 0..<N {
            let a = Int32(j * W + i), b = a + 1, c = a + Int32(W) + 1, d = a + Int32(W)
            tris += [a, b, c, a, c, d]
        } }
        var L = PatchLayout()
        L.triRegion = [Int32](repeating: 0, count: tris.count / 3)
        L.regionCount = 1
        var chains: [[Int32]] = []
        let s0 = (0...N).map { Int32($0) }
        if let sp = split { chains.append(Array(s0[0...sp])); chains.append(Array(s0[sp...])) } else { chains.append(s0) }
        let sides0 = chains.count
        chains.append((0...N).map { Int32($0 * W + N) })
        chains.append((0...N).map { Int32(N * W + N - $0) })
        chains.append((0...N).map { Int32((N - $0) * W) })
        for (s, ch) in chains.enumerated() {
            L.segVerts += ch; L.segStart.append(Int32(L.segVerts.count))
            L.segNodes += [ch[0], ch[ch.count - 1]]; L.segRegions += [0, -1]
            L.regionSeg.append(Int32(s)); L.regionSegReversed.append(0)
            L.regionSegSide.append(UInt8(s < sides0 ? 0 : s - sides0 + 1))
        }
        L.regionSegStart = [0, Int32(chains.count)]
        L.regionValid = [1]
        return (TriMesh(positions: p, tris: tris), L)
    }

    /// Equal arc-length samples along each boundary segment.
    static func samples(_ m: TriMesh, _ L: PatchLayout, _ counts: [Int]) -> [[SIMD3<Float>]] {
        (0..<counts.count).map { k in
            let ch = L.segment(Int(L.regionSeg[k])).map { v -> SIMD3<Float> in
                SIMD3(m.positions[3 * Int(v)], m.positions[3 * Int(v) + 1], m.positions[3 * Int(v) + 2])
            }
            var cum: [Float] = [0]
            for i in 1..<ch.count { cum.append(cum[i - 1] + simd_distance(ch[i], ch[i - 1])) }
            var out = [SIMD3<Float>]()
            var seg = 0
            for s in 0...counts[k] {
                if s == counts[k] { out.append(ch[ch.count - 1]); break }
                let d = cum[cum.count - 1] * Float(s) / Float(counts[k])
                while seg + 2 < cum.count && cum[seg + 1] < d { seg += 1 }
                let t = (d - cum[seg]) / max(cum[seg + 1] - cum[seg], 1e-12)
                out.append(ch[seg] + (ch[seg + 1] - ch[seg]) * t)
            }
            return out
        }
    }

    static func boundaryOK(_ g: (points: [SIMD3<Float>], nu: Int, nv: Int), _ L: PatchLayout, _ counts: [Int], _ b: [[SIMD3<Float>]]) -> Bool {
        let W = g.nu + 1
        var run = [0, 0, 0, 0]
        for k in 0..<counts.count {
            let side = Int(L.regionSegSide[k])
            for m in 0...counts[k] {
                let t = run[side] + m
                let idx = [t, t * W + g.nu, g.nv * W + g.nu - t, (g.nv - t) * W][side]
                if g.points[idx] != b[k][m] { return false }
            }
            run[side] += counts[k]
        }
        return true
    }

    /// Checks every grid quad is not flipped against `normal` and not too elongated.
    static func quality(_ g: (points: [SIMD3<Float>], nu: Int, nv: Int), normal: (SIMD3<Float>) -> SIMD3<Float>) -> (flipped: Int, worstAspect: Float) {
        let W = g.nu + 1
        var flipped = 0
        var worst: Float = 1
        for j in 0..<g.nv { for i in 0..<g.nu {
            let a = g.points[j * W + i], b = g.points[j * W + i + 1], c = g.points[(j + 1) * W + i + 1], d = g.points[(j + 1) * W + i]
            let n = normal((a + b + c + d) / 4)
            if simd_dot(simd_cross(b - a, c - a), n) <= 0 || simd_dot(simd_cross(c - a, d - a), n) <= 0 { flipped += 1 }
            let e = [simd_distance(a, b), simd_distance(b, c), simd_distance(c, d), simd_distance(d, a)]
            worst = max(worst, e.max()! / max(e.min()!, 1e-9))
        } }
        return (flipped, worst)
    }

    @Test func flatSquareIsRegularLattice() throws {
        let (m, L) = Self.patch(N: 20) { SIMD3($0, $1, 0) }
        let counts = [8, 5, 8, 5]
        let b = Self.samples(m, L, counts)
        let g = try #require(PatchGrid.grid(m, layout: L, region: 0, counts: counts, boundary: b))
        #expect(g.nu == 8 && g.nv == 5 && g.points.count == 9 * 6)
        #expect(Self.boundaryOK(g, L, counts, b))
        var worst: Float = 0
        for j in 0...5 { for i in 0...8 {
            worst = max(worst, simd_distance(g.points[j * 9 + i], SIMD3(Float(i) / 8, Float(j) / 5, 0)))
        } }
        print("[patch] flat lattice max error \(worst)")
        #expect(worst < 1e-3)
    }

    @Test func cylinderQuarter() throws {
        let (m, L) = Self.patch(N: 24) { u, v in
            let t = u * .pi / 2; return SIMD3(cos(t), sin(t), v)
        }
        let counts = [8, 5, 8, 5]
        let b = Self.samples(m, L, counts)
        let g = try #require(PatchGrid.grid(m, layout: L, region: 0, counts: counts, boundary: b))
        #expect(Self.boundaryOK(g, L, counts, b))
        var off: Float = 0
        for p in g.points { off = max(off, abs(simd_length(SIMD2(p.x, p.y)) - 1)) }
        let q = Self.quality(g) { SIMD3($0.x, $0.y, 0) }
        print("[patch] cylinder surface error \(off), flipped \(q.flipped), aspect \(q.worstAspect)")
        #expect(off < 1e-3)
        #expect(q.flipped == 0)
        #expect(q.worstAspect < 1.5)
    }

    @Test func sphereCap() throws {
        // a cap spanning 60° x 60° of a unit sphere around +z
        let (m, L) = Self.patch(N: 24) { u, v in
            let a = (u - 0.5) * .pi / 3, b = (v - 0.5) * .pi / 3
            let d = SIMD3(tan(a), tan(b), 1); return d / simd_length(d)
        }
        let counts = [6, 6, 6, 6]
        let b = Self.samples(m, L, counts)
        let g = try #require(PatchGrid.grid(m, layout: L, region: 0, counts: counts, boundary: b))
        var off: Float = 0
        for p in g.points { off = max(off, abs(simd_length(p) - 1)) }
        let q = Self.quality(g) { $0 }
        print("[patch] cap surface error \(off), flipped \(q.flipped), aspect \(q.worstAspect)")
        #expect(off < 2e-3)
        #expect(q.flipped == 0)
        #expect(q.worstAspect < 2)
    }

    @Test func sideWithTwoSegments() throws {
        let (m, L) = Self.patch(N: 20, split: 9) { SIMD3($0, $1, 0) }
        let counts = [3, 5, 5, 8, 5]
        let b = Self.samples(m, L, counts)
        let g = try #require(PatchGrid.grid(m, layout: L, region: 0, counts: counts, boundary: b))
        #expect(g.nu == 8 && g.nv == 5)
        #expect(Self.boundaryOK(g, L, counts, b))
        let q = Self.quality(g) { _ in SIMD3(0, 0, 1) }
        print("[patch] T-junction flipped \(q.flipped), aspect \(q.worstAspect)")
        #expect(q.flipped == 0)
        for p in g.points { #expect(abs(p.z) < 1e-5 && p.x >= -1e-5 && p.x <= 1 + 1e-5 && p.y >= -1e-5 && p.y <= 1 + 1e-5) }
    }

    @Test func badInputIsNil() {
        let (m, L) = Self.patch(N: 10) { SIMD3($0, $1, 0) }
        let bad = [8, 5, 7, 5]
        #expect(PatchGrid.grid(m, layout: L, region: 0, counts: bad, boundary: Self.samples(m, L, bad)) == nil)
        let ok = [4, 3, 4, 3]
        #expect(PatchGrid.grid(m, layout: L, region: 0, counts: ok, boundary: Self.samples(m, L, [4, 3, 4, 4])) == nil)
        #expect(PatchGrid.grid(m, layout: L, region: 0, counts: [4, 3, 4], boundary: Array(Self.samples(m, L, ok).prefix(3))) == nil)
        #expect(PatchGrid.grid(m, layout: L, region: 0, counts: [4, 0, 4, 0], boundary: Self.samples(m, L, ok)) == nil)
    }

    @Test func timing20kTriangles() throws {
        let (m, L) = Self.patch(N: 100) { u, v in
            let t = u * .pi / 2; return SIMD3(cos(t), sin(t), v)
        }
        let counts = [60, 40, 60, 40]
        let b = Self.samples(m, L, counts)
        let t0 = Date()
        let g = try #require(PatchGrid.grid(m, layout: L, region: 0, counts: counts, boundary: b))
        let dt = Date().timeIntervalSince(t0)
        print("[perf] patch grid \(m.tris.count / 3) tris -> \(g.nu)x\(g.nv): \(String(format: "%.3f", dt)) s")
        #expect(g.points.count == 61 * 41)
        #expect(dt < 2)
    }
}
