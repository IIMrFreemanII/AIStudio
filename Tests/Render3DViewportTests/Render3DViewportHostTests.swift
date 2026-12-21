import CoreGraphics
import Foundation
import Metal
import MetalGraphicsLib
import MetalGraphicsRendering
@testable import Render3D
import Render3DViewport
import Testing
import simd

private let gpu = RenderDevice.shared != nil

/// A UV sphere of `segments` × `rings` quads (two triangles each), radius 1: 512 × 256 is 262,144 triangles.
private func sphereAsset(segments: Int, rings: Int) -> Model3DAsset {
    var positions: [SIMD3<Float>] = [], normals: [SIMD3<Float>] = [], uvs: [SIMD2<Float>] = [], indices: [UInt32] = []
    for r in 0...rings {
        let phi = Float(r) / Float(rings) * .pi
        for s in 0...segments {
            let theta = Float(s) / Float(segments) * 2 * .pi
            let n = SIMD3<Float>(sin(phi) * cos(theta), cos(phi), sin(phi) * sin(theta))
            positions.append(n)
            normals.append(n)
            uvs.append(SIMD2(Float(s) / Float(segments), Float(r) / Float(rings)))
        }
    }
    let row = UInt32(segments + 1)
    for r in 0..<UInt32(rings) {
        for s in 0..<UInt32(segments) {
            let a = r * row + s, b = a + 1, c = a + row, d = c + 1
            indices += [a, c, b, b, c, d]
        }
    }
    var m = PBRMaterial()
    m.baseColorFactor = SIMD4(0.8, 0.5, 0.3, 1)
    var asset = Model3DAsset(materials: [m])
    asset.appendPrimitive(positions: positions, normals: normals, uv0: uvs, indices: indices, material: 0)
    return asset
}

/// The process's user + system CPU seconds so far.
private func cpuSeconds() -> Double {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1e6
}

private func quadAsset(color: SIMD4<Float>, h: Float = 1) -> Model3DAsset {
    var m = PBRMaterial()
    m.baseColorFactor = color
    var asset = Model3DAsset(materials: [m])
    asset.appendPrimitive(
        positions: [SIMD3(-h, -h, 0), SIMD3(h, -h, 0), SIMD3(h, h, 0), SIMD3(-h, h, 0)],
        normals: Array(repeating: SIMD3(0, 0, 1), count: 4),
        uv0: [SIMD2(0, 1), SIMD2(1, 1), SIMD2(1, 0), SIMD2(0, 0)],
        indices: [0, 1, 2, 0, 2, 3], material: 0)
    return asset
}

/// The host's viewport alone in a headless window (its executor runs on the test thread, in `app.step()`).
@MainActor
private final class Harness {
    let app: HeadlessApp
    let host: Render3DViewportHost
    let window: HeadlessWindow
    var viewport: RenderViewport { window.all(RenderViewport.self).first! }
    var center: SIMD2<Float> { viewport.hitPosition + viewport.hitSize / 2 }

    init(settings: (inout RenderSettings) -> Void = { _ in }, asset: Model3DAsset = quadAsset(color: SIMD4(1, 0, 0, 1)),
         rayTracing: Bool = false, size: CGSize = CGSize(width: 160, height: 120)) throws {
        let device = try #require(RenderDevice.shared)
        final class Box: @unchecked Sendable { var host: Render3DViewportHost? }
        let box = Box()
        let scene = RetainedScene("Viewer", id: "viewer", defaultSize: size) { _ in
            box.host!.makeViewport()
        }
        app = HeadlessApp(scenes: [scene], pixelsPerPoint: 2)
        // After the app: the host posts its callbacks to the main executor the app installs.
        let host = try Render3DViewportHost(device: device)
        box.host = host
        self.host = host
        let environment = try EnvironmentMap.uniform(SIMD3(repeating: 1), device: device)
        let model = try GPUModel(asset, device: device)
        host.update {
            $0.settings.tonemap = .none
            $0.settings.background = .color(SIMD4(0, 0, 1, 1))
            $0.settings.rayTracing.enabled = rayTracing
            settings(&$0.settings)
            $0.environmentOverride = environment
            $0.model = model
            $0.picking = PickingMesh(asset)
        }
        host.move(to: Render3D.OrbitCamera(target: .zero, distance: 4, yaw: 0, pitch: 0, radius: 1.4), animated: false)
        window = try #require(app.launch())
    }

    deinit { MainActor.assumeIsolated { app.close() } }
}

@MainActor @Suite struct Render3DViewportHostTests {
    /// Render3D and the compositor must share a device, or the viewport rejects the driver's textures.
    @Test(.enabled(if: gpu)) func render3DDrawsOnTheCompositorsDevice() {
        #expect(Render3DViewportHost.sharesCompositorDevice(RenderDevice.shared))
        #expect(RenderDevice.shared!.device.registryID == GPUDevice.main.registryID)
    }

    @Test(.enabled(if: gpu)) func theViewportShowsTheModelAndGoesIdle() throws {
        let h = try Harness()
        #expect(h.app.settle(maxFrames: 120) != nil, "a still raster model stops redrawing")
        // The red quad in the middle, the blue background in the corner: the frame went through the compositor.
        let middle = h.window.pixel(at: h.center)
        #expect(middle[0] > 150 && middle[1] < 60 && middle[2] < 60)
        let corner = h.window.pixel(at: h.viewport.hitPosition + SIMD2(2, 2))
        #expect(corner[2] > 240 && corner[0] < 10 && corner[1] < 10)
        let drawn = h.host.framesDrawn
        #expect(drawn >= 1)
        h.app.step(frames: 10)
        #expect(h.host.framesDrawn == drawn, "idle: no frames once still")
        #expect(h.host.viewSize == h.viewport.hitSize)
    }

    @Test(.enabled(if: gpu)) func theViewportMatchesTheView() throws {
        let h = try Harness()
        #expect(h.app.settle(maxFrames: 120) != nil)
        let device = try #require(RenderDevice.shared)
        let view = Render3DView(device: device)
        view.settings = h.host.settings
        view.environmentOverride = h.host.current.environmentOverride
        view.model = h.host.model
        view.camera = h.host.camera
        view.frame = CGRect(x: 0, y: 0, width: CGFloat(h.viewport.hitSize.x), height: CGFloat(h.viewport.hitSize.y))
        let w = Int(h.viewport.hitSize.x * 2), ht = Int(h.viewport.hitSize.y * 2)
        let image = try view.snapshot()
        #expect(image.width == w && image.height == ht)
        var bytes = [UInt8](repeating: 0, count: w * ht * 4)
        let ctx = CGContext(data: &bytes, width: w, height: ht, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: ht))
        // Points across the frame, compositor against the view (each 2×2 pixels per point).
        for p in [SIMD2<Float>(0.5, 0.5), SIMD2(0.3, 0.6), SIMD2(0.7, 0.35), SIMD2(0.1, 0.1)] {
            let local = h.viewport.hitSize * p
            let shown = h.window.pixel(at: h.viewport.hitPosition + local)
            let x = Int(local.x * 2), y = Int(local.y * 2), i = (y * w + x) * 4
            for k in 0..<3 { #expect(abs(Int(shown[k]) - Int(bytes[i + k])) <= 4, "at \(p), channel \(k)") }
        }
    }

    @Test(.enabled(if: gpu)) func dragOrbitsScrollZoomsAndFrameModelReframes() throws {
        let h = try Harness()
        h.app.settle(maxFrames: 120)
        let before = h.host.camera
        h.window.drag(from: h.center, to: h.center + [30, 0])
        h.app.step()
        #expect(h.host.camera.yaw != before.yaw)
        #expect(h.host.camera.pitch == before.pitch)
        let orbited = h.host.camera
        h.window.scroll(by: [0, 12], at: h.center)
        h.app.step()
        #expect(h.host.camera.distance < orbited.distance, "a positive scroll moves closer")
        // The gesture ended: the window goes idle again.
        #expect(h.app.settle(maxFrames: 120) != nil)
        let zoomed = h.host.camera
        h.host.frameModel(animated: false)
        h.app.step()
        #expect(h.host.camera == zoomed.framed(quadAsset(color: SIMD4(1, 0, 0, 1)).bounds), "F frames the model")
    }

    @Test(.enabled(if: gpu)) func aClickPicksTheModelOnTheMainThread() throws {
        let h = try Harness()
        h.app.settle(maxFrames: 120)
        var clicks = [Render3DViewportHost.Click]()
        h.host.onClick = { clicks.append($0) }
        h.window.click(at: h.center)
        h.app.step()
        let click = try #require(clicks.first)
        #expect(click.hit != nil, "the ray through the middle hits the quad")
        #expect(abs(click.point.x - h.viewport.hitSize.x / 2) < 1 && abs(click.point.y - h.viewport.hitSize.y / 2) < 1)
        // A click off the quad (corner) misses it.
        h.window.click(at: h.viewport.hitPosition + SIMD2(3, 3))
        h.app.step()
        #expect(clicks.count == 2 && clicks[1].hit == nil)
    }

    /// The retopology's gestures: with `editing` on, a press, its drags and its release go to main (y up) and the
    /// camera stays; a press main refuses becomes an orbit through `orbit(by:)`; with `editing` off a drag orbits.
    @Test(.enabled(if: gpu)) func editGesturesGoToMainAndARefusedPressOrbits() throws {
        let h = try Harness()
        h.app.settle(maxFrames: 120)
        var events = [Render3DViewportHost.EditEvent]()
        h.host.editing = true
        h.host.onEdit = { events.append($0) }
        let before = h.host.camera
        h.window.drag(from: h.center, to: h.center + [30, -10])
        h.app.step()
        h.app.step()
        #expect(h.host.camera == before, "an edit's drag doesn't move the camera")
        guard case .press(let p, _)? = events.first else { Issue.record("no press: \(events)"); return }
        #expect(abs(p.x - h.viewport.hitSize.x / 2) < 1 && abs(p.y - h.viewport.hitSize.y / 2) < 1)
        #expect(events.contains { if case .drag = $0 { return true }; return false })
        guard case .release(let end, let dragged)? = events.last else { Issue.record("no release: \(events)"); return }
        #expect(dragged)
        #expect(abs(end.x - (p.x + 30)) < 1 && abs(end.y - (p.y + 10)) < 1, "y up: a drag up is +y")
        // A click: a press and a release that didn't drag (main turns it into the tool's click).
        events = []
        h.window.click(at: h.center)
        h.app.step()
        #expect(events.count == 2)
        if case .release(_, let dragged)? = events.last { #expect(!dragged) } else { Issue.record("no release") }
        // Main refused the press: its drags orbit.
        h.host.orbit(by: [30, 0])
        h.app.step()
        #expect(h.host.camera.yaw != before.yaw)
        // Editing off: a drag orbits again and nothing goes to main.
        h.host.editing = false
        events = []
        let orbited = h.host.camera
        h.window.drag(from: h.center, to: h.center + [30, 0])
        h.app.step()
        #expect(events.isEmpty && h.host.camera.yaw != orbited.yaw)
        #expect(h.app.settle(maxFrames: 120) != nil)
    }

    /// Orbiting a heavy model (262,144 triangles, 800 × 500 points at 2×): the viewport's frame (the window's thread:
    /// input, the draw closure's encode, the compositor) against the same driver drawing into a view's drawable-like
    /// texture as `Render3DView` does, raster and, where the GPU traces, ray traced while moving (denoised). Prints the
    /// timings; then a still model's window goes idle.
    @Test(.enabled(if: gpu)) func orbitingAHeavyModelTiming() throws {
        let asset = sphereAsset(segments: 512, rings: 256)
        let device = try #require(RenderDevice.shared)
        let traces = device.supportsRayTracing
        for tracing in traces ? [false, true] : [false] {
            let configure: (inout RenderSettings) -> Void = {
                $0.rayTracing.enabled = tracing
                $0.rayTracing.whileMoving = true
                $0.rayTracing.samples = 64
            }
            // The viewport: a drag across it, a window step per move.
            let h = try Harness(settings: configure, asset: asset, size: CGSize(width: 800, height: 500))
            h.app.settle(maxFrames: 120)
            let steps = 120
            var times: [Double] = []
            let cpu0 = cpuSeconds(), wall0 = DispatchTime.now().uptimeNanoseconds
            h.window.mouseDown(at: h.center)
            for i in 0..<steps {
                let p = h.center + SIMD2(Float(i % 60) * 4 - 120, Float(i / 60) * 6)
                let t0 = DispatchTime.now().uptimeNanoseconds
                h.window.mouseDrag(to: p)
                h.app.step()
                times.append(Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6)
            }
            h.window.mouseUp(at: h.center)
            let wall = Double(DispatchTime.now().uptimeNanoseconds - wall0) / 1e9, cpu = cpuSeconds() - cpu0
            let frames = h.host.framesDrawn
            times.sort()
            let mean = times.reduce(0, +) / Double(times.count), p95 = times[Int(Double(times.count) * 0.95)]
            // The driver as Render3DView runs it: the same moves, each frame encoded into the view's target and waited
            // for (the GPU's time included), against renderFrame's.
            let driver = try Render3DFrameDriver(device: device)
            driver.environmentOverride = h.host.current.environmentOverride
            driver.model = h.host.model
            driver.settings = h.host.settings
            driver.viewSize = SIMD2(800, 500)
            driver.interacting = true
            let w = 1600, ht = 1000
            try driver.encodeForTesting(width: w, height: ht)
            try driver.waitIdle()
            func measure(_ body: () throws -> Void) throws -> (frame: Double, cpu: Double) {
                let c0 = cpuSeconds(), t0 = DispatchTime.now().uptimeNanoseconds
                for _ in 0..<steps {
                    driver.orbit(by: SIMD2(4, 0))
                    try body()
                    try driver.waitIdle()
                }
                return (Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6 / Double(steps), (cpuSeconds() - c0) * 1000 / Double(steps))
            }
            let view = try measure { try driver.encodeForTesting(width: w, height: ht) }
            let ring = try measure { _ = try driver.renderFrame(width: w, height: ht) }
            print(String(format: "[perf] orbit, 262,144 triangles, 1600x1000 px, %@: viewport step mean %.2f ms, p95 %.2f ms, "
                         + "%d frames for %d moves, CPU %.0f%% of a core over %.2f s; frame with the GPU: view path %.2f ms "
                         + "(CPU %.2f ms), renderFrame %.2f ms (CPU %.2f ms)",
                         tracing ? "ray traced while moving" : "raster", mean, p95, frames, steps, cpu / wall * 100, wall,
                         view.frame, view.cpu, ring.frame, ring.cpu))
            #expect(frames > steps / 2, "a frame for most moves")
            if !tracing {
                // Still again: the window goes idle.
                #expect(h.app.settle(maxFrames: 240) != nil)
                let drawn = h.host.framesDrawn
                h.app.step(frames: 10)
                #expect(h.host.framesDrawn == drawn, "idle once still")
            }
        }
    }

    @Test(.enabled(if: gpu && RenderDevice.shared!.supportsRayTracing))
    func accumulationRunsToItsTargetThenTheWindowGoesIdle() throws {
        let h = try Harness(settings: {
            $0.rayTracing.enabled = true
            $0.rayTracing.samples = 6
            $0.rayTracing.whileMoving = false
        }, rayTracing: true)
        var progress = [(Int, Int)]()
        h.host.onAccumulation = { progress.append(($0, $1)) }
        // The raster frame is in; samples wait for 150 ms of stillness (real time), and the window idles meanwhile:
        // one timer, not a refresh per frame.
        #expect(h.app.settle(maxFrames: 30) != nil)
        let idledBeforeSamples = h.host.accumulation.done == 0
        let deadline = Date().addingTimeInterval(10)
        var steps = 0
        while h.host.accumulation.done < 6 && Date() < deadline {
            if h.app.isIdle { Thread.sleep(forTimeInterval: 0.005) }
            h.app.step()
            steps += 1
        }
        print("[perf] went idle while waiting for stillness: \(idledBeforeSamples)")
        #expect(h.host.accumulation.done == 6 && h.host.accumulation.target == 6)
        let settled = h.app.settle(maxFrames: 60)
        #expect(settled != nil, "accumulation done: the window goes idle")
        let drawn = h.host.framesDrawn
        print("[perf] still model, 6 samples: \(drawn) frames handed to the viewport over \(steps) window steps, "
              + "idle \(settled ?? -1) steps after the last sample")
        h.app.step(frames: 10)
        #expect(h.host.framesDrawn == drawn)
        #expect(progress.last.map { $0 == (6, 6) } == true)
        // A settings change restarts it.
        h.host.update { $0.settings.exposure += 0.5 }
        h.app.step()
        #expect(h.host.accumulation.done == 0)
    }
}
