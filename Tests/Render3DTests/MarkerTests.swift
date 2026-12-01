import CoreGraphics
import Foundation
import AppKit
import Testing
import simd
@testable import Render3D

private let gpu = RenderDevice.shared != nil

private func isRed(_ c: RGBA8) -> Bool { c.r > 150 && c.g < 80 && c.b < 80 && c.a == 255 }

private func redCount(_ b: Bitmap) -> Int {
    var n = 0
    for y in 0..<b.height { for x in 0..<b.width where isRed(b.px(x, y)) { n += 1 } }
    return n
}

/// Points spread evenly over the unit sphere (Fibonacci), with their outward normals, as red markers.
private func sphereMarkers(_ n: Int, color: SIMD4<Float> = SIMD4(1, 0, 0, 1)) -> [Marker3D] {
    let golden = Float.pi * (3 - Float(5).squareRoot())
    return (0..<n).map { i in
        let y = 1 - 2 * (Float(i) + 0.5) / Float(n)
        let r = (1 - y * y).squareRoot()
        let p = SIMD3(cos(golden * Float(i)) * r, y, sin(golden * Float(i)) * r)
        return Marker3D(position: p, normal: p, color: color)
    }
}

struct MarkerTests {
    private func render(markers: [Marker3D], radius: Float? = nil, size: Int = 256,
                        renderer: OffscreenRenderer? = nil) throws -> Bitmap {
        let device = try #require(RenderDevice.shared)
        let model = try GPUModel(PBRKit.sphere(PBRKit.material()), device: device)
        let r = try renderer ?? OffscreenRenderer(device: device)
        return Bitmap(try r.render(model, camera: PBRKit.front, width: size, height: size,
                                   settings: PBRKit.settings(), environment: try PBRKit.uniform(1),
                                   markers: markers, markerRadius: radius))
    }

    /// The pixel a world point lands on for `PBRKit.front` in a `size`² image.
    private func project(_ p: SIMD3<Float>, size: Int) -> (x: Int, y: Int) {
        let cam = PBRKit.front
        let clip = cam.projectionMatrix(aspect: 1) * cam.viewMatrix * SIMD4(p, 1)
        let ndc = SIMD2(clip.x, clip.y) / clip.w
        return (Int(((ndc.x + 1) / 2 * Float(size)).rounded()), Int(((1 - ndc.y) / 2 * Float(size)).rounded()))
    }

    @Test(.enabled(if: gpu)) func aRedMarkerShowsNearItsProjectedPoint() throws {
        let p = simd_normalize(SIMD3<Float>(0.5, 0.4, 1))
        let marker = Marker3D(position: p, normal: p, color: SIMD4(1, 0, 0, 1))
        let with = try render(markers: [marker])
        let (x, y) = project(p + p * (0.8 * Marker3D.defaultRadius(boundsRadius: Float(3).squareRoot())), size: 256)
        #expect(isRed(with.px(x, y)), "pixel \(with.px(x, y)) at \(x),\(y)")
        #expect(redCount(with) > 20)
        // Every red pixel is close to the projected point.
        for j in 0..<with.height { for i in 0..<with.width where isRed(with.px(i, j)) {
            #expect(abs(i - x) < 12 && abs(j - y) < 12)
        } }
        #expect(redCount(try render(markers: [])) == 0)
    }

    @Test(.enabled(if: gpu)) func markersAreUnlitAndKeepTheirColourInDebugModes() throws {
        let device = try #require(RenderDevice.shared)
        let model = try GPUModel(PBRKit.sphere(PBRKit.material()), device: device)
        let renderer = try OffscreenRenderer(device: device)
        let marker = Marker3D(position: SIMD3(0, 0, 1), normal: SIMD3(0, 0, 1), color: SIMD4(0, 1, 0, 1))
        for mode in [RenderSettings.ViewMode.lit, .normals, .wireframe] {
            let settings = PBRKit.settings(view: mode)
            let b = Bitmap(try renderer.render(model, camera: PBRKit.front, width: 128, height: 128,
                                               settings: settings, environment: try PBRKit.uniform(0.05),
                                               markers: [marker], markerRadius: 0.1))
            let c = b.px(64, 64)
            #expect(c.g > 230 && c.r < 20 && c.b < 20, "\(mode): \(c)")
        }
    }

    @Test(.enabled(if: gpu)) func aThousandMarkersAreOneDraw() throws {
        let device = try #require(RenderDevice.shared)
        let renderer = try OffscreenRenderer(device: device)
        let before = renderer.markerStats
        let image = try render(markers: sphereMarkers(1000), renderer: renderer)
        let after = renderer.markerStats
        #expect(after.drawCalls - before.drawCalls == 1)
        #expect(after.instances - before.instances == 1000)
        // The front half of the sphere shows a good number of them.
        #expect(redCount(image) > 400)
        // No markers: no draw.
        _ = try render(markers: [], renderer: renderer)
        #expect(renderer.markerStats.drawCalls == after.drawCalls)
    }

    @Test(.enabled(if: gpu)) func theRadiusOverrideChangesTheFootprint() throws {
        let marker = [Marker3D(position: SIMD3(0, 0, 1), normal: SIMD3(0, 0, 1), color: SIMD4(1, 0, 0, 1))]
        let small = redCount(try render(markers: marker, radius: 0.03))
        let large = redCount(try render(markers: marker, radius: 0.12))
        #expect(small > 5)
        #expect(large > small * 8, "small \(small), large \(large)")
    }

    @Test func theIcosphereHasOutwardTrianglesOnTheUnitSphere() {
        let mesh = MarkerMesh.icosphere()
        #expect(mesh.positions.count == 162 && mesh.indices.count == 320 * 3)
        for p in mesh.positions { #expect(abs(simd_length(p.simd) - 1) < 1e-5) }
        for t in 0..<320 {
            let a = mesh.positions[Int(mesh.indices[3 * t])].simd, b = mesh.positions[Int(mesh.indices[3 * t + 1])].simd
            let c = mesh.positions[Int(mesh.indices[3 * t + 2])].simd
            #expect(simd_dot(simd_cross(b - a, c - a), a + b + c) > 0)
        }
    }
}

@MainActor struct MarkerViewTests {
    private func view(_ asset: Model3DAsset, size: CGFloat = 128) throws -> Render3DView {
        let device = try #require(RenderDevice.shared)
        let v = Render3DView(device: device)
        v.frame = NSRect(x: 0, y: 0, width: size, height: size)
        v.settings.tonemap = .none
        v.settings.background = .transparent
        v.environmentOverride = try PBRKit.uniform(1)
        v.model = try GPUModel(asset, device: device)
        v.camera = OrbitCamera(target: .zero, distance: 3, yaw: 0, pitch: 0, radius: 1.7)
        return v
    }

    @Test(.enabled(if: gpu)) func settingMarkersMakesTheSnapshotShowThem() throws {
        let v = try view(PBRKit.sphere(PBRKit.material()))
        #expect(redCount(Bitmap(try v.snapshot())) == 0)
        v.markers = [Marker3D(position: SIMD3(0, 0, 1), normal: SIMD3(0, 0, 1), color: SIMD4(1, 0, 0, 1))]
        v.markerRadius = 0.1
        let shot = try v.snapshot()
        let b = Bitmap(shot)
        #expect(shot.width >= 128 && shot.height >= 128)
        #expect(isRed(b.px(b.width / 2, b.height / 2)))
        v.markers = []
        #expect(redCount(Bitmap(try v.snapshot())) == 0)
    }

    @Test(.enabled(if: gpu)) func theSnapshotIsAtLeastOnePixel() throws {
        let v = try view(PBRKit.sphere(PBRKit.material()), size: 0)
        let shot = try v.snapshot()
        #expect(shot.width >= 1 && shot.height >= 1)
    }

    @Test(.enabled(if: gpu)) func theRayThroughTheCentreHitsTheModel() throws {
        let asset = PBRKit.sphere(PBRKit.material())
        let v = try view(asset)
        v.frame = NSRect(x: 0, y: 0, width: 200, height: 100)
        v.picking = PickingMesh(asset)
        let r = v.ray(through: CGPoint(x: 100, y: 50))
        #expect(simd_length(r.direction + SIMD3(0, 0, 1)) < 1e-4)
        let hit = try #require(v.picking?.intersect(origin: r.origin, direction: r.direction))
        #expect(abs(hit.position.z - 1) < 0.01)
    }

    @Test(.enabled(if: gpu)) func theRayPassesThroughTheProjectedPoint() throws {
        let asset = PBRKit.sphere(PBRKit.material())
        let v = try view(asset)
        v.camera = OrbitCamera(target: SIMD3(0.1, 0, 0), distance: 4, yaw: 0.6, pitch: 0.3, radius: 1.7)
        for size in [CGSize(width: 200, height: 100), CGSize(width: 100, height: 200), CGSize(width: 120, height: 120)] {
            v.frame = NSRect(origin: .zero, size: size)
            let cam = v.camera.camera
            let world = SIMD3<Float>(0.3, 0.4, -0.2)
            let clip = cam.projectionMatrix(aspect: Float(size.width / size.height)) * cam.viewMatrix * SIMD4(world, 1)
            let ndc = SIMD2(clip.x, clip.y) / clip.w
            let point = CGPoint(x: CGFloat((ndc.x + 1) / 2) * size.width, y: CGFloat((ndc.y + 1) / 2) * size.height)
            let r = v.ray(through: point)
            // Distance from the world point to the ray.
            let toPoint = world - r.origin
            let miss = simd_length(toPoint - r.direction * simd_dot(toPoint, r.direction))
            #expect(miss < 1e-3, "\(size): \(miss)")
        }
    }

    @Test(.enabled(if: gpu)) func aClickPicksAndADragDoesNot() throws {
        let asset = PBRKit.sphere(PBRKit.material())
        let v = try view(asset)
        v.picking = PickingMesh(asset)
        var hits: [PickHit] = []
        v.onPick = { hits.append($0) }
        func event(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: y), modifierFlags: [],
                                            timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0,
                                            clickCount: 1, pressure: 1))
        }
        v.mouseDown(with: try event(.leftMouseDown, 64, 64))
        v.mouseUp(with: try event(.leftMouseUp, 65, 64))
        #expect(hits.count == 1)
        #expect(hits.first.map { abs($0.position.z - 1) < 0.02 } == true)
        v.mouseDown(with: try event(.leftMouseDown, 64, 64))
        v.mouseUp(with: try event(.leftMouseUp, 90, 64))
        #expect(hits.count == 1)
        // A click beside the sphere hits nothing.
        v.mouseDown(with: try event(.leftMouseDown, 2, 2))
        v.mouseUp(with: try event(.leftMouseUp, 2, 2))
        #expect(hits.count == 1)
    }
}
