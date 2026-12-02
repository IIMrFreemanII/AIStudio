import CoreGraphics
import Foundation
import ImageIO
import Testing
import simd
@testable import Render3D

private let rayTracingGPU = RenderDevice.shared?.supportsRayTracing == true

/// Ray-traced shadows, ambient occlusion and reflections, and the progressive accumulation.
struct RayTracingTests {
    // MARK: Layouts (no GPU)

    @Test func gpuStructSizesAreFixed() {
        #expect(MemoryLayout<RayTracingGPU>.size == 48 && MemoryLayout<RayTracingGPU>.stride == 48)
        #expect(MemoryLayout<RayTracingGPU>.offset(of: \.indicesAddress) == 8)
        #expect(MemoryLayout<RayTracingGPU>.offset(of: \.flags) == 16)
        #expect(MemoryLayout<RayTracingGPU>.offset(of: \.aoDistance) == 20)
        #expect(MemoryLayout<RayTracingGPU>.offset(of: \.reflectionMaxRoughness) == 24)
        #expect(MemoryLayout<RayTracingGPU>.offset(of: \.rayEpsilon) == 28)
        #expect(MemoryLayout<RayTracingGPU>.offset(of: \.contactDistance) == 32)
        // The ray-tracing row sits right after the lighting row in the same table slot.
        #expect(MemoryLayout<LightingGPU>.stride + MemoryLayout<RayTracingGPU>.stride <= LightingResources.tableStride)
        // The old padding is the sample index (the denoiser's G-buffer fields grew the struct to 512 since).
        #expect(MemoryLayout<FrameUniforms>.size == 512 && MemoryLayout<FrameUniforms>.stride == 512)
        #expect(MemoryLayout<FrameUniforms>.offset(of: \.sampleIndex) == 220)
        #expect(MemoryLayout<DrawGPU>.size == 16 && MemoryLayout<DrawGPU>.offset(of: \.firstIndex) == 4)
        #expect(MemoryLayout<LightingGPU>.stride == 352)
    }

    @Test func flagsFollowTheSettings() {
        #expect(RayTracingGPU.flags(RayTracing(enabled: true)) == 7)
        #expect(RayTracingGPU.flags(RayTracing(enabled: true, shadows: false, ambientOcclusion: true,
                                               reflections: false)) == 2)
        #expect(RayTracingGPU.flags(RayTracing(enabled: true, shadows: false, ambientOcclusion: false,
                                               reflections: false)) == 0)
    }

    @Test func jitterStaysWithinAHalfPixel() {
        #expect(SceneEncoder.jitter(sample: 0) == .zero)
        for n in 1..<256 {
            let j = SceneEncoder.jitter(sample: n)
            #expect(abs(j.x) <= 0.5 && abs(j.y) <= 0.5)
        }
        let first = SceneEncoder.jitter(sample: 1)   // Halton(2): 1/2, Halton(3): 1/3
        #expect(abs(first.x) < 1e-6 && abs(first.y + 1.0 / 6) < 1e-6)
    }

    @Test func accumulatingBatchesAreNoBiggerThanPlainOnes() {
        for (w, h) in [(512, 512), (1024, 1024), (2048, 2048), (4096, 4096)] {
            #expect(OffscreenRenderer.batchSize(width: w, height: h, accumulates: true)
                    <= OffscreenRenderer.batchSize(width: w, height: h))
        }
    }

    // MARK: Fixtures

    private static func cube() throws -> (asset: Model3DAsset, model: GPUModel, renderer: OffscreenRenderer) {
        let url = try #require(Bundle.module.url(forResource: "cube", withExtension: "glb", subdirectory: "Fixtures"))
        let asset = try GLTFLoader.load(contentsOf: url)
        let device = try #require(RenderDevice.shared)
        return (asset, try GPUModel(asset, device: device), try OffscreenRenderer(device: device))
    }

    /// A floor (y = 0, ±1) and a back wall (z = -1, up to y = 2) forming an inner corner along z = -1, double sided.
    static func cornerAsset(metallic: Float = 0, roughness: Float = 0.8,
                            base: SIMD4<Float> = SIMD4(0.8, 0.8, 0.8, 1)) -> Model3DAsset {
        var m = PBRKit.material(base: base, metallic: metallic, roughness: roughness)
        m.doubleSided = true
        var asset = Model3DAsset(materials: [m])
        asset.appendPrimitive(
            positions: [SIMD3(-1, 0, -1), SIMD3(1, 0, -1), SIMD3(1, 0, 1), SIMD3(-1, 0, 1)],
            normals: Array(repeating: SIMD3(0, 1, 0), count: 4), indices: [0, 3, 2, 0, 2, 1], material: 0)
        asset.appendPrimitive(
            positions: [SIMD3(-1, 0, -1), SIMD3(1, 0, -1), SIMD3(1, 2, -1), SIMD3(-1, 2, -1)],
            normals: Array(repeating: SIMD3(0, 0, 1), count: 4), indices: [0, 1, 2, 0, 2, 3], material: 0)
        return asset
    }

    private static func cornerCamera(_ asset: Model3DAsset) -> Camera3D {
        Camera3D.framing(asset.bounds, azimuth: 0.35, elevation: 28 * .pi / 180)
    }

    private static func pixel(of point: SIMD3<Float>, camera: Camera3D, size: Int) throws -> (Int, Int) {
        let p = try #require(camera.project(point, aspect: 1))
        return (Int((p.x * Float(size)).rounded()), Int(((1 - p.y) * Float(size)).rounded()))
    }

    private static func tracing(shadows: Bool = false, ao: Bool = false, reflections: Bool = false,
                                samples: Int = 16) -> RayTracing {
        RayTracing(enabled: true, shadows: shadows, ambientOcclusion: ao, reflections: reflections, aoRadius: 0.3,
                   reflectionMaxRoughness: 0.6, samples: samples)
    }

    private static func settings(_ rt: RayTracing) -> RenderSettings {
        var s = PBRKit.settings(background: .color(SIMD4(0.2, 0.2, 0.2, 1)))
        s.rayTracing = rt
        return s
    }

    // MARK: Acceleration structure

    @Test(.enabled(if: rayTracingGPU)) func theAccelerationStructureBuildsOnceAndOnlyWhenTraced() throws {
        let (asset, model, renderer) = try Self.cube()
        let camera = Camera3D.framing(asset.bounds)
        let env = try PBRKit.uniform(1)
        var plain = PBRKit.settings()
        plain.lightRig = .studio
        _ = try renderer.render(model, camera: camera, width: 64, height: 64, settings: plain, environment: env)
        #expect(model.accelerationStructure == nil && model.lastBuildMilliseconds == nil)

        var traced = plain
        traced.rayTracing = Self.tracing(shadows: true, ao: true, reflections: true, samples: 2)
        _ = try renderer.render(model, camera: camera, width: 64, height: 64, settings: traced, environment: env)
        let first = try #require(model.accelerationStructure)
        let built = try #require(model.lastBuildMilliseconds)
        #expect(built >= 0)
        _ = try renderer.render(model, camera: camera, width: 64, height: 64, settings: traced, environment: env)
        #expect(model.accelerationStructure === first)
        #expect(model.lastBuildMilliseconds == built)
        // Concurrent first calls build one.
        let other = try GPUModel(asset, device: try #require(RenderDevice.shared))
        let results = (0..<4).map { _ in try? other.ensureAccelerationStructure() }
        #expect(results.allSatisfy { $0 != nil && $0! === results[0]! })
    }

    @Test(.enabled(if: rayTracingGPU)) func switchingRayTracingOffGivesTheSameBytes() throws {
        let (asset, model, fresh) = try Self.cube()
        let camera = Camera3D.framing(asset.bounds, azimuth: 0.6, elevation: 22 * .pi / 180)
        let env = try PBRKit.uniform(1)
        var plain = RenderSettings()
        plain.lightRig = .studio
        plain.ground = Ground(enabled: true)
        plain.background = .color(SIMD4(0.45, 0.47, 0.5, 1))
        let a = Bitmap(try fresh.render(model, camera: camera, width: 96, height: 96, settings: plain,
                                        environment: env))
        let (_, _, used) = try Self.cube()
        var traced = plain
        traced.rayTracing = Self.tracing(shadows: true, ao: true, reflections: true, samples: 3)
        let t = Bitmap(try used.render(model, camera: camera, width: 96, height: 96, settings: traced,
                                       environment: env))
        let b = Bitmap(try used.render(model, camera: camera, width: 96, height: 96, settings: plain,
                                       environment: env))
        #expect(a.bytes == b.bytes)
        #expect(t.bytes != a.bytes)
        // Ray tracing disabled in the settings is the plain render too.
        var off = traced
        off.rayTracing.enabled = false
        let c = Bitmap(try used.render(model, camera: camera, width: 96, height: 96, settings: off, environment: env))
        #expect(a.bytes == c.bytes)
    }

    // MARK: Shading

    @Test(.enabled(if: rayTracingGPU)) func ambientOcclusionDarkensAnInnerCorner() throws {
        let asset = Self.cornerAsset()
        let model = try GPUModel(asset, device: try #require(RenderDevice.shared))
        let renderer = try OffscreenRenderer(device: try #require(RenderDevice.shared))
        let camera = Self.cornerCamera(asset)
        let size = 128
        let env = try PBRKit.uniform(1)
        let (cx, cy) = try Self.pixel(of: SIMD3(0, 0.03, -0.96), camera: camera, size: size)
        let (fx, fy) = try Self.pixel(of: SIMD3(0.1, 0, 0.8), camera: camera, size: size)
        let off = Bitmap(try renderer.render(model, camera: camera, width: size, height: size,
                                             settings: Self.settings(RayTracing()), environment: env))
        let on = Bitmap(try renderer.render(model, camera: camera, width: size, height: size,
                                            settings: Self.settings(Self.tracing(ao: true, samples: 32)),
                                            environment: env))
        let cornerOn = on.px(cx, cy).grey, cornerOff = off.px(cx, cy).grey
        #expect(cornerOn < cornerOff - 25, "corner with AO \(cornerOn), without \(cornerOff)")
        // Far from the wall the floor is open.
        #expect(abs(on.px(fx, fy).grey - off.px(fx, fy).grey) < 25)
    }

    @Test(.enabled(if: rayTracingGPU)) func tracedShadowsFallAwayFromTheLight() throws {
        let (asset, model, renderer) = try Self.cube()
        let camera = Camera3D.framing(asset.bounds, azimuth: 0, elevation: 35 * .pi / 180)
        let light = Light3D(azimuth: .pi / 2, elevation: 35 * .pi / 180, intensity: 2, softness: 0.03,
                            castsShadow: true)
        var s = PBRKit.settings()
        s.customLights = [light]
        s.ground = Ground(enabled: true, shadowOpacity: 1, contactShadow: 0)
        s.rayTracing = Self.tracing(shadows: true, samples: 24)
        let size = 192
        let image = Bitmap(try renderer.render(model, camera: camera, width: size, height: size, settings: s,
                                               environment: try PBRKit.uniform(1)))
        let (lx, ly) = try Self.pixel(of: SIMD3(-0.8, -0.5, 0), camera: camera, size: size)
        let (rx, ry) = try Self.pixel(of: SIMD3(0.8, -0.5, 0), camera: camera, size: size)
        let away = image.px(lx, ly).a, toward = image.px(rx, ry).a
        #expect(away > 100 && toward < 20, "away from the light \(away), toward it \(toward)")
    }

    @Test(.enabled(if: rayTracingGPU)) func tracedReflectionsChangeASmoothMetal() throws {
        let asset = Self.cornerAsset(metallic: 1, roughness: 0.05, base: SIMD4(0.9, 0.35, 0.1, 1))
        let model = try GPUModel(asset, device: try #require(RenderDevice.shared))
        let renderer = try OffscreenRenderer(device: try #require(RenderDevice.shared))
        let camera = Self.cornerCamera(asset)
        let size = 128
        let env = try PBRKit.uniform(1)
        let off = Bitmap(try renderer.render(model, camera: camera, width: size, height: size,
                                             settings: Self.settings(RayTracing()), environment: env))
        let on = Bitmap(try renderer.render(model, camera: camera, width: size, height: size,
                                            settings: Self.settings(Self.tracing(reflections: true, samples: 16)),
                                            environment: env))
        var diff = 0.0
        for i in 0..<(size * size * 4) where i % 4 != 3 { diff += abs(Double(on.bytes[i]) - Double(off.bytes[i])) }
        let mean = diff / Double(size * size * 3)
        #expect(mean > 2, "mean difference \(mean)")
        // A rough surface is left to the lookup.
        let rough = Self.cornerAsset(metallic: 1, roughness: 0.9)
        let roughModel = try GPUModel(rough, device: try #require(RenderDevice.shared))
        let a = Bitmap(try renderer.render(roughModel, camera: camera, width: 64, height: 64,
                                           settings: Self.settings(RayTracing()), environment: env))
        let b = Bitmap(try renderer.render(roughModel, camera: camera, width: 64, height: 64,
                                           settings: Self.settings(Self.tracing(reflections: true, samples: 1)),
                                           environment: env))
        #expect(a.bytes == b.bytes)
    }

    @Test(.enabled(if: rayTracingGPU)) func moreSamplesGiveACleanerImage() throws {
        let asset = Self.cornerAsset()
        let model = try GPUModel(asset, device: try #require(RenderDevice.shared))
        let renderer = try OffscreenRenderer(device: try #require(RenderDevice.shared))
        let camera = Self.cornerCamera(asset)
        let size = 128
        let env = try PBRKit.uniform(1)
        let (cx, cy) = try Self.pixel(of: SIMD3(0.2, 0.2, -0.97), camera: camera, size: size)
        func variance(_ samples: Int) throws -> Double {
            let image = Bitmap(try renderer.render(model, camera: camera, width: size, height: size,
                                                   settings: Self.settings(Self.tracing(ao: true, samples: samples)),
                                                   environment: env))
            return image.stats(x: (cx - 4)..<(cx + 4), y: (cy - 4)..<(cy + 4)).variance
        }
        let one = try variance(1), many = try variance(32)
        #expect(many < one, "variance with 1 sample \(one), with 32 \(many)")
    }

    // MARK: The live view

    @MainActor @Test(.enabled(if: rayTracingGPU)) func theViewAccumulatesWhenStillAndRestartsOnChange() throws {
        let device = try #require(RenderDevice.shared)
        let url = try #require(Bundle.module.url(forResource: "cube", withExtension: "glb", subdirectory: "Fixtures"))
        let v = Render3DView(device: device)
        v.environmentOverride = try PBRKit.uniform(1)
        var seen = [(Int, Int)]()
        v.onAccumulation = { seen.append(($0, $1)) }
        var now: CFTimeInterval = 100
        v.clock = { now }
        v.settings.rayTracing = Self.tracing(shadows: true, ao: true, reflections: true, samples: 6)
        v.settings.rayTracing.whileMoving = false   // the raster path (DenoisedViewTests covers the denoised one)
        v.model = try GPUModel(try GLTFLoader.load(contentsOf: url), device: device)
        let size = CGSize(width: 64, height: 64)

        // Just changed: the camera is "moving", so the first frame is raster and no sample follows yet.
        #expect(try v.stepForTesting(size: size) == .raster)
        #expect(try v.stepForTesting(size: size) == .none)
        #expect(v.accumulatedSamples == 0)
        now += 0.2
        for n in 1...6 {
            #expect(try v.stepForTesting(size: size) == .sample)
            #expect(v.accumulatedSamples == n)
        }
        #expect(seen.last! == (6, 6))
        #expect(try v.stepForTesting(size: size) == .none)   // idle
        #expect(v.accumulatedSamples == 6)

        // A camera change restarts it: raster while moving, samples after 150 ms of stillness.
        v.camera = v.camera.orbited(by: SIMD2(30, 0))
        #expect(v.accumulatedSamples == 0 && seen.last! == (0, 6))
        #expect(try v.stepForTesting(size: size) == .raster)
        #expect(try v.stepForTesting(size: size) == .none)
        now += 0.2
        #expect(try v.stepForTesting(size: size) == .sample)
        #expect(v.accumulatedSamples == 1)

        // A settings change restarts it too, and turning ray tracing off goes back to plain frames.
        v.settings.exposure = 0.5
        #expect(v.accumulatedSamples == 0)
        v.settings.rayTracing.enabled = false
        #expect(try v.stepForTesting(size: size) == .raster)
        #expect(try v.stepForTesting(size: size) == .none)
    }

    // MARK: Look check

    /// The cube and the inner corner with the studio rig and the ground, 64 samples: written to the temp folder for
    /// a look. Runs only with AISTUDIO_LOOK_CHECK set.
    @Test(.enabled(if: rayTracingGPU && ProcessInfo.processInfo.environment["AISTUDIO_LOOK_CHECK"] != nil))
    func writesLookCheckPictures() throws {
        let device = try #require(RenderDevice.shared)
        let env = try EnvironmentMap.bundled(.studio, device: device)
        let (cubeAsset, cubeModel, renderer) = try Self.cube()
        let corner = Self.cornerAsset(metallic: 0, roughness: 0.55, base: SIMD4(0.75, 0.72, 0.68, 1))
        let cornerModel = try GPUModel(corner, device: device)
        let shiny = Self.cornerAsset(metallic: 1, roughness: 0.12, base: SIMD4(0.9, 0.6, 0.3, 1))
        let shinyModel = try GPUModel(shiny, device: device)
        let jobs: [(String, Model3DAsset, GPUModel, RenderSettings.Background)] = [
            ("cube", cubeAsset, cubeModel, .color(SIMD4(0.45, 0.47, 0.5, 1))),
            ("corner", corner, cornerModel, .color(SIMD4(0.45, 0.47, 0.5, 1))),
            ("shiny-corner", shiny, shinyModel, .color(SIMD4(0.45, 0.47, 0.5, 1))),
        ]
        for (name, asset, model, background) in jobs {
            var s = RenderSettings()
            s.lightRig = .studio
            s.ground = Ground(enabled: true)
            s.background = background
            s.rayTracing = Self.tracing(shadows: true, ao: true, reflections: true, samples: 64)
            let camera = Camera3D.framing(asset.bounds, azimuth: 0.6, elevation: 22 * .pi / 180)
            let image = try renderer.render(model, camera: camera, width: 768, height: 768, settings: s,
                                            environment: env)
            let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("render3d-rt-\(name).png")
            let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
            CGImageDestinationAddImage(dest, image, nil)
            #expect(CGImageDestinationFinalize(dest))
            print("[look] \(url.path)")
        }
    }
}
