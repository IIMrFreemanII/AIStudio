import Foundation
import Testing
import simd
@testable import Render3D

/// A small deterministic random source (SplitMix64), so the random-ray tests repeat.
struct SeededRandom: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func unit() -> Float { Float.random(in: -1...1, using: &self) }
    mutating func direction() -> SIMD3<Float> {
        while true {
            let v = SIMD3(unit(), unit(), unit())
            let l = simd_length(v)
            if l > 0.1 && l <= 1 { return v / l }
        }
    }
}

struct PickingTests {
    /// The nearest hit by testing every triangle with the same Möller–Trumbore arithmetic as the BVH.
    private static func bruteForce(_ asset: Model3DAsset, origin: SIMD3<Float>, direction d: SIMD3<Float>)
        -> (triangle: Int, distance: Float)? {
        var best: (triangle: Int, distance: Float)?
        var bestT = Float.infinity
        let m = asset.mesh
        for t in 0..<m.indices.count / 3 {
            let a = m.positions[Int(m.indices[3 * t])].simd
            let e1 = m.positions[Int(m.indices[3 * t + 1])].simd - a
            let e2 = m.positions[Int(m.indices[3 * t + 2])].simd - a
            let p = simd_cross(d, e2)
            let det = simd_dot(e1, p)
            if abs(det) < 1e-20 { continue }
            let invDet = 1 / det
            let tv = origin - a
            let u = simd_dot(tv, p) * invDet
            if u < 0 || u > 1 { continue }
            let q = simd_cross(tv, e1)
            let v = simd_dot(d, q) * invDet
            if v < 0 || u + v > 1 { continue }
            let dist = simd_dot(e2, q) * invDet
            if dist > 0 && dist < bestT {
                bestT = dist
                best = (t, dist * simd_length(d))
            }
        }
        return best
    }

    private func checkAgainstBruteForce(_ asset: Model3DAsset, rays: Int, seed: UInt64) {
        let mesh = PickingMesh(asset)
        #expect(mesh.triangleCount == asset.faceCount)
        var rng = SeededRandom(seed: seed)
        let b = asset.bounds
        let radius = b.radius
        var hits = 0
        for _ in 0..<rays {
            let target = b.center + SIMD3(rng.unit(), rng.unit(), rng.unit()) * (b.size * 0.5)
            let origin = b.center + rng.direction() * radius * 3
            // Not unit on purpose.
            let direction = (target - origin) * (0.5 + 2 * abs(rng.unit()))
            let expected = Self.bruteForce(asset, origin: origin, direction: direction)
            let got = mesh.intersect(origin: origin, direction: direction)
            #expect((expected == nil) == (got == nil))
            if let expected, let got {
                hits += 1
                #expect(Int(got.triangle) == expected.triangle || abs(got.distance - expected.distance) < 1e-4)
                #expect(abs(got.distance - expected.distance) < 1e-4)
            }
        }
        #expect(hits > rays / 4, "only \(hits) of \(rays) rays hit")
    }

    @Test func bvhMatchesBruteForceOnASphere() {
        checkAgainstBruteForce(PBRKit.sphere(PBRMaterial(), segments: 64, rings: 32), rays: 2000, seed: 1)
    }

    @Test func bvhMatchesBruteForceOnTheFixtureCube() throws {
        let url = try #require(Bundle.module.url(forResource: "cube", withExtension: "glb", subdirectory: "Fixtures"))
        checkAgainstBruteForce(try GLTFLoader.load(contentsOf: url), rays: 2000, seed: 2)
    }

    @Test func aRayAtTheCentreHitsTheFrontOfASphere() throws {
        let mesh = PickingMesh(PBRKit.sphere(PBRMaterial()))
        let hit = try #require(mesh.intersect(origin: SIMD3(0.001, 0.001, 5), direction: SIMD3(0, 0, -1)))
        #expect(abs(hit.position.z - 1) < 1e-3)
        #expect(simd_length(hit.normal - SIMD3(0, 0, 1)) < 1e-2)
        #expect(abs(hit.distance - 4) < 1e-3)
        #expect(abs(simd_length(hit.normal) - 1) < 1e-5)
    }

    @Test func aMissReturnsNil() {
        let mesh = PickingMesh(PBRKit.sphere(PBRMaterial()))
        #expect(mesh.intersect(origin: SIMD3(3, 0, 5), direction: SIMD3(0, 0, -1)) == nil)
        // Pointing away from the sphere.
        #expect(mesh.intersect(origin: SIMD3(0, 0, 5), direction: SIMD3(0, 0, 1)) == nil)
    }

    @Test func aBackFaceHitFlipsTheNormalTowardTheRay() throws {
        let mesh = PickingMesh(PBRKit.sphere(PBRMaterial()))
        // From inside, the first surface is seen from behind: the outward normal would point along the ray.
        let hit = try #require(mesh.intersect(origin: SIMD3(0.001, 0.001, 0), direction: SIMD3(0, 0, 1)))
        #expect(abs(hit.position.z - 1) < 1e-3)
        #expect(hit.normal.z < -0.99)
        #expect(simd_dot(hit.normal, SIMD3(0, 0, 1)) < 0)
    }

    @Test func theEmptyAssetBuildsAndAlwaysMisses() {
        let mesh = PickingMesh(Model3DAsset())
        #expect(mesh.triangleCount == 0)
        #expect(mesh.intersect(origin: SIMD3(0, 0, 5), direction: SIMD3(0, 0, -1)) == nil)
    }

    @Test func leavesHoldAtMostFourTrianglesAndEveryTriangleIsInOne() {
        let mesh = PickingMesh(PBRKit.sphere(PBRMaterial()))
        var seen = [Bool](repeating: false, count: mesh.triangleCount)
        for node in 0..<mesh.nodeCount where mesh.count[node] > 0 {
            #expect(mesh.count[node] <= 4)
            for k in Int(mesh.firstOrLeft[node])..<Int(mesh.firstOrLeft[node] + mesh.count[node]) {
                #expect(!seen[k])
                seen[k] = true
            }
        }
        #expect(seen.allSatisfy { $0 })
        #expect(Set(mesh.triangleIDs).count == mesh.triangleCount)
    }
}
