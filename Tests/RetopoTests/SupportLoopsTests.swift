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

    @Test func cube() {
        var m = Self.quadCube(4)
        let before = m.faceCount
        #expect(before == 96)
        let (lo0, hi0) = Self.edgeFaceCounts(m)
        #expect(lo0 == 2 && hi0 == 2)
        let width: Float = 0.05 * 2
        let r = SupportLoops.insert(&m, loops: 1, width: width, onCrease: Self.onCubeEdge)
        print("[support] cube \(r)")
        #expect(r.creaseEdges == 12 * 4)
        #expect(r.rings > 0 && r.skippedRings == 0)
        #expect(m.faceCount > before)
        #expect(m.faceCount == before + r.ringFaces)
        for f in 0..<m.faceCount { #expect(m.faceSize(f) == 4) }
        let (lo, hi) = Self.edgeFaceCounts(m)
        #expect(lo == 2 && hi == 2)
        // every vertex of every face is valid
        #expect(m.faceVerts.allSatisfy { $0 >= 0 && Int($0) < m.vertexCount })
        // each cube edge has a parallel loop at the width on both adjacent faces
        let n = m.vertexCount
        for (a, b) in Self.cubeEdges {
            let axis = (0..<3).first { a[$0] != b[$0] }!
            for plane in 0..<3 where plane != axis {
                for sign: Float in [-1, 1] where a[plane] == sign {
                    // face plane: coordinate `plane` == sign; loop vertices at width from the edge line inside it
                    var count = 0
                    for v in 0..<n {
                        let p = m.position(v)
                        guard abs(p[plane] - sign) < 1e-4 else { continue }
                        guard p[axis] > -1 + 1e-4 && p[axis] < 1 - 1e-4 || abs(abs(p[axis]) - 1) < 1e-4 else { continue }
                        let d = Self.distToSegment(p, a, b)
                        if abs(d - width) < 1e-3 { count += 1 }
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
        #expect(r.rings == 2)
        #expect(r.ringFaces == 12)
        #expect(r.skippedRings == 0)
        #expect(m.faceCount == 36 + 12)
        for f in 0..<m.faceCount { #expect(m.faceSize(f) == 4) }
        // loops at x = +-0.2, seven vertices each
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
        #expect(r.rings == 4)
        #expect(r.creaseEdges == 6)
        #expect(m.faceCount == 36 + 24)
        for f in 0..<m.faceCount { #expect(m.faceSize(f) == 4) }
        // loop 1 at |x| = 0.2, loop 2 between it and the crease (0.4 of the 0.2 wide thin quad = 0.08)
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
        #expect(r.creaseEdges == 0 && r.rings == 0 && r.ringFaces == 0 && r.skippedRings == 0)
    }

    @Test func deterministic() {
        var a = Self.quadCube(6), b = Self.quadCube(6)
        let ra = SupportLoops.insert(&a, loops: 2, width: 0.05, onCrease: Self.onCubeEdge)
        let rb = SupportLoops.insert(&b, loops: 2, width: 0.05, onCrease: Self.onCubeEdge)
        #expect(a == b)
        #expect(ra.rings == rb.rings && ra.ringFaces == rb.ringFaces && ra.creaseEdges == rb.creaseEdges)
    }

    @Test func timing() {
        var m = Self.quadCube(58)
        let faces = m.faceCount
        let t0 = Date()
        let r = SupportLoops.insert(&m, loops: 1, width: 0.01, onCrease: Self.onCubeEdge)
        let ms = Date().timeIntervalSince(t0) * 1000
        print("[perf] support loops \(faces) faces \(r.rings) rings: \(Int(ms)) ms")
        #expect(ms < 3000)
        #expect(r.rings > 0)
        let (lo, hi) = Self.edgeFaceCounts(m)
        #expect(lo == 2 && hi == 2)
    }
}
