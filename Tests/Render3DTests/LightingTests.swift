import CoreGraphics
import Foundation
import ImageIO
import Testing
import simd
@testable import Render3D

private let gpu = RenderDevice.shared != nil

/// The studio light rig and the ground shadow catcher.
struct LightingTests {
    // MARK: Layouts and presets (no GPU)

    @Test func gpuStructSizesAreFixed() {
        #expect(MemoryLayout<LightGPU>.size == 32 && MemoryLayout<LightGPU>.stride == 32)
        #expect(MemoryLayout<LightingGPU>.size == 352 && MemoryLayout<LightingGPU>.stride == 352)
        #expect(MemoryLayout<PassGPU>.size == 80 && MemoryLayout<PassGPU>.stride == 80)
        #expect(MemoryLayout<LightingGPU>.offset(of: \.shadowMatrix) == 128)
        #expect(MemoryLayout<LightingGPU>.offset(of: \.ground) == 256)
        #expect(MemoryLayout<LightingGPU>.offset(of: \.contactRect) == 272)
        #expect(MemoryLayout<LightingGPU>.offset(of: \.shadowParams) == 288)
        #expect(MemoryLayout<LightingGPU>.offset(of: \.lightCount) == 304)
        #expect(MemoryLayout<LightingGPU>.offset(of: \.shadowMap) == 320)
        #expect(MemoryLayout<LightingGPU>.offset(of: \.linearClampSampler) == 344)
        #expect(ShaderSlot.pass == 8 && ShaderSlot.lighting == 9 && ShaderSlot.meshletRange == 13 && ShaderSlot.lineInstances == 14 && ShaderSlot.lineParams == 15 && ShaderSlot.count == 16)
    }

    @Test func lightDirectionsAreUnitVectors() {
        for az in stride(from: Float(-3), through: 3, by: 0.7) {
            for el in stride(from: Float(-1.5), through: 1.5, by: 0.5) {
                let d = Light3D(azimuth: az, elevation: el, intensity: 1).direction
                #expect(abs(simd_length(d) - 1) < 1e-5)
            }
        }
        let front = Light3D(azimuth: 0, elevation: 0, intensity: 1).direction
        #expect(simd_length(front - SIMD3(0, 0, 1)) < 1e-6)
        let up = Light3D(azimuth: 0.4, elevation: .pi / 2, intensity: 1).direction
        #expect(simd_length(up - SIMD3(0, 1, 0)) < 1e-6)
        let right = Light3D(azimuth: .pi / 2, elevation: 0, intensity: 1).direction
        #expect(simd_length(right - SIMD3(1, 0, 0)) < 1e-6)
    }

    @Test func presetsFitTheTable() {
        for rig in LightRig.allCases {
            let lights = rig.lights
            #expect(lights.count <= Light3D.maxCount)
            #expect(lights.filter(\.castsShadow).count <= Light3D.maxShadowCasters)
        }
        #expect(LightRig.none.lights.isEmpty)
        #expect(!LightRig.studio.lights.isEmpty && !LightRig.soft.lights.isEmpty && !LightRig.dramatic.lights.isEmpty)

        var s = RenderSettings()
        s.lightRig = .studio
        #expect(s.lights == LightRig.studio.lights)
        let custom = [Light3D(azimuth: 1, elevation: 0.5, intensity: 2)]
        s.customLights = custom
        #expect(s.lights == custom)
        s.customLights = Array(repeating: Light3D(azimuth: 0, elevation: 0.3, intensity: 1), count: 7)
        #expect(s.lights.count == Light3D.maxCount)
        s.customLights = []
        #expect(s.lights.isEmpty)
    }

    @Test func shadowMatrixMapsTheBoundsIntoTheBox() {
        let dir = Light3D(azimuth: -0.7, elevation: 0.9, intensity: 1).direction
        let center = SIMD3<Float>(1, 2, 3)
        let r: Float = 2
        let m = LightingMath.shadowMatrix(direction: dir, center: center, radius: r)
        func clip(_ p: SIMD3<Float>) -> SIMD4<Float> { m * SIMD4(p, 1) }
        let c = clip(center)
        #expect(abs(c.x) < 1e-5 && abs(c.y) < 1e-5 && abs(c.z - 1.5 / 7.5) < 1e-5)
        // The sphere around the centre stays inside the box; the near side is at z 0.1, the far side at 0.3.
        let nearSide = clip(center + dir * r), farSide = clip(center - dir * r)
        #expect(nearSide.z < c.z && farSide.z > c.z && nearSide.z > 0 && farSide.z < 1)
        #expect(abs(clip(center + SIMD3(0, 0, 0)).w - 1) < 1e-6)
    }

    // MARK: Rendering

    private static func cube() throws -> (asset: Model3DAsset, model: GPUModel, renderer: OffscreenRenderer) {
        let url = try #require(Bundle.module.url(forResource: "cube", withExtension: "glb", subdirectory: "Fixtures"))
        let asset = try GLTFLoader.load(contentsOf: url)
        let device = try #require(RenderDevice.shared)
        return (asset, try GPUModel(asset, device: device), try OffscreenRenderer(device: device))
    }

    /// Where a world point lands in a `size`² image.
    private static func pixel(of point: SIMD3<Float>, camera: Camera3D, size: Int) throws -> (Int, Int) {
        let p = try #require(camera.project(point, aspect: 1))
        return (Int((p.x * Float(size)).rounded()), Int(((1 - p.y) * Float(size)).rounded()))
    }

    private static func settings(rig: LightRig = .none, ground: Bool, custom: [Light3D]? = nil,
                                 contact: Float = 0.55) -> RenderSettings {
        var s = PBRKit.settings()
        s.lightRig = rig
        s.customLights = custom
        s.ground = Ground(enabled: ground, shadowOpacity: 0.6, contactShadow: contact)
        return s
    }

    @Test(.enabled(if: gpu)) func groundCatcherDarkensTransparentImage() throws {
        let (asset, model, renderer) = try Self.cube()
        let camera = Camera3D.framing(asset.bounds)
        let env = try PBRKit.uniform(1)
        let size = 192
        // On the ground beside the cube, inside the key light's shadow.
        let (x, y) = try Self.pixel(of: SIMD3(0.75, -0.5, -0.3), camera: camera, size: size)
        let on = Bitmap(try renderer.render(model, camera: camera, width: size, height: size,
                                            settings: Self.settings(rig: .studio, ground: true), environment: env))
        let off = Bitmap(try renderer.render(model, camera: camera, width: size, height: size,
                                             settings: Self.settings(rig: .studio, ground: false), environment: env))
        #expect(on.px(x, y).a > 13, "shadow alpha \(on.px(x, y).a)")   // > 0.05
        #expect(off.px(x, y).a == 0)
        // The far bottom corner is lit and far from the shadow.
        #expect(on.px(0, size - 1).a == 0)
        #expect(on.px(size - 1, size - 1).a == 0)
    }

    @Test(.enabled(if: gpu)) func directionalShadowFallsAwayFromTheLight() throws {
        let (asset, model, renderer) = try Self.cube()
        let camera = Camera3D.framing(asset.bounds, azimuth: 0, elevation: 35 * .pi / 180)
        let light = Light3D(azimuth: .pi / 2, elevation: 35 * .pi / 180, intensity: 2, softness: 0.03,
                            castsShadow: true)
        var s = Self.settings(ground: true, custom: [light], contact: 0)
        s.ground.shadowOpacity = 1
        let size = 192
        let image = Bitmap(try renderer.render(model, camera: camera, width: size, height: size, settings: s,
                                               environment: try PBRKit.uniform(1)))
        let (lx, ly) = try Self.pixel(of: SIMD3(-0.8, -0.5, 0), camera: camera, size: size)
        let (rx, ry) = try Self.pixel(of: SIMD3(0.8, -0.5, 0), camera: camera, size: size)
        let away = image.px(lx, ly).a, toward = image.px(rx, ry).a
        #expect(away > 100 && toward < 20, "away from the light \(away), toward it \(toward)")
    }

    @Test(.enabled(if: gpu)) func aFaceTurnedTowardALightIsBrighter() throws {
        let m = PBRKit.material(base: SIMD4(0.8, 0.8, 0.8, 1), metallic: 0, roughness: 0.6)
        let asset = PBRKit.sphere(m)
        let device = try #require(RenderDevice.shared)
        let model = try GPUModel(asset, device: device)
        let renderer = try OffscreenRenderer(device: device)
        let camera = PBRKit.front
        let env = try PBRKit.uniform(0.2)
        func centre(_ lights: [Light3D]?) throws -> Int {
            var s = PBRKit.settings()
            s.customLights = lights
            let b = Bitmap(try renderer.render(model, camera: camera, width: 64, height: 64, settings: s,
                                               environment: env))
            return b.px(32, 32).r
        }
        let none = try centre(nil)
        let front = try centre([Light3D(azimuth: 0, elevation: 0, intensity: 2, softness: 0.03)])
        let behind = try centre([Light3D(azimuth: .pi, elevation: 0, intensity: 2, softness: 0.03)])
        #expect(front > none + 40, "front \(front) none \(none)")
        #expect(abs(behind - none) <= 6, "behind \(behind) none \(none)")
    }

    @Test(.enabled(if: gpu)) func lightingRebuildsOnlyOnChange() throws {
        let (asset, model, renderer) = try Self.cube()
        let env = try PBRKit.uniform(1)
        let camera = Camera3D.framing(asset.bounds)
        func render(_ s: RenderSettings, camera: Camera3D) throws {
            _ = try renderer.render(model, camera: camera, width: 32, height: 32, settings: s, environment: env)
        }
        let studio = Self.settings(rig: .studio, ground: true)
        try render(studio, camera: camera)
        let first = renderer.lightingStats.rebuilds
        try render(studio, camera: camera)
        #expect(renderer.lightingStats.rebuilds == first)
        try render(studio, camera: .framing(asset.bounds, azimuth: 2, elevation: 0.5))
        #expect(renderer.lightingStats.rebuilds == first)
        var exposure = studio
        exposure.exposure = 1
        try render(exposure, camera: camera)   // not a lighting input
        #expect(renderer.lightingStats.rebuilds == first)
        try render(Self.settings(rig: .dramatic, ground: true), camera: camera)
        #expect(renderer.lightingStats.rebuilds == first + 1)
        try render(Self.settings(rig: .dramatic, ground: false), camera: camera)
        #expect(renderer.lightingStats.rebuilds == first + 2)
        // A view mode that isn't lit skips lights and ground: one rebuild to the empty table, none after.
        var normals = Self.settings(rig: .dramatic, ground: true)
        normals.viewMode = .normals
        try render(normals, camera: camera)
        let afterNormals = renderer.lightingStats.rebuilds
        normals.viewMode = .baseColor
        try render(normals, camera: camera)
        #expect(renderer.lightingStats.rebuilds == afterNormals)
        // Another model is another key.
        let other = try GPUModel(asset, device: try #require(RenderDevice.shared))
        #expect(other.generation != model.generation)
        _ = try renderer.render(other, camera: camera, width: 32, height: 32, settings: studio, environment: env)
        #expect(renderer.lightingStats.rebuilds == afterNormals + 1)
    }

    @Test(.enabled(if: gpu)) func linearRenderCarriesTheGroundShadow() throws {
        let (asset, model, renderer) = try Self.cube()
        let camera = Camera3D.framing(asset.bounds)
        let size = 128
        let (x, y) = try Self.pixel(of: SIMD3(0.75, -0.5, -0.3), camera: camera, size: size)
        func alpha(ground: Bool) throws -> Float {
            let image = try renderer.renderLinear(model, views: [OffscreenView(camera: camera, width: size, height: size)],
                                                  settings: Self.settings(rig: .studio, ground: ground),
                                                  environment: try PBRKit.uniform(1))[0]
            return Float(Float16(bitPattern: image.pixels[(y * size + x) * 4 + 3]))
        }
        #expect(try alpha(ground: true) > 0.05)
        #expect(try alpha(ground: false) == 0)
    }

    // MARK: Look check

    /// Writes the look-check pictures to the temporary directory (for tuning the presets by eye). Only with
    /// AISTUDIO_LOOK_CHECK=1 in the environment (through xcodebuild: TEST_RUNNER_AISTUDIO_LOOK_CHECK=1), so ordinary
    /// runs don't write files.
    @Test(.enabled(if: gpu && ProcessInfo.processInfo.environment["AISTUDIO_LOOK_CHECK"] == "1"))
    func writesLookCheckPictures() throws {
        let (asset, model, renderer) = try Self.cube()
        let device = try #require(RenderDevice.shared)
        let env = try EnvironmentMap.bundled(.studio, device: device)
        let camera = Camera3D.framing(asset.bounds, azimuth: 0.6, elevation: 22 * .pi / 180)
        for (name, rig) in [("studio", LightRig.studio), ("dramatic", .dramatic), ("soft", .soft)] {
            var s = RenderSettings()
            s.lightRig = rig
            s.ground = Ground(enabled: true)
            s.background = .color(SIMD4(0.45, 0.47, 0.5, 1))
            let image = try renderer.render(model, camera: camera, width: 768, height: 768, settings: s,
                                            environment: env)
            let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("render3d-lighting-\(name).png")
            let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
            CGImageDestinationAddImage(dest, image, nil)
            #expect(CGImageDestinationFinalize(dest))
            print("[look] \(url.path)")
        }
    }
}
