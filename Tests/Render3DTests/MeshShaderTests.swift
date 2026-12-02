import CoreGraphics
import Foundation
import Testing
@testable import Render3D

private let gpu = RenderDevice.shared != nil
private let tracingGPU = RenderDevice.shared?.supportsRayTracing ?? false

/// The meshlet mesh-shader path of the opaque draws: the same pictures as the vertex path, two mesh draws at most,
/// and the culling's effect on a big grid.
@MainActor
struct MeshShaderTests {
    /// A wavy grid in the XY plane, counter-clockwise from +Z (its front), `cells`² cells, 2 × cells² triangles.
    static func grid(cells: Int, doubleSided: Bool) -> Model3DAsset {
        let n = cells + 1
        var positions = [SIMD3<Float>](), normals = [SIMD3<Float>]()
        positions.reserveCapacity(n * n)
        normals.reserveCapacity(n * n)
        for y in 0..<n {
            for x in 0..<n {
                let u = Float(x) / Float(cells) - 0.5, v = Float(y) / Float(cells) - 0.5
                positions.append(SIMD3(u * 2, v * 2, 0.1 * sin(u * 40) * cos(v * 40)))
                normals.append(SIMD3(0, 0, 1))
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
        var m = PBRKit.material(base: SIMD4(0.8, 0.5, 0.2, 1), metallic: 0, roughness: 0.6)
        m.doubleSided = doubleSided
        var asset = Model3DAsset(materials: [m])
        asset.appendPrimitive(positions: positions, normals: normals, indices: indices, material: 0)
        return asset
    }

    private static func bytes(_ image: CGImage) -> [UInt8] { [UInt8](image.dataProvider!.data! as Data) }

    private static func meanAbsoluteDifference(_ a: [UInt8], _ b: [UInt8]) -> Double {
        var sum = 0
        for i in 0..<min(a.count, b.count) { sum += abs(Int(a[i]) - Int(b[i])) }
        return Double(sum) / Double(a.count)
    }

    /// The cube fixture, the double-sided corner and a single-sided grid seen from the front: the mesh path draws
    /// the same picture as the vertex path (raster, and ray traced), in at most two mesh draws per pass.
    @Test(.enabled(if: gpu)) func meshPathMatchesTheVertexPath() throws {
        let device = try #require(RenderDevice.shared)
        let renderer = try OffscreenRenderer(device: device)
        let url = try #require(Bundle.module.url(forResource: "cube", withExtension: "glb", subdirectory: "Fixtures"))
        let assets = [("cube", try GLTFLoader.load(contentsOf: url)), ("corner", RayTracingTests.cornerAsset()),
                      ("grid", Self.grid(cells: 64, doubleSided: false))]
        for (name, asset) in assets {
            let model = try GPUModel(asset, device: device)
            let camera = OrbitCamera.framing(asset.bounds).orbited(by: SIMD2(20, -15)).camera
            var settings = RenderSettings()
            settings.lightRig = .studio
            settings.ground = Ground(enabled: true)
            for traced in tracingGPU ? [false, true] : [false] {
                settings.rayTracing = RayTracing(enabled: traced, samples: 4)
                var vertexPath = settings
                vertexPath.meshletCulling = false
                let before = renderer.meshletDrawCalls
                let mesh = Self.bytes(try renderer.render(model, camera: camera, width: 256, height: 256,
                                                          settings: settings))
                let calls = renderer.meshletDrawCalls - before
                let plain = Self.bytes(try renderer.render(model, camera: camera, width: 256, height: 256,
                                                           settings: vertexPath))
                let d = Self.meanAbsoluteDifference(mesh, plain)
                print(String(format: "[perf] mesh vs vertex path, %@%@: mean |Δ| %.3f, %d mesh draws", name,
                             traced ? " (ray traced)" : "", d, calls))
                #expect(d < 0.25)
                #expect(renderer.meshletDrawCalls == before + calls)
                #expect(calls >= 1 && calls <= (traced ? 2 * settings.rayTracing.samples : 2))
            }
        }
    }

    /// The G-buffer pass (denoised moving frames) through the mesh path: the same images.
    @Test(.enabled(if: gpu)) func gBufferThroughTheMeshPath() throws {
        let device = try #require(RenderDevice.shared)
        let renderer = try OffscreenRenderer(device: device)
        let asset = Self.grid(cells: 32, doubleSided: false)
        let model = try GPUModel(asset, device: device)
        let camera = OrbitCamera.framing(asset.bounds).orbited(by: SIMD2(10, -10)).camera
        var s = RenderSettings()
        let a = try renderer.renderGBufferForTesting(model, camera: camera, previous: camera, settings: s,
                                                     width: 128, height: 128)
        s.meshletCulling = false
        let b = try renderer.renderGBufferForTesting(model, camera: camera, previous: camera, settings: s,
                                                     width: 128, height: 128)
        var maxDepth: Float = 0, maxNormal: Float = 0
        for i in 0..<a.depth.count { maxDepth = max(maxDepth, abs(a.depth[i] - b.depth[i])) }
        for i in 0..<a.normal.count { maxNormal = max(maxNormal, abs(a.normal[i] - b.normal[i])) }
        #expect(maxDepth < 1e-5)
        #expect(maxNormal < 1e-3)
    }

    /// Meshlets for every opaque draw: the grid's 524,288 triangles in at least 524,288 / 124 meshlets, built once
    /// at load; one range per cull mode.
    @Test(.enabled(if: gpu)) func modelsCarryTheirMeshlets() throws {
        let device = try #require(RenderDevice.shared)
        let single = try GPUModel(Self.grid(cells: 512, doubleSided: false), device: device)
        let total = Int(single.meshletRanges[0].count + single.meshletRanges[1].count)
        print(String(format: "[perf] GPUModel meshlets for 524288 triangles: %d meshlets, built in %.1f ms", total,
                     single.meshletBuildMilliseconds))
        #expect(total >= 524_288 / 124)
        #expect(single.meshletRanges[1].count == 0)
        let double = try GPUModel(Self.grid(cells: 8, doubleSided: true), device: device)
        #expect(double.meshletRanges[0].count == 0 && double.meshletRanges[1].count > 0)
    }

    /// A closed sphere of `rings` × 2·`rings` quads (2 × that many triangles), single-sided, outward.
    static func sphere(rings: Int) -> Model3DAsset {
        let segments = rings * 2
        var positions = [SIMD3<Float>](), normals = [SIMD3<Float>]()
        for r in 0...rings {
            let theta = Float(r) / Float(rings) * .pi
            for sIndex in 0...segments {
                let phi = Float(sIndex) / Float(segments) * 2 * .pi
                let n = SIMD3(sin(theta) * cos(phi), cos(theta), sin(theta) * sin(phi))
                positions.append(n)
                normals.append(n)
            }
        }
        var indices = [UInt32]()
        indices.reserveCapacity(rings * segments * 6)
        let w = UInt32(segments + 1)
        for r in 0..<UInt32(rings) {
            for sIndex in 0..<UInt32(segments) {
                let a = r * w + sIndex, b = a + 1, c = a + w, d = c + 1
                indices += [a, b, d, a, d, c]
            }
        }
        var asset = Model3DAsset(materials: [PBRKit.material(base: SIMD4(0.7, 0.7, 0.75, 1), metallic: 0,
                                                             roughness: 0.5)])
        asset.appendPrimitive(positions: positions, normals: normals, indices: indices, material: 0)
        return asset
    }

    /// GPU time (timestamps) per 1024² raster frame, medians of 10, meshlets on and off: a 2.1M-triangle closed
    /// sphere in full view (cone culling drops its back half), the same close in (most meshlets outside the frustum),
    /// and the single-sided 524k grid seen from behind (every cone culls).
    @Test(.enabled(if: gpu)) func cullingTimings() throws {
        let device = try #require(RenderDevice.shared)
        let sphereAsset = Self.sphere(rings: 724)
        let gridAsset = Self.grid(cells: 512, doubleSided: false)
        let sphere = try GPUModel(sphereAsset, device: device)
        let grid = try GPUModel(gridAsset, device: device)
        let size = CGSize(width: 1024, height: 1024)
        var close = OrbitCamera.framing(sphereAsset.bounds)
        close.distance *= 0.3
        let cases: [(String, GPUModel, OrbitCamera)] = [
            ("sphere 2.1M, full view", sphere, OrbitCamera.framing(sphereAsset.bounds)),
            ("sphere close in", sphere, close),
            ("grid 524k from behind", grid, OrbitCamera.framing(gridAsset.bounds).orbited(by: SIMD2(180, 0))),
            ("grid 524k front", grid, OrbitCamera.framing(gridAsset.bounds))]
        var lines = [String]()
        var results = [String: (on: Double, off: Double)]()
        for (name, model, camera) in cases {
            var pair = [Double]()
            for meshlets in [true, false] {
                let v = Render3DView(device: device)
                v.environmentOverride = try PBRKit.uniform(0.8)
                var s = RenderSettings()
                s.meshletCulling = meshlets
                v.settings = s
                v.model = model
                v.camera = camera
                _ = try v.stepForTesting(size: size)
                var times = [Double]()
                for _ in 0..<10 {
                    v.setNeedsRender()
                    _ = try v.stepForTesting(size: size)
                    times.append(try #require(v.lastFrameMilliseconds))
                }
                pair.append(times.sorted()[5])
            }
            results[name] = (pair[0], pair[1])
            lines.append(String(format: "%@ %.2f ms (vertex path %.2f ms)", name, pair[0], pair[1]))
        }
        print("[perf] 1024x1024 raster frame GPU time, meshlets: " + lines.joined(separator: "; "))
        // Below about a million triangles geometry is a small part of a frame on Apple GPUs (the grid costs the same
        // both ways). On the 2.1M sphere the culling pays most close in (about 2× here); the full-view numbers are
        // printed only, since other tests share the GPU when the suite runs in parallel.
        #expect(results["sphere close in"]!.on < results["sphere close in"]!.off)
    }
}
