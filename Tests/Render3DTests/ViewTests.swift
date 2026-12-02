import CoreGraphics
import Foundation
import Testing
import simd
@testable import Render3D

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

/// The image's pixels as 8-bit RGBA, whatever its byte order.
private func rgba(_ image: CGImage) -> [UInt8] {
    var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
    let ctx = CGContext(data: &bytes, width: image.width, height: image.height, bitsPerComponent: 8,
                        bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    return bytes
}

private func px(_ bytes: [UInt8], width: Int, _ x: Int, _ y: Int) -> [Int] {
    let i = (y * width + x) * 4
    return (0..<4).map { Int(bytes[i + $0]) }
}

private let unitBounds = Bounds3D(min: SIMD3(-1, -2, -0.5), max: SIMD3(3, 1, 2))

@MainActor @Suite struct ViewTests {
    private func view(_ asset: Model3DAsset?, background: RenderSettings.Background? = nil) throws -> Render3DView {
        let device = try #require(RenderDevice.shared)
        let v = Render3DView(device: device)
        // PBR: exact colours need no tone mapping and a uniform white environment (no bake in the background).
        v.settings.tonemap = .none
        v.environmentOverride = try PBRKit.uniform(1)
        if let background { v.settings.background = background }
        if let asset { v.model = try GPUModel(asset, device: device) }
        return v
    }

    @Test(.enabled(if: gpu)) func redQuadShowsRedInTheCentre() throws {
        let v = try view(quadAsset(color: SIMD4(1, 0, 0, 1)), background: .transparent)
        v.camera = OrbitCamera(target: .zero, distance: 4, yaw: 0, pitch: 0, radius: 1.4)
        let image = try v.renderForTesting(size: CGSize(width: 64, height: 64))
        let c = px(rgba(image), width: 64, 32, 32)
        #expect(c[0] > 150 && c[1] < 60 && c[2] < 60 && c[3] == 255)
    }

    @Test(.enabled(if: gpu)) func backgroundColourFillsTheCorners() throws {
        let v = try view(quadAsset(color: SIMD4(1, 0, 0, 1), h: 0.5), background: .color(SIMD4(0, 0, 1, 1)))
        v.camera = OrbitCamera(target: .zero, distance: 4, yaw: 0, pitch: 0, radius: 1)
        let bytes = rgba(try v.renderForTesting(size: CGSize(width: 64, height: 64)))
        for (x, y) in [(1, 1), (62, 1), (1, 62), (62, 62)] {
            let c = px(bytes, width: 64, x, y)
            #expect(c[2] > 250 && c[0] < 5 && c[1] < 5 && c[3] == 255)
        }
    }

    @Test(.enabled(if: gpu)) func noModelIsAllBackground() throws {
        let v = try view(nil, background: .color(SIMD4(0, 1, 0, 1)))
        let bytes = rgba(try v.renderForTesting(size: CGSize(width: 32, height: 32)))
        for (x, y) in [(0, 0), (16, 16), (31, 31)] {
            let c = px(bytes, width: 32, x, y)
            #expect(c[1] > 250 && c[0] < 5 && c[2] < 5)
        }
        let t = try view(nil, background: .transparent)
        #expect(px(rgba(try t.renderForTesting(size: CGSize(width: 32, height: 32))), width: 32, 16, 16)[3] == 0)
    }

    @Test(.enabled(if: gpu)) func offscreenAndViewPathsAgree() throws {
        let device = try #require(RenderDevice.shared)
        let model = try GPUModel(quadAsset(color: SIMD4(0.9, 0.4, 0.1, 1)), device: device)
        let orbit = OrbitCamera(target: .zero, distance: 4, yaw: 0.4, pitch: 0.2, radius: 1.4)
        let v = Render3DView(device: device)
        // PBR: same exact-colour settings on both paths.
        v.settings.background = .color(SIMD4(0, 0, 0.5, 1))
        v.settings.tonemap = .none
        v.environmentOverride = try PBRKit.uniform(1)
        v.model = model
        v.camera = orbit
        let a = rgba(try v.renderForTesting(size: CGSize(width: 64, height: 64)))
        var settings = RenderSettings()
        settings.tonemap = .none
        settings.background = .color(SIMD4(0, 0, 0.5, 1))   // the background lives in the settings only
        let b = rgba(try OffscreenRenderer(device: device).render(model, camera: orbit.camera, width: 64, height: 64,
                                                                  settings: settings,
                                                                  environment: try PBRKit.uniform(1)))
        let ca = px(a, width: 64, 32, 32), cb = px(b, width: 64, 32, 32)
        for k in 0..<4 { #expect(abs(ca[k] - cb[k]) <= 3) }
    }

    @Test(.enabled(if: gpu)) func changingTheModelReframesTheCamera() throws {
        let v = try view(quadAsset(color: SIMD4(1, 1, 1, 1), h: 1))
        let before = v.camera
        v.model = try GPUModel(quadAsset(color: SIMD4(1, 1, 1, 1), h: 5), device: try #require(RenderDevice.shared))
        #expect(v.camera.distance > before.distance * 4)
    }

    @Test(.enabled(if: gpu)) func cubeRenderTiming() throws {
        let device = try #require(RenderDevice.shared)
        let url = try #require(Bundle.module.url(forResource: "cube", withExtension: "glb", subdirectory: "Fixtures"))
        let v = Render3DView(device: device)
        // PBR: the full path (HDR scene pass, AgX tone map) lit by the bundled studio environment.
        v.environmentOverride = try EnvironmentMap.bundled(.studio, device: device)
        v.model = try GPUModel(try GLTFLoader.load(contentsOf: url), device: device)
        let size = CGSize(width: 512, height: 512)
        _ = try v.renderForTesting(size: size)   // warm up: pipelines and targets
        let runs = 100
        let t = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<runs { _ = try v.renderForTesting(size: size) }
        let ms = Double(DispatchTime.now().uptimeNanoseconds - t) / 1e6 / Double(runs)
        print("[perf] Render3DView.renderForTesting cube 512x512: \(String(format: "%.2f", ms)) ms/frame")
        // PBR: two passes now; still far under a 60 fps frame.
        #expect(ms < 30)
    }
}

/// The pure camera tests, nested so `-only-testing:Render3DTests/ViewTests` runs them too.
extension ViewTests {
    @Suite struct OrbitTests {
        @Test func framingContainsTheBounds() {
            let cam = OrbitCamera.framing(unitBounds).camera
            let vp = cam.projectionMatrix(aspect: 1.6) * cam.viewMatrix
            for i in 0..<8 {
                let p = SIMD3<Float>(i & 1 == 0 ? unitBounds.min.x : unitBounds.max.x,
                                     i & 2 == 0 ? unitBounds.min.y : unitBounds.max.y,
                                     i & 4 == 0 ? unitBounds.min.z : unitBounds.max.z)
                let c = vp * SIMD4(p, 1)
                #expect(abs(c.x / c.w) <= 1 && abs(c.y / c.w) <= 1)
                #expect(c.z / c.w >= 0 && c.z / c.w <= 1)
            }
        }

        @Test func orbitKeepsDistanceAndTurnsTheStatedWay() {
            let start = OrbitCamera.framing(unitBounds)
            let right = start.orbited(by: SIMD2(10, 0))
            let down = start.orbited(by: SIMD2(0, 10))
            #expect(abs(simd_distance(right.camera.position, right.target) - start.distance) < 1e-4)
            #expect(abs(right.yaw - (start.yaw - 0.1)) < 1e-6)
            #expect(abs(down.pitch - (start.pitch + 0.1)) < 1e-6)
            // Dragging right moves the eye toward −x (at yaw 0 side), so the model turns right.
            let front = OrbitCamera(target: .zero, distance: 5, yaw: 0, pitch: 0, radius: 1)
            #expect(front.camera.position.z > 4.9)
            #expect(front.orbited(by: SIMD2(10, 0)).camera.position.x < 0)
            // Dragging down raises the eye, tilting the model's top away.
            #expect(front.orbited(by: SIMD2(0, 10)).camera.position.y > 0)
        }

        @Test func pitchIsClamped() {
            let c = OrbitCamera.framing(unitBounds)
            #expect(c.orbited(by: SIMD2(0, 10_000)).pitch <= 89 * .pi / 180 + 1e-6)
            #expect(c.orbited(by: SIMD2(0, -10_000)).pitch >= -89 * .pi / 180 - 1e-6)
            #expect(OrbitCamera(target: .zero, distance: 1, yaw: 0, pitch: 5, radius: 1).pitch <= 89 * .pi / 180 + 1e-6)
        }

        @Test func panMovesTheTargetInTheViewPlane() {
            let c = OrbitCamera(target: SIMD3(1, 2, 3), distance: 7, yaw: 0.6, pitch: 0.3, radius: 2)
            let view = SIMD2<Float>(100, 100)
            let perPoint = 7 * 2 * tan(c.fieldOfView * .pi / 360) / 100
            let forward = simd_normalize(c.target - c.camera.position)
            for d in [SIMD2<Float>(1, 0), SIMD2<Float>(0, 1)] {
                let moved = c.panned(by: d, viewSize: view)
                let delta = moved.target - c.target
                #expect(abs(simd_length(delta) - perPoint) < 1e-4)
                #expect(abs(simd_dot(delta, forward)) < 1e-4)
            }
            // The model follows the fingers: dragging right moves the target left in the view, dragging down moves it up.
            let right = simd_normalize(simd_cross(forward, SIMD3(0, 1, 0)))
            #expect(simd_dot(c.panned(by: SIMD2(1, 0), viewSize: view).target - c.target, right) < 0)
            #expect(c.panned(by: SIMD2(0, 1), viewSize: view).target.y > c.target.y)
        }

        @Test func zoomClamps() {
            let c = OrbitCamera(target: .zero, distance: 5, yaw: 0, pitch: 0, radius: 2)
            #expect(abs(c.zoomed(by: 2).distance - 2.5) < 1e-6)
            #expect(abs(c.zoomed(by: 1e6).distance - 0.4) < 1e-5)
            #expect(abs(c.zoomed(by: 1e-6).distance - 50) < 1e-3)
        }

        @Test func framedKeepsTheAngles() {
            let start = OrbitCamera.framing(unitBounds).orbited(by: SIMD2(30, -12)).zoomed(by: 3)
            let moved = start.panned(by: SIMD2(20, 5), viewSize: SIMD2(200, 100))
            let back = moved.framed(unitBounds)
            let home = OrbitCamera.framing(unitBounds)
            #expect(simd_distance(back.target, home.target) < 1e-5)
            #expect(abs(back.distance - home.distance) < 1e-5)
            #expect(back.yaw == start.yaw && back.pitch == start.pitch)
        }

        @Test func interpolationEndpointsAndShortWay() {
            let a = OrbitCamera(target: .zero, distance: 4, yaw: 3.0, pitch: 0.1, radius: 1)
            let b = OrbitCamera(target: SIMD3(2, 0, 0), distance: 8, yaw: -3.0, pitch: 0.5, radius: 1)
            #expect(a.interpolated(to: b, 0) == a)
            #expect(a.interpolated(to: b, 1) == b)
            let mid = a.interpolated(to: b, 0.5)
            // 3.0 → −3.0 the short way passes π, not 0.
            #expect(abs(abs(mid.yaw) - .pi) < 1e-5)
            #expect(abs(mid.distance - 6) < 1e-6 && abs(mid.target.x - 1) < 1e-6)
        }

        @Test func codableRoundTrip() throws {
            let c = OrbitCamera.framing(unitBounds).orbited(by: SIMD2(7, 3))
            let back = try JSONDecoder().decode(OrbitCamera.self, from: JSONEncoder().encode(c))
            #expect(back == c)
        }

        /// The default shot is the framing camera; a shot's angles match `Camera3D.framing`; reading one back gives it
        /// again; values are normalised and clamped.
        @Test func cameraShotMatchesFramingAndRoundTrips() {
            #expect(CameraShot().orbit(unitBounds) == OrbitCamera.framing(unitBounds))
            let shot = CameraShot(azimuth: 90, elevation: 30)
            let a = shot.orbit(unitBounds).camera.position
            let b = Camera3D.framing(unitBounds, azimuth: .pi / 2, elevation: .pi / 6).position
            #expect(simd_length(a - b) < 1e-4)
            // From +X: the eye is right of the centre and above it.
            #expect(a.x > unitBounds.center.x + 1 && a.y > unitBounds.center.y)
            let close = CameraShot(azimuth: -120, elevation: -20, zoom: 2.5)
            let back = CameraShot(close.orbit(unitBounds))
            #expect(abs(back.azimuth - close.azimuth) < 1e-3 && abs(back.elevation - close.elevation) < 1e-3
                    && abs(back.zoom - close.zoom) < 1e-4)
            #expect(abs(simd_length(close.orbit(unitBounds).camera.position - unitBounds.center)
                        - Camera3D.framingDistance(radius: unitBounds.radius) / 2.5) < 1e-4)
            let odd = CameraShot(azimuth: 270, elevation: 120, zoom: 50)
            #expect(odd.azimuth == -90 && odd.elevation == 89 && odd.zoom == 8)
            #expect(CameraShot(azimuth: -540, zoom: 0).azimuth == 180 && CameraShot(zoom: 0).zoom == 0.25)
        }
    }

    /// `move(to:)` off screen jumps at once (and reports it); `cameraGoal` is the camera when nothing animates.
    @Test(.enabled(if: gpu)) func moveJumpsOffScreenAndGoalFollows() throws {
        let v = try view(quadAsset(color: SIMD4(1, 0, 0, 1)))
        var reported: OrbitCamera?
        v.onCameraChange = { reported = $0 }
        let goal = CameraShot(azimuth: 0, elevation: 40, zoom: 1.5).orbit(unitBounds)
        v.move(to: goal)
        #expect(v.camera == goal && v.cameraGoal == goal && reported == goal)
    }
}
