import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import Render3D

private let denoiserGPU = RenderDevice.shared.map { $0.supportsRayTracing && DenoisedUpscaler.isSupported($0) } ?? false

/// The live view's denoised ray-traced frames while the camera moves (MetalFX denoised upscaling of one traced sample
/// at half size), and the hand-over to the full-size accumulation once the camera is still.
@MainActor
struct DenoisedViewTests {
    private static let size = CGSize(width: 128, height: 128)

    private static func tracing(samples: Int = 64) -> RayTracing {
        RayTracing(enabled: true, shadows: true, ambientOcclusion: true, reflections: true, samples: samples)
    }

    /// A view on the inner-corner fixture (creases for AO, a floor for shadows) under a uniform environment and the
    /// studio rig, its clock under the test's control.
    private static func view(background: RenderSettings.Background = .color(SIMD4(0.45, 0.47, 0.5, 1)),
                             samples: Int = 64) throws -> (Render3DView, (CFTimeInterval) -> Void) {
        let device = try #require(RenderDevice.shared)
        let v = Render3DView(device: device)
        v.environmentOverride = try PBRKit.uniform(0.8)
        var now: CFTimeInterval = 100
        v.clock = { now }
        var s = RenderSettings()
        s.background = background
        s.lightRig = .studio
        s.rayTracing = tracing(samples: samples)
        v.settings = s
        let asset = RayTracingTests.cornerAsset(metallic: 0, roughness: 0.5, base: SIMD4(0.75, 0.72, 0.68, 1))
        v.model = try GPUModel(asset, device: device)
        v.camera = OrbitCamera.framing(asset.bounds)
        return (v, { now += $0 })
    }

    /// BGRA premultiplied bytes of the view's last frame.
    private static func bytes(_ v: Render3DView) throws -> [UInt8] {
        let image = try v.testImage(size: size)
        return [UInt8](image.dataProvider!.data! as Data)
    }

    private static func meanAbsoluteDifference(_ a: [UInt8], _ b: [UInt8]) -> Double {
        var sum = 0
        for i in 0..<min(a.count, b.count) where i % 4 != 3 { sum += abs(Int(a[i]) - Int(b[i])) }
        return Double(sum) / Double(a.count / 4 * 3)
    }

    /// The fully accumulated reference of the current camera (samples until the view goes idle).
    private static func reference(_ v: Render3DView, advance: (CFTimeInterval) -> Void) throws -> [UInt8] {
        advance(1)
        while try v.stepForTesting(size: size) != .none {}
        return try bytes(v)
    }

    /// Wireframe: moving frames are raster (sharp edges every frame, no half-size trace blended over time); the still
    /// image still accumulates traced samples.
    @Test(.enabled(if: denoiserGPU)) func wireframeMovesWithRasterFrames() throws {
        let (v, advance) = try Self.view(samples: 4)
        v.settings.viewMode = .wireframe
        #expect(try v.stepForTesting(size: Self.size) == .raster)
        v.camera = v.camera.orbited(by: SIMD2(10, 0))
        #expect(try v.stepForTesting(size: Self.size) == .raster)
        advance(0.2)
        #expect(try v.stepForTesting(size: Self.size) == .sample)
        v.settings.viewMode = .clay
        v.camera = v.camera.orbited(by: SIMD2(10, 0))
        #expect(try v.stepForTesting(size: Self.size) == .denoised)
    }

    @Test(.enabled(if: denoiserGPU)) func movingFramesAreDenoisedAndStillOnesAccumulate() throws {
        let (v, advance) = try Self.view(samples: 20)
        #expect(try v.stepForTesting(size: Self.size) == .denoised)
        #expect(try v.stepForTesting(size: Self.size) == .none)
        v.camera = v.camera.orbited(by: SIMD2(10, 0))
        #expect(try v.stepForTesting(size: Self.size) == .denoised)
        advance(0.2)
        for n in 1...20 {
            #expect(try v.stepForTesting(size: Self.size) == .sample)
            #expect(v.accumulatedSamples == n)
        }
        #expect(try v.stepForTesting(size: Self.size) == .none)

        // Off: raster frames while moving, as before.
        v.settings.rayTracing.whileMoving = false
        #expect(try v.stepForTesting(size: Self.size) == .raster)
    }

    /// Orbiting in small steps (the denoiser follows with its history), the last denoised frame is close to the
    /// 64-sample accumulation of the same camera. Also picks MetalFX's jitter sign: the right one is the closer.
    @Test(.enabled(if: denoiserGPU)) func denoisedFramesAreCloseToTheAccumulatedImage() throws {
        var errors = [Float: Double]()
        for sign: Float in [1, -1] {
            Render3DView.denoiseJitterSign = sign
            let (v, advance) = try Self.view()
            for _ in 0..<12 {
                v.camera = v.camera.orbited(by: SIMD2(2, 0))
                #expect(try v.stepForTesting(size: Self.size) == .denoised)
            }
            let denoised = try Self.bytes(v)
            let reference = try Self.reference(v, advance: advance)
            errors[sign] = Self.meanAbsoluteDifference(denoised, reference)
            if ProcessInfo.processInfo.environment["AISTUDIO_LOOK_CHECK"] != nil {
                Self.write(try v.testImage(size: Self.size), "denoise-reference")
            }
        }
        Render3DView.denoiseJitterSign = 1
        print("[perf] denoised vs 64-sample reference, mean |Δ| per 8-bit channel: sign +1 \(errors[1]!), "
              + "sign -1 \(errors[-1]!)")
        #expect(errors[1]! < 8)
        #expect(errors[1]! <= errors[-1]! + 0.5)
    }

    /// MetalFX drops alpha; the composite rebuilds it, so a transparent background stays transparent and the model
    /// stays opaque (the app draws the viewer over its own backdrop).
    @Test(.enabled(if: denoiserGPU)) func transparentBackgroundKeepsItsAlpha() throws {
        let (v, _) = try Self.view(background: .transparent)
        // The floor tilts away at the corners of the frame; frame from far so the corners are empty.
        var far = v.camera
        far.distance *= 3
        v.camera = far
        for _ in 0..<6 {
            v.camera = v.camera.orbited(by: SIMD2(1, 0))
            #expect(try v.stepForTesting(size: Self.size) == .denoised)
        }
        let b = try Self.bytes(v)
        let w = Int(Self.size.width)
        func alpha(_ x: Int, _ y: Int) -> UInt8 { b[(y * w + x) * 4 + 3] }
        #expect(alpha(2, 2) < 8)
        #expect(alpha(w - 3, 2) < 8)
        #expect(alpha(w / 2, w / 2) > 247)
        if ProcessInfo.processInfo.environment["AISTUDIO_LOOK_CHECK"] != nil {
            Self.write(try v.testImage(size: Self.size), "denoise-transparent")
        }
    }

    /// Timing: a denoised frame at 512² (a 256² traced G-buffer) against one full-size accumulated sample.
    @Test(.enabled(if: denoiserGPU)) func denoisedFrameTiming() throws {
        let (v, advance) = try Self.view()
        let size = CGSize(width: 512, height: 512)
        _ = try v.stepForTesting(size: size)   // targets, pipelines, the acceleration structure, MetalFX
        var denoised = [Double]()
        for _ in 0..<10 {
            v.camera = v.camera.orbited(by: SIMD2(1, 0))
            let start = DispatchTime.now().uptimeNanoseconds
            _ = try v.stepForTesting(size: size)
            denoised.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
        }
        advance(1)
        _ = try v.stepForTesting(size: size)
        var samples = [Double]()
        for _ in 0..<10 {
            let start = DispatchTime.now().uptimeNanoseconds
            _ = try v.stepForTesting(size: size)
            samples.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
        }
        let d = denoised.sorted()[5], s = samples.sorted()[5]
        print(String(format: "[perf] live view 512x512: denoised frame %.2f ms, accumulated sample %.2f ms (median, "
                     + "wall clock incl. wait)", d, s))
        #expect(d < 200)
    }

    /// For a look: the cube and the shiny corner at 512², studio rig and ground, the denoised frame after a short
    /// orbit and the 64-sample accumulation of the same camera. Runs only with AISTUDIO_LOOK_CHECK set.
    @Test(.enabled(if: denoiserGPU && ProcessInfo.processInfo.environment["AISTUDIO_LOOK_CHECK"] != nil))
    func writesLookCheckPictures() throws {
        let device = try #require(RenderDevice.shared)
        let url = try #require(Bundle.module.url(forResource: "cube", withExtension: "glb", subdirectory: "Fixtures"))
        let cube = try GLTFLoader.load(contentsOf: url)
        let shiny = RayTracingTests.cornerAsset(metallic: 1, roughness: 0.12, base: SIMD4(0.9, 0.6, 0.3, 1))
        let size = CGSize(width: 512, height: 512)
        for (name, asset, background) in [("cube", cube, RenderSettings.Background.transparent),
                                          ("shiny", shiny, .color(SIMD4(0.45, 0.47, 0.5, 1)))] {
            let v = Render3DView(device: device)
            v.environmentOverride = try EnvironmentMap.bundled(.studio, device: device)
            var now: CFTimeInterval = 100
            v.clock = { now }
            var s = RenderSettings()
            s.background = background
            s.lightRig = .studio
            s.ground = Ground(enabled: true)
            s.rayTracing = Self.tracing()
            v.settings = s
            v.model = try GPUModel(asset, device: device)
            v.camera = OrbitCamera.framing(asset.bounds).orbited(by: SIMD2(-40, 0))
            for _ in 0..<20 {
                v.camera = v.camera.orbited(by: SIMD2(2, 0))
                _ = try v.stepForTesting(size: size)
            }
            Self.write(try v.testImage(size: size), "denoise-\(name)-moving")
            now += 1
            while try v.stepForTesting(size: size) != .none {}
            Self.write(try v.testImage(size: size), "denoise-\(name)-still")
        }
    }

    private static func write(_ image: CGImage, _ name: String) {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("render3d-\(name).png")
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, image, nil)
        _ = CGImageDestinationFinalize(dest)
        print("[look] \(url.path)")
    }
}
