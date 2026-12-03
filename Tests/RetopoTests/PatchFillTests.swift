import Foundation
import Testing
@testable import Retopo

@Suite("Patch fill")
struct PatchFillTests {
    /// n x n quad grid on z = 0 (counter-clockwise seen from +z); faces in `removed` (index y * n + x) are left out.
    static func grid(_ n: Int, removed: Set<Int>) -> PolyMesh {
        var pos = [Float]()
        for y in 0...n { for x in 0...n { pos += [Float(x), Float(y), 0] } }
        var m = PolyMesh(positions: pos, faceStart: [0], faceVerts: [])
        let w = n + 1
        for y in 0..<n {
            for x in 0..<n where !removed.contains(y * n + x) {
                m.appendFace([Int32(y * w + x), Int32(y * w + x + 1), Int32((y + 1) * w + x + 1), Int32((y + 1) * w + x)])
            }
        }
        return m
    }

    static func border(_ n: Int) -> [Bool] {
        var f = [Bool](repeating: false, count: (n + 1) * (n + 1))
        for y in 0...n { for x in 0...n where x == 0 || y == 0 || x == n || y == n { f[y * (n + 1) + x] = true } }
        return f
    }

    /// Boundary edges (no twin) and the number of directed edges seen more than once.
    static func edgeStats(_ m: PolyMesh) -> (boundary: [(Int, Int)], duplicates: Int) {
        let keys = QuadExtract.directedKeys(m)
        var dup = 0
        for i in 1..<max(keys.count, 1) where keys[i] == keys[i - 1] { dup += 1 }
        let set = Set(keys)
        var b = [(Int, Int)]()
        for k in keys {
            let a = k >> 32, c = k & 0xFFFF_FFFF
            if !set.contains(c << 32 | a) { b.append((Int(a), Int(c))) }
        }
        return (b, dup)
    }

    static func allQuads(_ m: PolyMesh) -> Bool { (0..<m.faceCount).allSatisfy { m.faceSize($0) == 4 } }

    static func onlyOuterBorder(_ m: PolyMesh, n: Int) -> Bool {
        let bf = border(n)
        let st = edgeStats(m)
        return st.duplicates == 0 && st.boundary.count == 4 * n
            && st.boundary.allSatisfy { $0.0 < bf.count && $0.1 < bf.count && bf[$0.0] && bf[$0.1] }
    }

    @Test("spokes solver")
    func spokesSolver() {
        #expect(PatchFill.spokes([4, 4, 4]) == [2, 2, 2])
        #expect(PatchFill.spokes([2, 4, 4]) == [3, 1, 1])
        #expect(PatchFill.spokes([2, 2, 2, 2, 2]) == [1, 1, 1, 1, 1])
        #expect(PatchFill.spokes([4, 2, 4, 2]) == [1, 2, 1, 2])
        #expect(PatchFill.spokes([3, 2, 2, 2]) == nil)
        #expect(PatchFill.spokes([3, 3, 3]) == nil)
        #expect(PatchFill.spokes([1, 5, 4]) == nil)
    }

    @Test("2x2 hole is filled with a pole")
    func holeTwoByTwo() {
        var m = Self.grid(6, removed: [2 * 6 + 2, 2 * 6 + 3, 3 * 6 + 2, 3 * 6 + 3])
        let r = PatchFill.fill(&m, keepOpen: Self.border(6))
        #expect(r.patterned == 1)
        #expect(r.fallback == 0)
        #expect(r.open == 1)
        #expect(r.poles[4] == 1)
        #expect(Self.allQuads(m))
        #expect(Self.onlyOuterBorder(m, n: 6))
    }

    @Test("2x4 hole is filled")
    func holeTwoByFour() {
        var m = Self.grid(6, removed: [2 * 6 + 1, 2 * 6 + 2, 2 * 6 + 3, 2 * 6 + 4, 3 * 6 + 1, 3 * 6 + 2, 3 * 6 + 3, 3 * 6 + 4])
        let r = PatchFill.fill(&m, keepOpen: Self.border(6))
        #expect(r.patterned == 1)
        #expect(r.fallback == 0)
        #expect(Self.allQuads(m))
        #expect(Self.onlyOuterBorder(m, n: 6))
    }

    @Test("L-shaped hole falls back")
    func holeL() {
        var m = Self.grid(6, removed: [2 * 6 + 2, 2 * 6 + 3, 3 * 6 + 2])
        let r = PatchFill.fill(&m, keepOpen: Self.border(6))
        #expect(r.fallback == 1)
        #expect(r.patterned == 0)
        #expect(Self.onlyOuterBorder(m, n: 6))
    }

    @Test("loop touching keepOpen stays open")
    func keepOpenLoop() {
        var m = Self.grid(6, removed: [2 * 6 + 2, 2 * 6 + 3, 3 * 6 + 2, 3 * 6 + 3])
        let before = m.faceCount
        var flags = [Bool](repeating: false, count: 49)
        flags[2 * 7 + 2] = true
        // Outer border loop has no flagged vertex, so it is filled by the fallback; the inner hole stays open.
        let r = PatchFill.fill(&m, keepOpen: flags)
        #expect(r.open == 1)
        #expect(r.patterned == 0)
        #expect(m.faceCount > before)
        #expect(Self.edgeStats(m).boundary.count == 8)
    }

    // MARK: fillLoop

    static func millis(_ d: Duration) -> Double {
        Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
    }

    static func circle(_ n: Int, z: Float, r: Float = 1) -> [Float] {
        var p = [Float]()
        for i in 0..<n {
            let a = 2 * Float.pi * Float(i) / Float(n)
            p += [r * cos(a), r * sin(a), z]
        }
        return p
    }

    /// An open tube of two n-vertex rings (z = 0 and z = 1), bridged outward. Ring a is ids 0..<n, ring b n..<2n.
    static func tube(_ n: Int) -> PolyMesh {
        var m = PolyMesh(positions: circle(n, z: 0) + circle(n, z: 1))
        let a = (0..<n).map { Int32($0) }, b = (0..<n).map { Int32(n + $0) }
        _ = CageStrokes.bridge(&m, a, b, closed: true, segments: 1, surface: nil)
        return m
    }

    @Test("fillLoop fills a 2x2 hole in a 4x4 grid")
    func fillLoopHole() {
        var m = Self.grid(4, removed: [1 * 4 + 1, 1 * 4 + 2, 2 * 4 + 1, 2 * 4 + 2])
        let before = m.faceCount
        let loop = CageStrokes.boundaryLoop(m, 6, 7)
        #expect(loop?.closed == true)
        #expect(loop?.verts.count == 8)
        let r = PatchFill.fillLoop(&m, loop: loop!.verts, surface: nil)
        #expect(r != nil)
        #expect(r?.faces == 4)
        #expect(r?.corners == 4)
        #expect(m.faceCount == before + 4)
        #expect(Self.allQuads(m))
        #expect(Self.onlyOuterBorder(m, n: 4))
    }

    @Test("fillLoop closes one end of a tube with four quads")
    func fillLoopTubeCap() {
        var m = Self.tube(8)
        let loop = CageStrokes.boundaryLoop(m, 0, 1)
        #expect(loop?.closed == true)
        #expect(loop?.verts.count == 8)
        let before = m.faceCount
        let r = PatchFill.fillLoop(&m, loop: loop!.verts, surface: nil)
        #expect(r?.faces == 4)
        #expect(r?.corners == 4)
        #expect(r?.newVertices == 1)
        #expect(m.faceCount == before + 4)
        #expect(Self.allQuads(m))
        let st = Self.edgeStats(m)
        #expect(st.duplicates == 0)
        #expect(st.boundary.count == 8)
        #expect(st.boundary.allSatisfy { $0.0 >= 8 && $0.1 >= 8 })   // only the other ring is still open
    }

    @Test("fillLoop rejects the outer border of a patch")
    func fillLoopOuterBorder() {
        var m = Self.grid(4, removed: [])
        let before = m
        let loop = CageStrokes.boundaryLoop(m, 0, 1)
        #expect(loop?.closed == true)
        #expect(PatchFill.fillLoop(&m, loop: loop!.verts, surface: nil) == nil)
        #expect(m == before)
        // bad input
        #expect(PatchFill.fillLoop(&m, loop: [0, 1], surface: nil) == nil)
        #expect(PatchFill.fillLoop(&m, loop: [0, 1, 2, 1], surface: nil) == nil)
        #expect(m == before)
    }

    @Test("fillLoop fills an odd loop")
    func fillLoopOdd() {
        // a pentagon hole: inner ring of 5 bridged to an outer ring of 5 in the plane
        var m = PolyMesh(positions: Self.circle(5, z: 0, r: 1) + Self.circle(5, z: 0, r: 2))
        let r0 = CageStrokes.bridge(&m, [0, 1, 2, 3, 4], [5, 6, 7, 8, 9], closed: true, segments: 1, surface: nil)
        #expect(r0.quads == 5)
        let loop = CageStrokes.boundaryLoop(m, 0, 1)
        #expect(loop?.closed == true)
        let before = m.faceCount
        let r = PatchFill.fillLoop(&m, loop: loop!.verts, surface: nil)
        #expect(r != nil)
        #expect(m.faceCount > before)
        let st = Self.edgeStats(m)
        #expect(st.duplicates == 0)
        #expect(st.boundary.count == 5)
    }

    @Test("fillLoop timing: 64-edge hole")
    func fillLoopTiming() {
        var m = Self.tube(64)
        let loop = CageStrokes.boundaryLoop(m, 0, 1)!
        let t0 = ContinuousClock.now
        let r = PatchFill.fillLoop(&m, loop: loop.verts, surface: nil)
        let ms = Self.millis(ContinuousClock.now - t0)
        print("fillLoop 64-edge hole: \(ms) ms, faces \(r?.faces ?? -1), corners \(r?.corners ?? -1)")
        #expect(r != nil)
        // A round hole gets 4 spread corners (balanced 16-edge sides), not a lopsided pattern.
        #expect(r?.corners == 4)
        #expect(r?.faces == 256)
        #expect(ms < 1000)
        #expect(Self.edgeStats(m).duplicates == 0)
    }
}
