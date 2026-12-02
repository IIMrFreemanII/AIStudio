import Foundation
import simd
import Testing
@testable import Retopo

extension Fixture {
    /// Flat n x n quad grid in the xz plane (side `size`, centred), triangulated, normals +y, open boundary.
    static func extractGrid(n: Int, size: Float) -> PolyMesh {
        var pos = [Float]()
        for i in 0...n {
            for j in 0...n { pos += [size * (Float(i) / Float(n) - 0.5), 0, size * (Float(j) / Float(n) - 0.5)] }
        }
        func vid(_ i: Int, _ j: Int) -> Int32 { Int32(i * (n + 1) + j) }
        var tris = [Int32]()
        for i in 0..<n {
            for j in 0..<n {
                let a = vid(i, j), b = vid(i + 1, j), c = vid(i, j + 1), d = vid(i + 1, j + 1)
                tris += [a, c, b, b, c, d]
            }
        }
        return PolyMesh(positions: pos, triangles: tris)
    }
}

@Suite("Quad extraction")
struct QuadExtractTests {
    static func level0(_ p: PolyMesh) -> FieldLevel {
        var o = FieldOptions(); o.curvatureWeight = 0; o.useGPU = false
        return FieldHierarchy.build(TriMesh(p), options: o).levels[0]
    }

    /// Valence per vertex (distinct edge neighbours), boundary flag per vertex, number of boundary edges.
    static func analyze(_ m: PolyMesh) -> (valence: [Int], boundary: [Bool], boundaryEdges: Int) {
        var dir = Set<UInt64>()
        for f in 0..<m.faceCount {
            let s = Int(m.faceStart[f]), e = Int(m.faceStart[f + 1])
            for i in s..<e {
                let a = UInt64(m.faceVerts[i]), b = UInt64(m.faceVerts[i + 1 < e ? i + 1 : s])
                dir.insert(a << 32 | b)
            }
        }
        var nb = [Set<Int32>](repeating: [], count: m.vertexCount)
        var boundary = [Bool](repeating: false, count: m.vertexCount)
        var be = 0
        for k in dir {
            let a = k >> 32, b = k & 0xFFFF_FFFF
            nb[Int(a)].insert(Int32(b)); nb[Int(b)].insert(Int32(a))
            if !dir.contains(b << 32 | a) { be += 1; boundary[Int(a)] = true; boundary[Int(b)] = true }
        }
        return (nb.map { $0.count }, boundary, be)
    }

    static func gridOrigins(_ p: PolyMesh, scale: Float, offset: Float) -> [Float] {
        var o = [Float](repeating: 0, count: p.positions.count)
        for v in 0..<p.vertexCount {
            let x = p.positions[v * 3], z = p.positions[v * 3 + 2]
            o[v * 3] = offset + ((x - offset) / scale).rounded() * scale
            o[v * 3 + 2] = offset + ((z - offset) / scale).rounded() * scale
        }
        return o
    }

    static func dirs(_ count: Int, _ d: SIMD3<Float>) -> [Float] {
        var a = [Float](repeating: 0, count: count * 3)
        for v in 0..<count { a[v * 3] = d.x; a[v * 3 + 1] = d.y; a[v * 3 + 2] = d.z }
        return a
    }

    @Test func flatGrid() {
        let p = Fixture.extractGrid(n: 40, size: 2)
        let lv = Self.level0(p)
        let scale: Float = 0.1
        let (m, r) = QuadExtract.extract(lv, directions: Self.dirs(p.vertexCount, SIMD3(1, 0, 0)),
                                         origins: Self.gridOrigins(p, scale: scale, offset: 0.013), scale: scale, reference: nil)
        print("[info] extract grid: \(r)")
        let a = Self.analyze(m)
        #expect(r.triangles == 0 && r.polygons == 0)
        #expect(r.quads >= 18 * 18)
        #expect(r.quads == m.faceCount)
        var bad = 0
        for v in 0..<m.vertexCount where !a.boundary[v] && a.valence[v] != 4 { bad += 1 }
        #expect(bad == 0)
        #expect(r.openLoops == 1)
        #expect(r.filledHoles == 0)
    }

    @Test func cube() {
        let p = Fixture.triCube(15)
        let lv = Self.level0(p)
        let n = p.vertexCount
        var origins = [Float](repeating: 0, count: n * 3)
        var dir = [Float](repeating: 0, count: n * 3)
        for v in 0..<n {
            var onFace = [Int]()   // coordinates at +-1
            var free = -1
            for c in 0..<3 {
                let x = p.positions[v * 3 + c]
                origins[v * 3 + c] = -1 + ((x + 1) * 3).rounded() / 3
                if abs(x) == 1 { onFace.append(c) } else { free = c }
            }
            var axis = SIMD3<Float>(1, 0, 0)
            if onFace.count == 1 { axis[(onFace[0] + 1) % 3] = 1; axis[0] = (onFace[0] + 1) % 3 == 0 ? 1 : 0 }
            else if onFace.count == 2 { axis = SIMD3(0, 0, 0); axis[free] = 1 }
            let nv = SIMD3<Float>(lv.normals[v * 3], lv.normals[v * 3 + 1], lv.normals[v * 3 + 2])
            let q = RoSy.tangent(axis, nv) ?? RoSy.fallbackTangent(nv)
            dir[v * 3] = q.x; dir[v * 3 + 1] = q.y; dir[v * 3 + 2] = q.z
        }
        let ref = SurfaceIndex(positions: p.positions, triangles: p.triangulated())
        let (m, r) = QuadExtract.extract(lv, directions: dir, origins: origins, scale: 1.0 / 3, reference: ref)
        let a = Self.analyze(m)
        var hist = [Int: Int]()
        for v in a.valence { hist[v, default: 0] += 1 }
        print("[info] extract cube: \(r) valence histogram \(hist.sorted { $0.key < $1.key }) boundaryEdges \(a.boundaryEdges)")
        #expect(r.openLoops == 0 && a.boundaryEdges == 0)
        #expect(r.quads == 216 && r.triangles == 0 && r.polygons == 0)
        #expect(hist[3] == 8 && hist[4] == m.vertexCount - 8)
    }

    @Test func openCylinder() {
        let p = Fixture.openCylinder(rows: 30, segments: 96)
        let lv = Self.level0(p)
        let n = p.vertexCount
        let scale = 2 * Float.pi / 24
        let y0: Float = 0.01
        var origins = [Float](repeating: 0, count: n * 3)
        for v in 0..<n {
            let x = p.positions[v * 3], y = p.positions[v * 3 + 1], z = p.positions[v * 3 + 2]
            let phi = (atan2(z, x) / scale).rounded() * scale
            let yr = y0 + ((y - y0) / scale).rounded() * scale
            origins[v * 3] = cos(phi); origins[v * 3 + 1] = yr; origins[v * 3 + 2] = sin(phi)
        }
        let ref = SurfaceIndex(positions: p.positions, triangles: p.triangulated())
        var o = QuadExtractOptions()
        o.fillHoles = 12   // keep the two 24-edge rims open
        let (m, r) = QuadExtract.extract(lv, directions: Self.dirs(n, SIMD3(0, 1, 0)), origins: origins, scale: scale,
                                         reference: ref, options: o)
        let a = Self.analyze(m)
        print("[info] extract cylinder: \(r) boundaryEdges \(a.boundaryEdges)")
        #expect(r.triangles == 0 && r.polygons == 0 && r.quads > 0)
        var bad = 0
        for v in 0..<m.vertexCount where !a.boundary[v] && a.valence[v] != 4 { bad += 1 }
        #expect(bad == 0)
        #expect(r.openLoops == 2)
    }

    @Test func splitter() {
        func run(_ k: Int) -> [Int] {
            var pos = [Float]()
            for i in 0..<k {
                let a = 2 * Float.pi * Float(i) / Float(k)
                pos += [cos(a), 0, sin(a)]
            }
            var loop = (0..<k).map { Int32($0) }
            var fs: [Int32] = [0], fv = [Int32]()
            QuadExtract.splitFace(&loop, positions: pos, faceStart: &fs, faceVerts: &fv)
            return (0..<(fs.count - 1)).map { Int(fs[$0 + 1] - fs[$0]) }
        }
        #expect(run(5) == [4, 3])
        #expect(run(6) == [4, 4])
    }

    @Test func holeFilling() {
        // 4x4 quad grid (5x5 vertices), the middle 2x2 quads removed
        var m = PolyMesh()
        for j in 0..<5 { for i in 0..<5 { m.positions += [Float(i), 0, Float(j)] } }
        for j in 0..<4 {
            for i in 0..<4 where !((1...2).contains(i) && (1...2).contains(j)) {
                let a = Int32(j * 5 + i)
                m.appendFace([a, a + 5, a + 6, a + 1])
            }
        }
        #expect(m.faceCount == 12)
        let r = QuadExtract.fillHoles(&m, maxEdges: 12)
        #expect(r.filled == 1 && r.open == 1)
        #expect(m.faceCount == 15)   // the 8-gon splits into 3 quads
        let again = QuadExtract.fillHoles(&m, maxEdges: 12)
        #expect(again.filled == 0 && again.open == 1)   // only the 16-edge border
        #expect(Self.analyze(m).boundaryEdges == 16)
    }

    /// Unit quad grid in the xz plane (normals +y) with the listed quads (i, j) left out.
    static func gridWithout(_ w: Int, _ h: Int, skip: Set<Int>) -> PolyMesh {
        var m = PolyMesh()
        for j in 0...h { for i in 0...w { m.positions += [Float(i), 0, Float(j)] } }
        for j in 0..<h {
            for i in 0..<w where !skip.contains(j * w + i) {
                let a = Int32(j * (w + 1) + i), r = Int32(w + 1)
                m.appendFace([a, a + r, a + r + 1, a + 1])
            }
        }
        return m
    }

    @Test func zipSlit() {
        // 12x3 grid, quads 1…10 of the middle row removed: a 22-edge slit one quad wide (longer than maxEdges)
        var m = Self.gridWithout(12, 3, skip: Set((1...10).map { 12 + $0 }))
        #expect(m.faceCount == 26)
        let r = QuadExtract.fillHoles(&m, maxEdges: 12, zipChord: 1.5)
        print("[info] zip slit: \(r)")
        #expect(r.filled == 1 && r.open == 1 && r.zipped == 10)   // the 30-edge border has no short chord and stays open
        #expect(m.faceCount == 36 && (0..<m.faceCount).allSatisfy { m.faceSize($0) == 4 })
        #expect(Self.analyze(m).boundaryEdges == 30)
        // without zipping the slit stays open
        var plain = Self.gridWithout(12, 3, skip: Set((1...10).map { 12 + $0 }))
        let off = QuadExtract.fillHoles(&plain, maxEdges: 12)
        #expect(off.filled == 0 && off.open == 2)
    }

    @Test func pinchedHolesFill() {
        // two holes touching at one vertex (quads (1,1) and (2,2) of a 4x4 grid): split at the pinch, both filled
        var m = Self.gridWithout(4, 4, skip: [1 * 4 + 1, 2 * 4 + 2])
        let r = QuadExtract.fillHoles(&m, maxEdges: 12, zipChord: 1.5)
        #expect(r.filled == 2 && r.open == 1)
        #expect(m.faceCount == 16)
        #expect(Self.analyze(m).boundaryEdges == 16)
    }

    @Test func timing() {
        let p = Fixture.extractGrid(n: 300, size: 2)
        let lv = Self.level0(p)
        let scale: Float = 2.0 / 150
        let (m, r) = QuadExtract.extract(lv, directions: Self.dirs(p.vertexCount, SIMD3(1, 0, 0)),
                                         origins: Self.gridOrigins(p, scale: scale, offset: 0.0043), scale: scale, reference: nil)
        print("[perf] extract: \(p.vertexCount) → \(m.faceCount) quads, \(r.seconds) s")
        #expect(r.seconds < 30)
        #expect(r.triangles == 0)
    }

    @Test func subdivideMakesPureQuads() {
        var m = PolyMesh(positions: [0, 0, 0, 1, 0, 0, 1, 0, 1, 0, 0, 1, 2, 0, 0.5])
        m.appendFace([0, 3, 2, 1])      // quad
        m.appendFace([1, 2, 4])         // triangle sharing edge 1-2
        let s = QuadExtract.subdivide(m)
        #expect(s.faceCount == 7)                                   // 4 + 3
        #expect((0..<s.faceCount).allSatisfy { s.faceSize($0) == 4 })
        #expect(s.vertexCount == 5 + 6 + 2)                         // corners + unique edges + face centres
        let a = Self.analyze(s)
        #expect(a.boundaryEdges == 10)                              // 5 outer edges, each split in two
    }

    @Test func trianglePairsMerge() {
        var m = PolyMesh(positions: [0, 0, 0, 1, 0, 0, 1, 0, 1, 0, 0, 1])
        m.appendFace([0, 3, 2]); m.appendFace([0, 2, 1])            // a square split along its diagonal
        let merged = QuadExtract.mergeTrianglePairs(&m)
        #expect(merged == 1 && m.faceCount == 1 && m.faceSize(0) == 4)
    }
}
