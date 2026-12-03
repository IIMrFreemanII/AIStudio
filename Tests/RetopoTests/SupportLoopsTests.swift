import Testing
import Foundation
import simd
@testable import Retopo

@Suite("Support loops")
struct SupportLoopsTests {
    // MARK: meshes

    /// Cube [-1,1]^3 of n x n quads per face, welded, counter-clockwise from outside.
    static func quadCube(_ n: Int) -> PolyMesh {
        func c(_ i: Int) -> Float { -1 + 2 * Float(i) / Float(n) }
        // (normal axis, sign, u axis, v axis) with u x v = outward normal
        let faces: [(Int, Float, Int, Int)] = [(0, 1, 1, 2), (0, -1, 2, 1), (1, 1, 2, 0), (1, -1, 0, 2), (2, 1, 0, 1), (2, -1, 1, 0)]
        var m = PolyMesh()
        var base: Int32 = 0
        for (axis, sign, ua, va) in faces {
            for j in 0...n { for i in 0...n {
                var p = [Float](repeating: 0, count: 3)
                p[axis] = sign; p[ua] = c(i); p[va] = c(j)
                m.positions.append(contentsOf: p)
            } }
            for j in 0..<n { for i in 0..<n {
                let a = base + Int32(j * (n + 1) + i)
                m.appendFace([a, a + 1, a + Int32(n) + 2, a + Int32(n) + 1])
            } }
            base += Int32((n + 1) * (n + 1))
        }
        return m.welded()
    }

    static let corners: [SIMD3<Float>] = (0..<8).map { SIMD3(($0 & 1) == 0 ? -1 : 1, ($0 & 2) == 0 ? -1 : 1, ($0 & 4) == 0 ? -1 : 1) }
    static let cubeEdges: [(SIMD3<Float>, SIMD3<Float>)] = {
        var e = [(SIMD3<Float>, SIMD3<Float>)]()
        for i in 0..<8 { for bit in [1, 2, 4] where i & bit == 0 { e.append((corners[i], corners[i | bit])) } }
        return e
    }()
    static func distToSegment(_ p: SIMD3<Float>, _ a: SIMD3<Float>, _ b: SIMD3<Float>) -> Float {
        let ab = b - a
        let t = min(max(dot(p - a, ab) / dot(ab, ab), 0), 1)
        return distance(p, a + t * ab)
    }
    static func onCubeEdge(_ p: SIMD3<Float>) -> Bool {
        for (a, b) in cubeEdges where distToSegment(p, a, b) < 1e-4 { return true }
        return false
    }

    /// 6 x 6 quads in the plane z = 0, x and y in -3...3.
    static func openGrid() -> PolyMesh {
        var m = PolyMesh()
        for j in 0...6 { for i in 0...6 { m.positions.append(contentsOf: [Float(i - 3), Float(j - 3), 0]) } }
        for j in 0..<6 { for i in 0..<6 {
            let a = Int32(j * 7 + i)
            m.appendFace([a, a + 1, a + 8, a + 7])
        } }
        return m
    }
    static func onMiddle(_ p: SIMD3<Float>) -> Bool { abs(p.x) < 1e-4 }

    /// Counts the faces of each undirected edge; returns (min, max).
    static func edgeFaceCounts(_ m: PolyMesh) -> (Int, Int) {
        var keys = [UInt64]()
        for f in 0..<m.faceCount {
            let s = Int(m.faceStart[f]), n = m.faceSize(f)
            for k in 0..<n {
                let a = m.faceVerts[s + k], b = m.faceVerts[s + (k + 1) % n]
                keys.append(UInt64(UInt32(min(a, b))) << 32 | UInt64(UInt32(max(a, b))))
            }
        }
        keys.sort()
        var lo = Int.max, hi = 0, i = 0
        while i < keys.count {
            var j = i
            while j < keys.count && keys[j] == keys[i] { j += 1 }
            lo = min(lo, j - i); hi = max(hi, j - i); i = j
        }
        return (lo, hi)
    }

    // MARK: tests

    static func allQuads(_ m: PolyMesh) -> Bool { (0..<m.faceCount).allSatisfy { m.faceSize($0) == 4 } }
    static func closed(_ m: PolyMesh) -> Bool { let (lo, hi) = edgeFaceCounts(m); return lo == 2 && hi == 2 }

    @Test func cube() {
        var m = Self.quadCube(4)
        let before = m.faceCount
        #expect(before == 96)
        #expect(Self.closed(m))
        let width: Float = 0.05 * 2
        let r = SupportLoops.insert(&m, loops: 1, width: width, onCrease: Self.onCubeEdge)
        print("[support] cube \(r)")
        #expect(r.creaseEdges == 12 * 4)
        #expect(r.cornerVertices == 8)
        #expect(m.faceCount == 6 * 6 * 6)
        #expect(r.fanFaces == 0)
        #expect(Self.allQuads(m))
        #expect(Self.closed(m))
        #expect(m.faceVerts.allSatisfy { $0 >= 0 && Int($0) < m.vertexCount })
        // each cube edge has a parallel loop at the width on both adjacent faces
        let n = m.vertexCount
        for (a, b) in Self.cubeEdges {
            let axis = (0..<3).first { a[$0] != b[$0] }!
            for plane in 0..<3 where plane != axis {
                for sign: Float in [-1, 1] where a[plane] == sign {
                    var count = 0
                    for v in 0..<n {
                        let p = m.position(v)
                        guard abs(p[plane] - sign) < 1e-4 else { continue }
                        guard abs(p[axis]) < 1 + 1e-4 else { continue }
                        if abs(Self.distToSegment(p, a, b) - width) < 1e-3 { count += 1 }
                    }
                    #expect(count >= 5, "edge \(a)-\(b) face plane \(plane)\(sign): \(count) loop vertices")
                }
            }
        }
    }

    @Test func openGrid() {
        var m = Self.openGrid()
        let r = SupportLoops.insert(&m, loops: 1, width: 0.2, onCrease: Self.onMiddle)
        print("[support] grid \(r)")
        #expect(r.creaseEdges == 6)
        #expect(m.faceCount == 36 + 12)
        #expect(Self.allQuads(m))
        for sx: Float in [-0.2, 0.2] {
            var c = 0
            for v in 0..<m.vertexCount where abs(m.position(v).x - sx) < 1e-5 { c += 1 }
            #expect(c == 7)
        }
    }

    @Test func twoLoops() {
        var m = Self.openGrid()
        let r = SupportLoops.insert(&m, loops: 2, width: 0.2, onCrease: Self.onMiddle)
        print("[support] two loops \(r)")
        #expect(r.creaseEdges == 6)
        #expect(m.faceCount == 36 + 24)
        #expect(Self.allQuads(m))
        for sign: Float in [-1, 1] {
            var first = 0, second = 0
            for v in 0..<m.vertexCount {
                let x = m.position(v).x * sign
                if abs(x - 0.2) < 1e-5 { first += 1 }
                if abs(x - 0.08) < 1e-5 { second += 1 }
            }
            #expect(first == 7)
            #expect(second == 7)
        }
    }

    @Test func noCreases() {
        var m = Self.quadCube(4)
        let copy = m
        let r = SupportLoops.insert(&m, loops: 2, width: 0.1, onCrease: { _ in false })
        #expect(m == copy)
        #expect(r.creaseEdges == 0 && r.newVertices == 0 && r.gridFaces == 0 && r.cornerFaces == 0 && r.fanFaces == 0)
    }

    @Test func deterministic() {
        var a = Self.quadCube(6), b = Self.quadCube(6)
        let ra = SupportLoops.insert(&a, loops: 2, width: 0.05, onCrease: Self.onCubeEdge)
        let rb = SupportLoops.insert(&b, loops: 2, width: 0.05, onCrease: Self.onCubeEdge)
        #expect(a == b)
        #expect(ra.newVertices == rb.newVertices && ra.gridFaces == rb.gridFaces && ra.creaseEdges == rb.creaseEdges)
    }

    @Test func creaseEnd() {
        // a crease along the cube edge y = 1, z = 1 that stops halfway (x in [-1, 0])
        var m = Self.quadCube(4)
        let before = m.faceCount
        let r = SupportLoops.insert(&m, loops: 1, width: 0.1, onCrease: { p in
            abs(p.y - 1) < 1e-4 && abs(p.z - 1) < 1e-4 && p.x > -1 - 1e-4 && p.x < 1e-4
        })
        print("[support] crease end \(r), \(before) -> \(m.faceCount) faces")
        #expect(r.creaseEdges == 2)
        #expect(Self.allQuads(m))
        #expect(Self.closed(m))
        #expect(r.fanFaces == 0)
        #expect(m.faceCount - before < 30)
        #expect(m.faceCount > before)
    }

    @Test func timing() {
        var m = Self.quadCube(58)
        let faces = m.faceCount
        let t0 = Date()
        let r = SupportLoops.insert(&m, loops: 1, width: 0.01, onCrease: Self.onCubeEdge)
        let ms = Date().timeIntervalSince(t0) * 1000
        print("[perf] support loops \(faces) faces \(r.newVertices) new vertices: \(Int(ms)) ms")
        #expect(ms < 3000)
        #expect(r.newVertices > 0)
        #expect(Self.closed(m))
        #expect(Self.allQuads(m))
    }

    // MARK: real remeshes

    static func roundedCube(rings: Int, segments: Int) -> PolyMesh {
        var p = Fixture.sphere(rings: rings, segments: segments)
        for v in 0..<p.vertexCount {
            var q = normalize(SIMD3<Float>(p.positions[v * 3], p.positions[v * 3 + 1], p.positions[v * 3 + 2]))
            for k in 0..<3 { q[k] = (q[k] < 0 ? -1 : 1) * pow(abs(q[k]), 0.4) }
            p.positions[v * 3] = q.x; p.positions[v * 3 + 1] = q.y; p.positions[v * 3 + 2] = q.z
        }
        return p
    }

    @Test func realRemesh() {
        var o = RemeshOptions()
        o.targetFaces = 600
        o.field.useGPU = false
        o.hardSurface.enabled = true
        o.hardSurface.supportLoops = 0
        let (plain, _) = QuadRemesher.remesh(Fixture.triCube(24), options: o)
        o.hardSurface.supportLoops = 1
        let (m, r) = QuadRemesher.remesh(Fixture.triCube(24), options: o)
        let s = r.supportLoops
        print("[support] real remesh \(plain.faceCount) -> \(m.faceCount) faces: \(String(describing: s))")
        #expect(s != nil)
        #expect(Self.allQuads(m))
        #expect(Self.closed(m))
        #expect((s?.fanFaces ?? 0) * 10 <= (s?.gridFaces ?? 0) + (s?.cornerFaces ?? 0) + (s?.fanFaces ?? 0))   // fans only around rare box corners
        #expect(m.faceCount < 2 * plain.faceCount)
    }

    @Test func realRemeshRoundedCube() {
        var o = RemeshOptions()
        o.targetFaces = 1500
        o.field.useGPU = false
        o.hardSurface.enabled = true
        o.hardSurface.supportLoops = 1
        o.hardSurface.crease.sharpAngle = 12
        let (m, r) = QuadRemesher.remesh(Self.roundedCube(rings: 40, segments: 80), options: o)
        print("[support] rounded cube \(m.faceCount) faces: \(String(describing: r.supportLoops))")
        #expect(Self.allQuads(m))
        #expect(Self.closed(m))
    }
}
