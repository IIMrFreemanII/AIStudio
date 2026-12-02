import Foundation
import Testing
import simd
@testable import Render3D

struct MeshletTests {
    /// A grid of `cells`² cells in the XY plane, counter-clockwise from +Z, with a little height wobble optionally.
    private static func grid(cells: Int, wobble: Float = 0) -> (positions: [Float3], indices: [UInt32]) {
        let n = cells + 1
        var positions = [Float3]()
        positions.reserveCapacity(n * n)
        for y in 0..<n {
            for x in 0..<n {
                let u = Float(x) / Float(cells) - 0.5, v = Float(y) / Float(cells) - 0.5
                positions.append(Float3(u * 2, v * 2, wobble * sin(u * 40) * cos(v * 40)))
            }
        }
        var indices = [UInt32]()
        indices.reserveCapacity(cells * cells * 6)
        for y in 0..<cells {
            for x in 0..<cells {
                let a = UInt32(y * n + x), b = a + 1, c = a + UInt32(n), d = c + 1
                indices += [a, b, d, a, d, c]
            }
        }
        return (positions, indices)
    }

    /// Rotation-normalized triple: the smallest index first, winding kept.
    private static func normalized(_ a: UInt32, _ b: UInt32, _ c: UInt32) -> [UInt32] {
        if a <= b && a <= c { return [a, b, c] }
        if b <= a && b <= c { return [b, c, a] }
        return [c, a, b]
    }

    private static func lessThan(_ l: [UInt32], _ r: [UInt32]) -> Bool { l.lexicographicallyPrecedes(r) }

    private static func twoDraws() -> (positions: [Float3], indices: [UInt32], data: MeshletData, split: Int) {
        var (positions, indices) = grid(cells: 64, wobble: 0.1)
        let half = indices.count / 2 / 3 * 3
        // One degenerate triangle in draw 0 (inserted at its end, so draw 1 moves by 3).
        indices.insert(contentsOf: [5, 5, 6], at: half)
        let data = MeshletData.build(
            positions: positions, indices: indices,
            firstIndex: [0, UInt32(half + 3)], indexCount: [UInt32(half + 3), UInt32(indices.count - half - 3)],
            doubleSided: [false, true])
        return (positions, indices, data, half)
    }

    @Test func layout() {
        #expect(MemoryLayout<MeshletGPU>.size == 48)
        #expect(MemoryLayout<MeshletGPU>.stride == 48)
    }

    @Test func coverage() {
        let (_, indices, data, half) = Self.twoDraws()
        let ranges = [0..<half, (half + 3)..<indices.count]
        for d in 0..<2 {
            var expected = [[UInt32]]()
            var i = ranges[d].lowerBound
            while i < ranges[d].upperBound {
                let a = indices[i], b = indices[i + 1], c = indices[i + 2]
                i += 3
                if a == b || b == c || a == c { continue }
                expected.append(Self.normalized(a, b, c))
            }
            var got = [[UInt32]]()
            let first = Int(data.firstMeshlet[d])
            for m in data.meshlets[first..<first + Int(data.meshletCount[d])] {
                for t in Int(m.triangleOffset)..<Int(m.triangleOffset) + Int(m.triangleCount) {
                    let p = data.triangles[t]
                    let v = Int(m.vertexOffset)
                    got.append(Self.normalized(data.vertices[v + Int(p & 0xFF)], data.vertices[v + Int((p >> 8) & 0xFF)],
                                               data.vertices[v + Int((p >> 16) & 0xFF)]))
                }
            }
            #expect(got.sorted(by: Self.lessThan) == expected.sorted(by: Self.lessThan))
        }
    }

    @Test func limitsAndRanges() {
        let (_, _, data, _) = Self.twoDraws()
        var vertexCursor: UInt32 = 0, triangleCursor: UInt32 = 0
        for (i, m) in data.meshlets.enumerated() {
            #expect((1...64).contains(Int(m.vertexCount)))
            #expect((1...124).contains(Int(m.triangleCount)))
            #expect(m.vertexOffset == vertexCursor)
            #expect(m.triangleOffset == triangleCursor)
            vertexCursor += UInt32(m.vertexCount)
            triangleCursor += UInt32(m.triangleCount)
            let d = Int(m.draw)
            #expect(i >= Int(data.firstMeshlet[d]) && i < Int(data.firstMeshlet[d] + data.meshletCount[d]))
        }
        #expect(Int(vertexCursor) == data.vertices.count)
        #expect(Int(triangleCursor) == data.triangles.count)
        #expect(data.firstMeshlet[0] == 0)
        #expect(data.firstMeshlet[1] == data.meshletCount[0])
        #expect(Int(data.meshletCount[0] + data.meshletCount[1]) == data.meshlets.count)
    }

    @Test func bounds() {
        let (positions, _, data, _) = Self.twoDraws()
        for m in data.meshlets {
            let c = SIMD3(m.sphere.x, m.sphere.y, m.sphere.z)
            for v in data.vertices[Int(m.vertexOffset)..<Int(m.vertexOffset) + Int(m.vertexCount)] {
                #expect(simd_distance(positions[Int(v)].simd, c) <= m.sphere.w + 1e-4)
            }
        }
    }

    @Test func cone() {
        let (positions, indices) = Self.grid(cells: 16)
        let count = UInt32(indices.count)
        let data = MeshletData.build(positions: positions, indices: indices + indices, firstIndex: [0, count],
                                     indexCount: [count, count], doubleSided: [false, true])
        let single = data.meshlets[Int(data.firstMeshlet[0])]
        let double = data.meshlets[Int(data.firstMeshlet[1])]
        #expect(abs(single.cone.w) < 1e-3)
        #expect(abs(single.cone.x) < 1e-3 && abs(single.cone.y) < 1e-3 && abs(single.cone.z - 1) < 1e-3)
        #expect(double.cone.w == 2)
        #expect(!MeshletCulling.visible(single, planes: [], cameraPosition: SIMD3(0, 0, -10)))
        #expect(MeshletCulling.visible(single, planes: [], cameraPosition: SIMD3(0, 0, 10)))
        #expect(MeshletCulling.visible(double, planes: [], cameraPosition: SIMD3(0, 0, -10)))
        #expect(MeshletCulling.visible(double, planes: [], cameraPosition: SIMD3(0, 0, 10)))
    }

    @Test func frustum() {
        let camera = Camera3D(position: SIMD3(0, 0, 5), target: .zero)
        let planes = MeshletCulling.frustumPlanes(camera.projectionMatrix(aspect: 1) * camera.viewMatrix)
        #expect(planes.count == 6)
        func row(_ c: SIMD3<Float>, _ r: Float) -> MeshletGPU {
            MeshletGPU(sphere: SIMD4(c, r), cone: SIMD4(0, 0, 0, 2), vertexOffset: 0, triangleOffset: 0,
                       vertexCount: 1, triangleCount: 1, draw: 0)
        }
        #expect(MeshletCulling.visible(row(.zero, 0.5), planes: planes, cameraPosition: camera.position))
        #expect(!MeshletCulling.visible(row(SIMD3(100, 0, 0), 0.5), planes: planes, cameraPosition: camera.position))
        #expect(!MeshletCulling.visible(row(SIMD3(0, 0, 20), 0.5), planes: planes, cameraPosition: camera.position))
    }

    @Test func timing() {
        let (positions, indices) = Self.grid(cells: 512, wobble: 0.1)
        var data = MeshletData()
        let start = DispatchTime.now()
        data = MeshletData.build(positions: positions, indices: indices, firstIndex: [0],
                                 indexCount: [UInt32(indices.count)], doubleSided: [false])
        let ms = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6
        print("[perf] meshlet build, \(indices.count / 3) triangles: \(String(format: "%.1f", ms)) ms (\(data.meshlets.count) meshlets)")
        #expect(ms < 3000)
        #expect(data.meshlets.count >= 524288 / 124)
    }
}
