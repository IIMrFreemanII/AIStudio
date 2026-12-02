import Foundation
import Metal
import Testing
import simd
@testable import Render3D

/// Timing checks on a big grid (about 263k vertices, 524k triangles). The bounds are loose; the printed numbers are
/// what to compare between changes.
struct PerformanceTests {
    private static func gridAsset(cells: Int, fullPBR: Bool = false) -> Model3DAsset {
        let n = cells + 1
        var positions = [SIMD3<Float>]()
        var normals = [SIMD3<Float>]()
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
        var m = PBRMaterial()
        m.baseColorFactor = SIMD4(0.8, 0.5, 0.2, 1)
        m.doubleSided = true
        if fullPBR {
            // PBR: every shading branch on (clearcoat, sheen, transmission with a volume, partial metal).
            m.metallicFactor = 0.5
            m.roughnessFactor = 0.4
            m.clearcoatFactor = 1
            m.clearcoatRoughnessFactor = 0.1
            m.sheenColorFactor = SIMD3(0.6, 0.5, 0.4)
            m.sheenRoughnessFactor = 0.5
            m.transmissionFactor = 0.2
            m.thicknessFactor = 0.1
            m.attenuationDistance = 2
            m.attenuationColor = SIMD3(0.9, 0.7, 0.5)
        }
        var asset = Model3DAsset(materials: [m])
        asset.appendPrimitive(positions: positions, normals: normals, indices: indices, material: 0)
        return asset
    }

    private func ms(_ block: () throws -> Void) rethrows -> Double {
        let t = DispatchTime.now().uptimeNanoseconds
        try block()
        return Double(DispatchTime.now().uptimeNanoseconds - t) / 1e6
    }

    @Test(.enabled(if: RenderDevice.shared != nil)) func gridTimings() throws {
        let device = try #require(RenderDevice.shared)
        let asset = Self.gridAsset(cells: 512)
        print("[perf] grid: \(asset.vertexCount) vertices, \(asset.faceCount) triangles")

        var model: GPUModel?
        let create = try ms { model = try GPUModel(asset, device: device) }
        print("[perf] GPUModel creation: \(String(format: "%.1f", create)) ms")
        #expect(create < 3000)
        let gpuModel = try #require(model)

        let renderer = try OffscreenRenderer(device: device)
        let camera = Camera3D.framing(asset.bounds)
        _ = try renderer.render(gpuModel, camera: camera, width: 1024, height: 1024)   // warm up
        let total = try ms {
            for _ in 0..<20 { _ = try renderer.render(gpuModel, camera: camera, width: 1024, height: 1024) }
        }
        let average = total / 20
        print("[perf] 1024x1024 render, average of 20: \(String(format: "%.2f", average)) ms")
        // Loose: wall clock incl. readback, and the parallel suite shares the GPU (≈7 ms alone, >150 ms seen there).
        #expect(average < 500)

        let views = (0..<4).map { i in
            OffscreenView(camera: .framing(asset.bounds, azimuth: Float(i) * .pi / 2), width: 512, height: 512)
        }
        _ = try renderer.render(gpuModel, views: views)   // warm up
        let batch = try ms { _ = try renderer.render(gpuModel, views: views) }
        let single = try ms {
            for v in views { _ = try renderer.render(gpuModel, camera: v.camera, width: v.width, height: v.height) }
        }
        print("[perf] 4 views of 512x512: one call \(String(format: "%.2f", batch)) ms, 4 single calls \(String(format: "%.2f", single)) ms")
    }

    /// Ray tracing on the big grid: the acceleration-structure build and one ray-traced sample (shadows, AO and
    /// reflections, the scene pass and the accumulation) at 1024² against the raster frame.
    @Test(.enabled(if: RenderDevice.shared?.supportsRayTracing == true)) func rayTracingGridTimings() throws {
        let device = try #require(RenderDevice.shared)
        let asset = Self.gridAsset(cells: 512)
        let model = try GPUModel(asset, device: device)
        var accel: (any MTLAccelerationStructure)?
        let build = try ms { accel = try model.ensureAccelerationStructure() }
        #expect(accel != nil)
        print("[perf] acceleration structure, \(asset.faceCount) triangles: build \(String(format: "%.1f", build)) ms (GPUModel reports \(String(format: "%.1f", model.lastBuildMilliseconds ?? -1)) ms)")
        #expect(build < 5000)

        let renderer = try OffscreenRenderer(device: device)
        let camera = Camera3D.framing(asset.bounds)
        var raster = RenderSettings()
        raster.lightRig = .studio
        raster.ground = Ground(enabled: true)
        var traced = raster
        traced.rayTracing = RayTracing(enabled: true, samples: 1)
        _ = try renderer.render(model, camera: camera, width: 1024, height: 1024, settings: raster)   // warm up
        _ = try renderer.render(model, camera: camera, width: 1024, height: 1024, settings: traced)
        let rasterMs = try ms {
            for _ in 0..<10 { _ = try renderer.render(model, camera: camera, width: 1024, height: 1024, settings: raster) }
        } / 10
        let tracedMs = try ms {
            for _ in 0..<10 { _ = try renderer.render(model, camera: camera, width: 1024, height: 1024, settings: traced) }
        } / 10
        print("[perf] 1024x1024 frame: raster \(String(format: "%.2f", rasterMs)) ms, one ray-traced sample (shadows + AO + reflections) \(String(format: "%.2f", tracedMs)) ms")
        #expect(tracedMs < 1000)
    }

    /// The live view on the big grid at 1024², studio rig and ground, ray tracing on: what a frame costs while the
    /// camera moves (raster, or denoised: one traced sample at 512² plus MetalFX) and one accumulated full-size
    /// sample once it is still. Wall clock per step, GPU wait included; medians of 10.
    @MainActor @Test(.enabled(if: RenderDevice.shared.map { $0.supportsRayTracing && DenoisedUpscaler.isSupported($0) } ?? false))
    func liveViewGridTimings() throws {
        let device = try #require(RenderDevice.shared)
        let asset = Self.gridAsset(cells: 512)
        let v = Render3DView(device: device)
        v.environmentOverride = try PBRKit.uniform(0.8)
        var now: CFTimeInterval = 100
        v.clock = { now }
        var s = RenderSettings()
        s.lightRig = .studio
        s.ground = Ground(enabled: true)
        s.rayTracing = RayTracing(enabled: true, samples: 64)
        v.settings = s
        v.model = try GPUModel(asset, device: device)
        let size = CGSize(width: 1024, height: 1024)
        func median(_ plan: Render3DView.FramePlan, moving: Bool) throws -> Double {
            var times = [Double]()
            for _ in 0..<10 {
                if moving { v.camera = v.camera.orbited(by: SIMD2(1, 0)) }
                let start = DispatchTime.now().uptimeNanoseconds
                let drawn = try v.stepForTesting(size: size)
                times.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
                #expect(drawn == plan)
            }
            return times.sorted()[5]
        }
        v.settings.rayTracing.whileMoving = false
        _ = try v.stepForTesting(size: size)   // warm up: targets, pipelines, acceleration structure
        let raster = try median(.raster, moving: true)
        v.settings.rayTracing.whileMoving = true
        _ = try v.stepForTesting(size: size)   // warm up: G-buffer, MetalFX
        let denoised = try median(.denoised, moving: true)
        now += 1
        let sample = try median(.sample, moving: false)
        print(String(format: "[perf] live view 1024x1024 grid: raster frame %.2f ms, denoised ray-traced frame %.2f ms, "
                     + "accumulated full-size sample %.2f ms", raster, denoised, sample))
        #expect(denoised < 1000)
    }

    /// A 32-frame turntable of the fixture at 512²: one view per call against batches sized by `batchSize`.
    @Test(.enabled(if: RenderDevice.shared != nil)) func turntableBatching() throws {
        let url = try #require(Bundle.module.url(forResource: "cube", withExtension: "glb", subdirectory: "Fixtures"))
        let asset = try GLTFLoader.load(contentsOf: url)
        let device = try #require(RenderDevice.shared)
        let model = try GPUModel(asset, device: device)
        let renderer = try OffscreenRenderer(device: device)
        let frames = 32
        let views = (0..<frames).map { i in
            OffscreenView(camera: .framing(asset.bounds, azimuth: Float(i) / Float(frames) * 2 * .pi),
                          width: 512, height: 512)
        }
        let batch = OffscreenRenderer.batchSize(width: 512, height: 512)
        _ = try renderer.render(model, views: Array(views[0..<batch]))   // warm up
        let single = try ms {
            for v in views { _ = try renderer.render(model, views: [v]) }
        } / Double(frames)
        let batched = try ms {
            for start in stride(from: 0, to: frames, by: batch) {
                _ = try renderer.render(model, views: Array(views[start..<min(start + batch, frames)]))
            }
        } / Double(frames)
        renderer.purgeTargets()
        print("[perf] turntable 32 x 512x512: single calls \(String(format: "%.2f", single)) ms/frame, batches of \(batch) \(String(format: "%.2f", batched)) ms/frame")
        #expect(single < 200 && batched < 200)
    }

    /// PBR: the same grid with every shading branch on, in the full path (HDR scene pass with the environment
    /// background, AgX tone map, readback).
    @Test(.enabled(if: RenderDevice.shared != nil)) func fullPBRGridFrame() throws {
        let device = try #require(RenderDevice.shared)
        let asset = Self.gridAsset(cells: 512, fullPBR: true)
        let model = try GPUModel(asset, device: device)
        let env = try EnvironmentMap.bundled(.studio, device: device)
        let renderer = try OffscreenRenderer(device: device)
        let camera = Camera3D.framing(asset.bounds)
        _ = try renderer.render(model, camera: camera, width: 1024, height: 1024, environment: env)   // warm up
        let total = try ms {
            for _ in 0..<20 {
                _ = try renderer.render(model, camera: camera, width: 1024, height: 1024, environment: env)
            }
        }
        let average = total / 20
        print("[perf] 1024x1024 full-PBR grid frame (clearcoat, sheen, transmission, AgX), average of 20: \(String(format: "%.2f", average)) ms")
        #expect(average < 30)
    }

    /// Picking: the BVH over the 524k-triangle grid, then 10,000 rays from above.
    @Test func bvhBuildAndRays() {
        let asset = Self.gridAsset(cells: 512)
        var mesh = PickingMesh(Model3DAsset())
        let build = ms { mesh = PickingMesh(asset) }
        print("[perf] PickingMesh build, \(asset.faceCount) triangles: \(String(format: "%.0f", build)) ms (\(mesh.nodeCount) nodes)")
        #expect(build < 2000)
        var rng = SeededRandom(seed: 7)
        var rays = [(SIMD3<Float>, SIMD3<Float>)]()
        for _ in 0..<10_000 {
            rays.append((SIMD3(rng.unit(), rng.unit(), 1), SIMD3(rng.unit() * 0.2, rng.unit() * 0.2, -1)))
        }
        var hits = 0
        let query = ms { for (o, d) in rays where mesh.intersect(origin: o, direction: d) != nil { hits += 1 } }
        print("[perf] PickingMesh 10000 rays: \(String(format: "%.1f", query)) ms, \(hits) hits")
        #expect(query < 1000)
        #expect(hits > 8000)
    }

    /// A frame with 1000 markers: one instanced draw on top of a small model, through the full path.
    @Test(.enabled(if: RenderDevice.shared != nil)) func thousandMarkersFrame() throws {
        let device = try #require(RenderDevice.shared)
        let asset = Self.gridAsset(cells: 64)
        let model = try GPUModel(asset, device: device)
        let env = try EnvironmentMap.bundled(.studio, device: device)
        let renderer = try OffscreenRenderer(device: device)
        let camera = Camera3D.framing(asset.bounds)
        var rng = SeededRandom(seed: 3)
        let markers = (0..<1000).map { _ in
            Marker3D(position: SIMD3(rng.unit(), rng.unit(), 0), normal: SIMD3(0, 0, 1), color: SIMD4(1, 0.2, 0.1, 1))
        }
        func average(_ markers: [Marker3D]) throws -> Double {
            _ = try renderer.render(model, camera: camera, width: 1024, height: 1024, environment: env,
                                    markers: markers)   // warm up (and the one upload)
            return try ms {
                for _ in 0..<20 {
                    _ = try renderer.render(model, camera: camera, width: 1024, height: 1024, environment: env,
                                            markers: markers)
                }
            } / 20
        }
        let without = try average([])
        let with = try average(markers)
        print("[perf] 1024x1024 frame, no markers \(String(format: "%.2f", without)) ms, 1000 markers \(String(format: "%.2f", with)) ms")
        #expect(with < 30)
    }

    /// The light rig and the ground on the 524k-triangle grid: the frame with the rig and ground (lighting already
    /// built) against the plain one, and the rebuild itself (two shadow passes, the contact height pass and two blurs).
    @Test(.enabled(if: RenderDevice.shared != nil)) func lightingFrameAndRebuild() throws {
        let device = try #require(RenderDevice.shared)
        let asset = Self.gridAsset(cells: 512)
        let model = try GPUModel(asset, device: device)
        let env = try EnvironmentMap.bundled(.studio, device: device)
        let renderer = try OffscreenRenderer(device: device)
        let camera = Camera3D.framing(asset.bounds)
        var plain = RenderSettings()
        var rig = RenderSettings()
        rig.lightRig = .studio
        rig.ground.enabled = true
        func average(_ s: RenderSettings) throws -> Double {
            _ = try renderer.render(model, camera: camera, width: 1024, height: 1024, settings: s, environment: env)
            return try ms {
                for _ in 0..<20 {
                    _ = try renderer.render(model, camera: camera, width: 1024, height: 1024, settings: s,
                                            environment: env)
                }
            } / 20
        }
        plain.lightRig = .none
        let without = try average(plain)
        let with = try average(rig)
        print("[perf] 1024x1024 grid frame, rig none + no ground \(String(format: "%.2f", without)) ms, studio + ground (built) \(String(format: "%.2f", with)) ms")
        #expect(with < 100)

        // A rebuild: a changed light (new key) renders the frame with the shadow and contact passes in front of it.
        var changed = rig
        var rebuildTotal = 0.0, cpuTotal = 0.0
        for i in 0..<10 {
            changed.customLights = [Light3D(azimuth: 0.3 + Float(i) * 0.1, elevation: 0.8, intensity: 2,
                                            softness: 0.05, castsShadow: true)]
            rebuildTotal += try ms {
                _ = try renderer.render(model, camera: camera, width: 1024, height: 1024, settings: changed,
                                        environment: env)
            }
            cpuTotal += renderer.lightingStats.lastBuildMilliseconds
        }
        let rebuild = rebuildTotal / 10 - with
        print("[perf] lighting rebuild (1 shadow map + contact shadow): frame with rebuild \(String(format: "%.2f", rebuildTotal / 10)) ms, rebuild alone about \(String(format: "%.2f", rebuild)) ms, CPU encode \(String(format: "%.2f", cpuTotal / 10)) ms")
        #expect(rebuildTotal / 10 < 200)
    }
}
