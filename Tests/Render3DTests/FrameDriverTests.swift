import CoreGraphics
import Foundation
import Metal
import Testing
import simd
@testable import Render3D

private let gpu = RenderDevice.shared != nil
private let tracingGPU = RenderDevice.shared?.supportsRayTracing == true
private let interpolationGPU = RenderDevice.shared.map {
    $0.supportsRayTracing && DenoisedUpscaler.isSupported($0) && FrameInterpolator.isSupported($0)
} ?? false

/// `Render3DFrameDriver.renderFrame`: the frames a compositor (MetalGraphics' RenderViewport) shows, against the
/// view's, which runs the same driver into its drawables.
@MainActor @Suite struct FrameDriverTests {
    private static let size = (w: 96, h: 64)

    private static func cube() throws -> Model3DAsset {
        let url = try #require(Bundle.module.url(forResource: "cube", withExtension: "glb", subdirectory: "Fixtures"))
        return try GLTFLoader.load(contentsOf: url)
    }

    /// Settings both hosts share: a flat background, the cube lit by a uniform environment (no bake).
    private static func configure(_ settings: inout RenderSettings, tracing: Bool) {
        settings.background = .color(SIMD4(0.2, 0.25, 0.3, 1))
        settings.rayTracing.enabled = tracing
        settings.rayTracing.samples = 6
        settings.rayTracing.whileMoving = false
    }

    private static func driver(_ asset: Model3DAsset, tracing: Bool, clock: @escaping () -> CFTimeInterval)
        throws -> Render3DFrameDriver {
        let device = try #require(RenderDevice.shared)
        let d = try Render3DFrameDriver(device: device)
        d.outputStorage = .shared
        d.clock = clock
        d.environmentOverride = try PBRKit.uniform(1)
        configure(&d.settings, tracing: tracing)
        d.model = try GPUModel(asset, device: device)
        d.camera = d.camera.orbited(by: SIMD2(40, 20))
        d.viewSize = SIMD2(Float(size.w) / 2, Float(size.h) / 2)
        return d
    }

    private static func view(_ asset: Model3DAsset, tracing: Bool, camera: OrbitCamera,
                             clock: @escaping () -> CFTimeInterval) throws -> Render3DView {
        let device = try #require(RenderDevice.shared)
        let v = Render3DView(device: device)
        v.clock = clock
        v.environmentOverride = try PBRKit.uniform(1)
        configure(&v.settings, tracing: tracing)
        v.model = try GPUModel(asset, device: device)
        v.camera = camera
        v.frame = CGRect(x: 0, y: 0, width: CGFloat(size.w) / 2, height: CGFloat(size.h) / 2)
        return v
    }

    /// The frame's bytes once the GPU is done with it (waiting on its readiness event, as a compositor does).
    private static func bytes(_ frame: Render3DFrame) throws -> [UInt8] {
        #expect(frame.readyEvent.wait(untilSignaledValue: frame.readyValue, timeoutMS: 10_000))
        let t = frame.texture
        var pixels = [UInt8](repeating: 0, count: t.width * t.height * 4)
        t.getBytes(&pixels, bytesPerRow: t.width * 4, from: MTLRegionMake2D(0, 0, t.width, t.height), mipmapLevel: 0)
        return pixels
    }

    private static func bytes(_ image: CGImage) -> [UInt8] { [UInt8](image.dataProvider!.data! as Data) }

    private static func maxDifference(_ a: [UInt8], _ b: [UInt8]) -> Int {
        zip(a, b).reduce(0) { max($0, abs(Int($1.0) - Int($1.1))) }
    }

    @Test(.enabled(if: gpu)) func aFrameIsTheViewsFrame() throws {
        let asset = try Self.cube()
        let d = try Self.driver(asset, tracing: false, clock: { 100 })
        let v = try Self.view(asset, tracing: false, camera: d.camera, clock: { 100 })
        let frame = try #require(try d.renderFrame(width: Self.size.w, height: Self.size.h))
        #expect(frame.texture.pixelFormat == .bgra8Unorm, "handed over undecoded: the compositor works in sRGB bytes")
        #expect(frame.texture.width == Self.size.w && frame.texture.height == Self.size.h)
        #expect(frame.texture.usage.contains(.shaderRead))
        #expect(try v.stepForTesting(size: CGSize(width: Self.size.w, height: Self.size.h)) == .raster)
        let ours = try Self.bytes(frame)
        let theirs = Self.bytes(try v.testImage(size: CGSize(width: Self.size.w, height: Self.size.h)))
        #expect(Self.maxDifference(ours, theirs) == 0)
        // The cube is there: the middle isn't the background of the corner.
        let mid = (Self.size.h / 2 * Self.size.w + Self.size.w / 2) * 4
        #expect(ours[mid..<mid + 3] != ours[0..<3])
        // Nothing changed: nothing to draw, and the driver stops asking for frames.
        #expect(try d.renderFrame(width: Self.size.w, height: Self.size.h) == nil)
        #expect(!d.wantsFrame)
    }

    @Test(.enabled(if: tracingGPU)) func accumulationReachesItsTargetLikeTheViewsAndStops() throws {
        let asset = try Self.cube()
        var now: CFTimeInterval = 100
        let d = try Self.driver(asset, tracing: true, clock: { now })
        let v = try Self.view(asset, tracing: true, camera: d.camera, clock: { now })
        var seen = [(Int, Int)]()
        d.onAccumulation = { seen.append(($0, $1)) }
        let size = CGSize(width: Self.size.w, height: Self.size.h)
        // Just changed: a raster frame, then nothing while the camera counts as moving (the host keeps asking).
        var last = try #require(try d.renderFrame(width: Self.size.w, height: Self.size.h))
        _ = try Self.bytes(last)
        #expect(try v.stepForTesting(size: size) == .raster)
        #expect(try d.renderFrame(width: Self.size.w, height: Self.size.h) == nil)
        #expect(d.wantsFrame)
        now += 0.2
        var values = [last.readyValue]
        for n in 1...6 {
            last = try #require(try d.renderFrame(width: Self.size.w, height: Self.size.h))
            _ = try Self.bytes(last)
            values.append(last.readyValue)
            #expect(d.accumulatedSamples == n)
            #expect(try v.stepForTesting(size: size) == .sample)
        }
        #expect(seen.last.map { $0 == (6, 6) } == true)
        #expect(values == Array(values[0]...(values[0] + 6)), "the readiness value advances one per frame")
        #expect(last.readyEvent.signaledValue >= last.readyValue)
        let traced = Self.bytes(try v.testImage(size: size))
        #expect(Self.maxDifference(try Self.bytes(last), traced) <= 1, "the same accumulated image as the view's")
        // Done: nothing more, and the host can let its window go idle.
        #expect(try d.renderFrame(width: Self.size.w, height: Self.size.h) == nil)
        #expect(!d.wantsFrame)
        #expect(d.accumulatedSamples == 6)
    }

    @Test(.enabled(if: gpu)) func framesRotateThroughThreeTexturesAndAResizeRemakesThem() throws {
        let d = try Self.driver(try Self.cube(), tracing: false, clock: { 100 })
        var textures = [ObjectIdentifier]()
        for k in 0..<4 {
            d.camera = d.camera.orbited(by: SIMD2(5, 0))
            let f = try #require(try d.renderFrame(width: Self.size.w, height: Self.size.h))
            _ = try Self.bytes(f)
            #expect(f.readyValue == UInt64(k + 1))
            textures.append(ObjectIdentifier(f.texture))
        }
        #expect(Set(textures.prefix(3)).count == 3, "the compositor reads one while the next two render")
        #expect(textures[3] == textures[0], "frame N reuses frame N−3's texture")
        // A new size draws a frame (even with nothing else changed) into textures of that size.
        let f = try #require(try d.renderFrame(width: 40, height: 30))
        #expect(f.texture.width == 40 && f.texture.height == 30)
        #expect(!textures.contains(ObjectIdentifier(f.texture)))
        _ = try Self.bytes(f)
        #expect(try d.renderFrame(width: 40, height: 30) == nil)
    }

    @Test(.enabled(if: gpu)) func aBusySlotSkipsTheRefreshInsteadOfWaiting() throws {
        let d = try Self.driver(try Self.cube(), tracing: false, clock: { 100 })
        // Four frames back to back without waiting: frame 4 needs frame 1's slot. Either the GPU already finished
        // it, or the driver hands back nothing and keeps wanting the frame; it never blocks for it.
        var frames = 0, skipped = 0
        for _ in 0..<8 {
            d.camera = d.camera.orbited(by: SIMD2(5, 0))
            if try d.renderFrame(width: 512, height: 512) != nil { frames += 1 } else { skipped += 1 }
            if skipped > 0 { #expect(d.wantsFrame) }
        }
        #expect(frames >= 3)
        try d.waitIdle()
    }

    @Test(.enabled(if: interpolationGPU)) func anInterpolatedFrameShowsTheInBetweenFirstThenTheTracedOne() throws {
        let d = try Self.driver(RayTracingTests.cornerAsset(metallic: 0, roughness: 0.5,
                                                             base: SIMD4(0.75, 0.72, 0.68, 1)),
                                tracing: true, clock: { 100 })
        d.settings.rayTracing.whileMoving = true
        d.settings.rayTracing.frameInterpolation = .always
        var pair: (Render3DFrame, Render3DFrame)?
        for _ in 0..<8 where pair == nil {
            d.camera = d.camera.orbited(by: SIMD2(8, 0))
            let first = try #require(try d.renderFrame(width: 128, height: 128))
            _ = try Self.bytes(first)
            guard d.lastFrameInterpolated else { continue }
            // The traced frame comes next, already rendered: no new frame is encoded for it.
            let encoded = d.frameCount
            #expect(d.wantsFrame)
            let second = try #require(try d.renderFrame(width: 128, height: 128))
            #expect(d.frameCount == encoded)
            pair = (first, second)
        }
        let (between, traced) = try #require(pair)
        #expect(between.readyValue == traced.readyValue)
        #expect(ObjectIdentifier(between.texture) != ObjectIdentifier(traced.texture))
        #expect(try Self.bytes(between) != Self.bytes(traced))
    }

    /// The cost of a frame through `renderFrame` against the view's path (the same encode into a texture of the
    /// view's own, as into a drawable): CPU time to encode and submit, and the whole frame with the GPU.
    @Test(.enabled(if: gpu)) func encodingTiming() throws {
        let device = try #require(RenderDevice.shared)
        let model = try GPUModel(try Self.cube(), device: device)
        let environment = try EnvironmentMap.bundled(.studio, device: device)
        func make() throws -> Render3DFrameDriver {
            let d = try Render3DFrameDriver(device: device)
            d.environmentOverride = environment
            d.model = model
            d.viewSize = SIMD2(256, 256)
            return d
        }
        let ring = try make(), view = try make()
        let runs = 100
        func measure(_ body: () throws -> Void, wait: () throws -> Void) rethrows -> (cpu: Double, frame: Double) {
            var cpu = 0.0, total = 0.0
            for _ in 0..<runs {
                let t0 = DispatchTime.now().uptimeNanoseconds
                try body()
                let t1 = DispatchTime.now().uptimeNanoseconds
                try wait()
                let t2 = DispatchTime.now().uptimeNanoseconds
                cpu += Double(t1 - t0) / 1e6
                total += Double(t2 - t0) / 1e6
            }
            return (cpu / Double(runs), total / Double(runs))
        }
        // Warm up: pipelines, targets, the ring's textures.
        _ = try ring.renderFrame(width: 512, height: 512)
        try ring.waitIdle()
        try view.encodeForTesting(width: 512, height: 512)
        try view.waitIdle()
        let r = try measure({
            ring.setNeedsRender()
            _ = try #require(try ring.renderFrame(width: 512, height: 512))
        }, wait: { try ring.waitIdle() })
        let v = try measure({ try view.encodeForTesting(width: 512, height: 512) }, wait: { try view.waitIdle() })
        print(String(format: "[perf] cube 512x512 frame, CPU encode + submit: renderFrame %.3f ms, view path %.3f ms; "
                     + "with the GPU: renderFrame %.2f ms, view path %.2f ms", r.cpu, v.cpu, r.frame, v.frame))
        #expect(r.frame < 30 && v.frame < 30)
    }
}
