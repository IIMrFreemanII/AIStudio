import CoreGraphics
import Foundation
import Metal
import MetalGraphicsLib
import MetalGraphicsRendering
import Render3D
import Render3DViewport
import Testing
import simd

private let gpu = RenderDevice.shared != nil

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
         rayTracing: Bool = false) throws {
        let device = try #require(RenderDevice.shared)
        final class Box: @unchecked Sendable { var host: Render3DViewportHost? }
        let box = Box()
        let scene = RetainedScene("Viewer", id: "viewer", defaultSize: CGSize(width: 160, height: 120)) { _ in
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
