import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import Render3D

private let gpu = RenderDevice.shared != nil
private let tracingGPU = RenderDevice.shared?.supportsRayTracing ?? false

/// The post effects end to end: offscreen stills (raster, ray traced, EXR) and the live view, with the scene passes'
/// resolved depth driving depth of field.
@MainActor
struct PostIntegrationTests {
    private static let size = 256
    /// A 0.6 vignette multiplies the corner's linear light by 0.4; after the AgX curve and sRGB encoding that is
    /// still clearly darker, but by much less than 0.4 in 8-bit values.
    private static let darker = 0.9

    /// The cube in front of the sharp studio environment (lots of detail behind it to blur).
    private static func scene() throws -> (OffscreenRenderer, GPUModel, Camera3D, RenderSettings) {
        let device = try #require(RenderDevice.shared)
        let url = try #require(Bundle.module.url(forResource: "cube", withExtension: "glb", subdirectory: "Fixtures"))
        let asset = try GLTFLoader.load(contentsOf: url)
        let model = try GPUModel(asset, device: device)
        var s = RenderSettings()
        s.background = .environment(blur: 0)
        s.lightRig = .studio
        let camera = OrbitCamera.framing(asset.bounds).orbited(by: SIMD2(25, -10)).camera
        return (try OffscreenRenderer(device: device), model, camera, s)
    }

    private static func bytes(_ image: CGImage) -> [UInt8] { [UInt8](image.dataProvider!.data! as Data) }

    /// Mean squared difference between horizontally neighbouring pixels (RGB, 8-bit) inside a box: high for sharp
    /// edges, low once blurred (a blur spreads an edge's step over many pixels; the squares of the smaller steps add
    /// up to much less).
    private static func detail(_ b: [UInt8], x0: Int, y0: Int, x1: Int, y1: Int, width: Int = size) -> Double {
        var sum = 0, n = 0
        for y in y0..<y1 {
            for x in x0..<(x1 - 1) {
                let i = (y * width + x) * 4, j = i + 4
                for c in 0..<3 { let d = Int(b[i + c]) - Int(b[j + c]); sum += d * d }
                n += 3
            }
        }
        return Double(sum) / Double(n)
    }

    private static func luminance(_ b: [UInt8], x: Int, y: Int, width: Int = size) -> Double {
        let i = (y * width + x) * 4
        return (Double(b[i]) + Double(b[i + 1]) + Double(b[i + 2])) / 3
    }

    /// Off by default: the same pixels as before the post stage existed (nothing is encoded).
    @Test(.enabled(if: gpu)) func offByDefaultChangesNothing() throws {
        let (r, model, camera, s) = try Self.scene()
        #expect(!PostProcessor.applies(s))
        var off = s
        off.post.vignette = .init(enabled: false, intensity: 1)
        let a = Self.bytes(try r.render(model, camera: camera, width: Self.size, height: Self.size, settings: s))
        let b = Self.bytes(try r.render(model, camera: camera, width: Self.size, height: Self.size, settings: off))
        #expect(a == b)
        var debug = s
        debug.viewMode = .normals
        debug.post.vignette.enabled = true
        #expect(!PostProcessor.applies(debug))
    }

    /// Depth of field from the resolved depth: focused on the orbit target the cube's sharp face edges stay sharp;
    /// focused far behind it they soften (the cube is then far out of focus).
    @Test(.enabled(if: gpu)) func depthOfFieldFollowsTheFocusDistance() throws {
        let (r, model, camera, base) = try Self.scene()
        var s = base
        s.background = .color(SIMD4(0.6, 0.6, 0.6, 1))
        var near = s, far = s
        near.post.depthOfField = .init(enabled: true, aperture: 1, maxBlur: 0.03)
        far.post.depthOfField = .init(enabled: true, focusDistance: 1000, aperture: 1, maxBlur: 0.03)
        let n = Self.size
        func detail(_ settings: RenderSettings) throws -> Double {
            Self.detail(Self.bytes(try r.render(model, camera: camera, width: n, height: n, settings: settings)),
                        x0: 0, y0: 0, x1: n, y1: n)
        }
        let sharp = try detail(s), focused = try detail(near), blurred = try detail(far)
        print(String(format: "[perf] depth of field, image detail: off %.2f, focused on the cube %.2f, focused "
                     + "far behind it %.2f", sharp, focused, blurred))
        #expect(focused > sharp * 0.85)
        #expect(blurred < sharp * 0.6)
    }

    /// Vignette darkens the corners and leaves the centre; it also reaches ray-traced stills and EXR.
    @Test(.enabled(if: gpu)) func vignetteDarkensCornersInStillsAndEXR() throws {
        let (r, model, camera, base) = try Self.scene()
        var s = base
        s.background = .color(SIMD4(0.6, 0.6, 0.6, 1))
        var v = s
        v.post.vignette = .init(enabled: true, intensity: 0.6, smoothness: 0.6)
        let n = Self.size
        let plain = Self.bytes(try r.render(model, camera: camera, width: n, height: n, settings: s))
        let dark = Self.bytes(try r.render(model, camera: camera, width: n, height: n, settings: v))
        print(String(format: "[perf] vignette 0.6: corner %.0f → %.0f, centre-left %.0f → %.0f (8-bit, tone-mapped)",
                     Self.luminance(plain, x: 2, y: 2), Self.luminance(dark, x: 2, y: 2),
                     Self.luminance(plain, x: 2, y: n / 2), Self.luminance(dark, x: 2, y: n / 2)))
        #expect(Self.luminance(dark, x: 2, y: 2) < Self.luminance(plain, x: 2, y: 2) * Self.darker)
        // The linear EXR path: the corner's linear value drops by about (1 − 0.6).
        let lin = try r.renderLinear(model, views: [OffscreenView(camera: camera, width: n, height: n)], settings: v)[0]
        let linPlain = try r.renderLinear(model, views: [OffscreenView(camera: camera, width: n, height: n)],
                                          settings: s)[0]
        let corner = Float(Float16(bitPattern: lin.pixels[0])), cornerPlain = Float(Float16(bitPattern: linPlain.pixels[0]))
        #expect(corner < cornerPlain * 0.6)
        if tracingGPU {
            var rt = v
            rt.rayTracing = RayTracing(enabled: true, samples: 4)
            let traced = Self.bytes(try r.render(model, camera: camera, width: n, height: n, settings: rt))
            #expect(Self.luminance(traced, x: 2, y: 2) < Self.luminance(plain, x: 2, y: 2) * Self.darker)
            let tracedLinear = try r.renderLinear(model, views: [OffscreenView(camera: camera, width: n, height: n)],
                                                  settings: rt)[0]
            #expect(tracedLinear.pixels.count == n * n * 4)
            #expect(Float(Float16(bitPattern: tracedLinear.pixels[0])) < cornerPlain * 0.6)
        }
    }

    /// The live view applies them too (raster frames, and denoised moving frames with their G-buffer depth).
    @Test(.enabled(if: gpu)) func liveViewAppliesTheEffects() throws {
        let device = try #require(RenderDevice.shared)
        let (_, model, camera, base) = try Self.scene()
        _ = camera
        let v = Render3DView(device: device)
        v.environmentOverride = try PBRKit.uniform(0.8)
        var s = base
        s.background = .color(SIMD4(0.6, 0.6, 0.6, 1))
        v.settings = s
        v.model = model
        let size = CGSize(width: Self.size, height: Self.size)
        _ = try v.stepForTesting(size: size)
        let plain = Self.bytes(try v.testImage(size: size))
        s.post.vignette = .init(enabled: true, intensity: 0.6, smoothness: 0.6)
        s.post.bloom.enabled = true
        s.post.depthOfField.enabled = true
        v.settings = s
        #expect(try v.stepForTesting(size: size) == .raster)
        let dark = Self.bytes(try v.testImage(size: size))
        #expect(Self.luminance(dark, x: 2, y: 2) < Self.luminance(plain, x: 2, y: 2) * Self.darker)
        if tracingGPU && DenoisedUpscaler.isSupported(device) {
            var clock: CFTimeInterval = 100
            v.clock = { clock }
            s.rayTracing = RayTracing(enabled: true, samples: 4, frameInterpolation: .always)
            v.settings = s
            for _ in 0..<4 {
                v.camera = v.camera.orbited(by: SIMD2(3, 0))
                #expect(try v.stepForTesting(size: size) == .interpolated)
            }
            let moving = Self.bytes(try v.testImage(size: size))
            #expect(Self.luminance(moving, x: 2, y: 2) < Self.luminance(plain, x: 2, y: 2) * Self.darker)
            #expect(v.lastFrameInterpolated)
            let between = Self.bytes(try v.testInterpolatedImage(size: size))
            #expect(Self.luminance(between, x: 2, y: 2) < Self.luminance(plain, x: 2, y: 2) * Self.darker)
            clock += 1
            while try v.stepForTesting(size: size) != .none {}
            let still = Self.bytes(try v.testImage(size: size))
            #expect(Self.luminance(still, x: 2, y: 2) < Self.luminance(plain, x: 2, y: 2) * Self.darker)
        }
    }

    /// Timing: a 1024² raster still with and without all three effects.
    @Test(.enabled(if: gpu)) func postEffectsStillTiming() throws {
        let (r, model, camera, base) = try Self.scene()
        var all = base
        all.post = PostEffects(depthOfField: .init(enabled: true), bloom: .init(enabled: true),
                               vignette: .init(enabled: true))
        var medians = [Double]()
        for s in [base, all] {
            _ = try r.render(model, camera: camera, width: 1024, height: 1024, settings: s)
            var times = [Double]()
            for _ in 0..<7 {
                let start = DispatchTime.now().uptimeNanoseconds
                _ = try r.render(model, camera: camera, width: 1024, height: 1024, settings: s)
                times.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
            }
            medians.append(times.sorted()[3])
        }
        print(String(format: "[perf] 1024x1024 still: no post %.2f ms, depth of field + bloom + vignette %.2f ms "
                     + "(median, wall clock incl. readback)", medians[0], medians[1]))
        #expect(medians[1] < 500)
    }

    /// For a look: the cube with depth of field, bloom and vignette, ray traced, and without. Runs only with
    /// AISTUDIO_LOOK_CHECK set.
    @Test(.enabled(if: gpu && ProcessInfo.processInfo.environment["AISTUDIO_LOOK_CHECK"] != nil))
    func writesLookCheckPictures() throws {
        let device = try #require(RenderDevice.shared)
        let (r, model, camera, base) = try Self.scene()
        let shiny = try GPUModel(RayTracingTests.cornerAsset(metallic: 1, roughness: 0.15,
                                                               base: SIMD4(0.9, 0.6, 0.3, 1)), device: device)
        var s = base
        s.ground = Ground(enabled: true)
        s.rayTracing = RayTracing(enabled: tracingGPU, samples: 32)
        var fx = s
        fx.post = PostEffects(depthOfField: .init(enabled: true, aperture: 0.8),
                              bloom: .init(enabled: true, intensity: 0.08), vignette: .init(enabled: true))
        for (name, m) in [("cube", model), ("shiny", shiny)] {
            let cam = m === model ? camera : OrbitCamera.framing(m.bounds).orbited(by: SIMD2(-30, -10)).camera
            Self.write(try r.render(m, camera: cam, width: 768, height: 512, settings: s), "post-\(name)-off")
            Self.write(try r.render(m, camera: cam, width: 768, height: 512, settings: fx), "post-\(name)-on")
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
