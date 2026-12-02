import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import Render3D

private let interpolatorGPU = RenderDevice.shared.map {
    $0.supportsRayTracing && DenoisedUpscaler.isSupported($0) && FrameInterpolator.isSupported($0)
} ?? false

/// Auto mode's decision and the setting's coding: plain data, no GPU.
struct FrameInterpolationPolicyTests {
    @Test func turnsOnWhenFramesMissTheRefreshAndOffOnceTheyFitEasily() {
        var p = FrameInterpolationPolicy()
        let interval = 1.0 / 120   // 8.33 ms
        for _ in 0..<10 { p.record(frameMilliseconds: 4, displayInterval: interval) }
        #expect(!p.active)
        // A one-off slow frame (a warm-up) doesn't turn it on; a run of them does.
        p.record(frameMilliseconds: 200, displayInterval: interval)
        p.record(frameMilliseconds: 4, displayInterval: interval)
        #expect(!p.active)
        for _ in 0..<3 { p.record(frameMilliseconds: 12, displayInterval: interval) }
        #expect(!p.active)
        p.record(frameMilliseconds: 12, displayInterval: interval)
        #expect(p.active)
        #expect(p.frameMilliseconds == 12)
        // Between the two thresholds it stays on (no flipping every frame) ...
        for _ in 0..<20 { p.record(frameMilliseconds: 6, displayInterval: interval) }
        #expect(p.active)
        // ... and goes off once the frames fit easily.
        for _ in 0..<20 { p.record(frameMilliseconds: 3, displayInterval: interval) }
        #expect(!p.active)
        p.reset()
        #expect(p == FrameInterpolationPolicy())
    }

    @Test func settingsSavedBeforeTheFieldDecodeToAuto() throws {
        let old = #"{"enabled":true,"samples":32,"whileMoving":true,"movingScale":2}"#
        let r = try JSONDecoder().decode(RayTracing.self, from: Data(old.utf8))
        #expect(r.frameInterpolation == .auto)
        #expect(r.samples == 32)
        var changed = r
        changed.frameInterpolation = .always
        let back = try JSONDecoder().decode(RayTracing.self, from: JSONEncoder().encode(changed))
        #expect(back == changed)
    }
}

/// The live view's in-between frames: MetalFX frame interpolation of consecutive denoised moving frames.
@MainActor
struct FrameInterpolationViewTests {
    private static let size = CGSize(width: 128, height: 128)

    private static func view(background: RenderSettings.Background = .color(SIMD4(0.45, 0.47, 0.5, 1)),
                             mode: RayTracing.FrameInterpolation = .always,
                             samples: Int = 16) throws -> (Render3DView, (CFTimeInterval) -> Void) {
        let device = try #require(RenderDevice.shared)
        let v = Render3DView(device: device)
        v.environmentOverride = try PBRKit.uniform(0.8)
        var now: CFTimeInterval = 100
        v.clock = { now }
        var s = RenderSettings()
        s.background = background
        s.lightRig = .studio
        s.rayTracing = RayTracing(enabled: true, samples: samples, frameInterpolation: mode)
        v.settings = s
        let asset = RayTracingTests.cornerAsset(metallic: 0, roughness: 0.5, base: SIMD4(0.75, 0.72, 0.68, 1))
        v.model = try GPUModel(asset, device: device)
        v.camera = OrbitCamera.framing(asset.bounds)
        return (v, { now += $0 })
    }

    private static func bytes(_ image: CGImage) -> [UInt8] { [UInt8](image.dataProvider!.data! as Data) }

    private static func meanAbsoluteDifference(_ a: [UInt8], _ b: [UInt8]) -> Double {
        var sum = 0
        for i in 0..<min(a.count, b.count) where i % 4 != 3 { sum += abs(Int(a[i]) - Int(b[i])) }
        return Double(sum) / Double(a.count / 4 * 3)
    }

    /// Orbiting 8° a frame: MetalFX passes the newest frame through while it warms up (no in-between frame yet),
    /// then each in-between frame is closer to a denoised frame of the halfway camera than to either traced frame
    /// it came from. A still camera hands over to accumulation, and `.off` gives plain denoised frames.
    @Test(.enabled(if: interpolatorGPU)) func inBetweenFramesSitHalfwayBetweenTheTracedOnes() throws {
        let (v, advance) = try Self.view()
        let (half, _) = try Self.view(mode: .off)
        var interpolated = [Bool]()
        var previous = [UInt8](), newest = [UInt8](), between = [UInt8](), halfway = [UInt8]()
        for k in 0..<8 {
            if k > 0 {
                half.camera = half.camera.orbited(by: SIMD2(4, 0))
                #expect(try half.stepForTesting(size: Self.size) == .denoised)
                halfway = Self.bytes(try half.testImage(size: Self.size))
                half.camera = half.camera.orbited(by: SIMD2(4, 0))
                #expect(try half.stepForTesting(size: Self.size) == .denoised)
                v.camera = v.camera.orbited(by: SIMD2(8, 0))
            }
            #expect(try v.stepForTesting(size: Self.size) == .interpolated)
            interpolated.append(v.lastFrameInterpolated)
            previous = newest
            newest = Self.bytes(try v.testImage(size: Self.size))
            if v.lastFrameInterpolated { between = Self.bytes(try v.testInterpolatedImage(size: Self.size)) }
        }
        #expect(interpolated == [false, false] + Array(repeating: true, count: 6))
        let toHalfway = Self.meanAbsoluteDifference(between, halfway)
        let toNewest = Self.meanAbsoluteDifference(between, newest)
        let toPrevious = Self.meanAbsoluteDifference(between, previous)
        print(String(format: "[perf] in-between frame, mean |Δ| per 8-bit channel: to the halfway camera %.2f, to the "
                     + "newest traced frame %.2f, to the previous one %.2f", toHalfway, toNewest, toPrevious))
        #expect(toHalfway < toNewest)
        #expect(toHalfway < toPrevious)

        advance(0.2)
        #expect(try v.stepForTesting(size: Self.size) == .sample)
        #expect(!v.lastFrameInterpolated)
        v.settings.rayTracing.frameInterpolation = .off
        #expect(try v.stepForTesting(size: Self.size) == .denoised)
    }

    /// MetalFX's interpolated alpha is always 1: the coverage interpolator keeps a transparent background
    /// transparent in the in-between frame, and the model opaque.
    @Test(.enabled(if: interpolatorGPU)) func inBetweenFramesKeepATransparentBackground() throws {
        let (v, _) = try Self.view(background: .transparent)
        var far = v.camera
        far.distance *= 3
        v.camera = far
        for _ in 0..<5 {
            v.camera = v.camera.orbited(by: SIMD2(2, 0))
            #expect(try v.stepForTesting(size: Self.size) == .interpolated)
        }
        #expect(v.lastFrameInterpolated)
        let b = Self.bytes(try v.testInterpolatedImage(size: Self.size))
        let w = Int(Self.size.width)
        func alpha(_ x: Int, _ y: Int) -> UInt8 { b[(y * w + x) * 4 + 3] }
        #expect(alpha(2, 2) < 8)
        #expect(alpha(w - 3, 2) < 8)
        #expect(alpha(w / 2, w / 2) > 247)
        if ProcessInfo.processInfo.environment["AISTUDIO_LOOK_CHECK"] != nil {
            Self.write(try v.testInterpolatedImage(size: Self.size), "interpolated-transparent")
        }
    }

    /// Auto mode from real GPU timestamps: with a display refresh of a second every frame fits and nothing is
    /// interpolated; with an impossibly short one the frames miss it and interpolation turns on.
    @Test(.enabled(if: interpolatorGPU)) func autoModeFollowsTheMeasuredFrameTime() throws {
        let (v, _) = try Self.view(mode: .auto)
        v.displayInterval = 1
        for _ in 0..<6 {
            v.camera = v.camera.orbited(by: SIMD2(2, 0))
            #expect(try v.stepForTesting(size: Self.size) == .denoised)
        }
        let measured = try #require(v.interpolationPolicy.frameMilliseconds)
        #expect(measured > 0)
        v.displayInterval = 0.000_01
        var plans = [Render3DView.FramePlan]()
        for _ in 0..<6 {
            v.camera = v.camera.orbited(by: SIMD2(2, 0))
            plans.append(try v.stepForTesting(size: Self.size))
        }
        print(String(format: "[perf] auto mode: denoised frame GPU time %.2f ms (128x128)", measured))
        #expect(plans.last == .interpolated)
    }

    /// Timing at 512² (a 256² traced G-buffer): a denoised frame against a denoised frame plus its in-between frame
    /// (two MetalFX interpolators with a transparent background, one more tone-map pass).
    @Test(.enabled(if: interpolatorGPU)) func interpolatedFrameTiming() throws {
        let size = CGSize(width: 512, height: 512)
        var medians = [Double]()
        for mode in [RayTracing.FrameInterpolation.off, .always] {
            let (v, _) = try Self.view(background: .transparent, mode: mode)
            for _ in 0..<3 {   // targets, pipelines, MetalFX warm-up
                v.camera = v.camera.orbited(by: SIMD2(1, 0))
                _ = try v.stepForTesting(size: size)
            }
            var times = [Double]()
            for _ in 0..<10 {
                v.camera = v.camera.orbited(by: SIMD2(1, 0))
                let start = DispatchTime.now().uptimeNanoseconds
                _ = try v.stepForTesting(size: size)
                times.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
            }
            medians.append(times.sorted()[5])
        }
        print(String(format: "[perf] live view 512x512: denoised frame %.2f ms, denoised + in-between frame %.2f ms "
                     + "(median, wall clock incl. wait)", medians[0], medians[1]))
        #expect(medians[1] < 200)
    }

    /// For a look: the in-between frame of the shiny corner and the cube at 512², with the traced frames around it.
    /// Runs only with AISTUDIO_LOOK_CHECK set.
    @Test(.enabled(if: interpolatorGPU && ProcessInfo.processInfo.environment["AISTUDIO_LOOK_CHECK"] != nil))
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
            v.clock = { 100 }
            var s = RenderSettings()
            s.background = background
            s.lightRig = .studio
            s.ground = Ground(enabled: true)
            s.rayTracing = RayTracing(enabled: true, frameInterpolation: .always)
            v.settings = s
            v.model = try GPUModel(asset, device: device)
            v.camera = OrbitCamera.framing(asset.bounds).orbited(by: SIMD2(-40, 0))
            for _ in 0..<12 {
                Self.write(try v.testImage(size: size), "interpolated-\(name)-a")
                v.camera = v.camera.orbited(by: SIMD2(4, 0))
                _ = try v.stepForTesting(size: size)
            }
            Self.write(try v.testInterpolatedImage(size: size), "interpolated-\(name)-between")
            Self.write(try v.testImage(size: size), "interpolated-\(name)-b")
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
