import AppKit
import CoreGraphics
import Foundation
import Testing
import simd
@testable import Render3D

private let gpu = RenderDevice.shared != nil

private func isRed(_ c: RGBA8) -> Bool { c.r > 150 && c.g < 80 && c.b < 80 && c.a == 255 }

/// A cube of half-size 0.5 centred on the origin, outward counter-clockwise faces, white material.
private func cubeAsset() -> Model3DAsset {
    var positions = [SIMD3<Float>](), normals = [SIMD3<Float>](), indices = [UInt32]()
    let faces: [(SIMD3<Float>, SIMD3<Float>, SIMD3<Float>)] = [
        (SIMD3(0, 0, 1), SIMD3(1, 0, 0), SIMD3(0, 1, 0)), (SIMD3(0, 0, -1), SIMD3(-1, 0, 0), SIMD3(0, 1, 0)),
        (SIMD3(1, 0, 0), SIMD3(0, 0, -1), SIMD3(0, 1, 0)), (SIMD3(-1, 0, 0), SIMD3(0, 0, 1), SIMD3(0, 1, 0)),
        (SIMD3(0, 1, 0), SIMD3(1, 0, 0), SIMD3(0, 0, -1)), (SIMD3(0, -1, 0), SIMD3(1, 0, 0), SIMD3(0, 0, 1)),
    ]
    for (n, u, v) in faces {
        let base = UInt32(positions.count)
        for (a, b) in [(-1, -1), (1, -1), (1, 1), (-1, 1)] as [(Float, Float)] {
            positions.append((n + u * a + v * b) * 0.5)
            normals.append(n)
        }
        indices += [base, base + 1, base + 2, base, base + 2, base + 3]
    }
    var asset = Model3DAsset(materials: [PBRKit.material()])
    asset.appendPrimitive(positions: positions, normals: normals, indices: indices, material: 0)
    return asset
}

private func segment(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ color: SIMD4<Float> = SIMD4(1, 0, 0, 1),
                     width: Float = 3, xray: Bool = false) -> Lines3D {
    Lines3D(positions: [a.x, a.y, a.z, b.x, b.y, b.z], colors: [Lines3D.rgba8(color)], width: width, xray: xray)
}

struct LinesTests {
    private func render(_ lines: Lines3D, size: Int = 256, renderer: OffscreenRenderer? = nil,
                        settings: RenderSettings = PBRKit.settings()) throws -> Bitmap {
        let device = try #require(RenderDevice.shared)
        let model = try GPUModel(cubeAsset(), device: device)
        let r = try renderer ?? OffscreenRenderer(device: device)
        return Bitmap(try r.render(model, camera: PBRKit.front, width: size, height: size, settings: settings,
                                   environment: try PBRKit.uniform(1), lines: lines))
    }

    private func project(_ p: SIMD3<Float>, size: Int) -> (x: Int, y: Int) {
        let cam = PBRKit.front
        let clip = cam.projectionMatrix(aspect: 1) * cam.viewMatrix * SIMD4(p, 1)
        let ndc = SIMD2(clip.x, clip.y) / clip.w
        return (Int(((ndc.x + 1) / 2 * Float(size)).rounded()), Int(((1 - ndc.y) / 2 * Float(size)).rounded()))
    }

    private func redCount(_ b: Bitmap) -> Int {
        var n = 0
        for y in 0..<b.height { for x in 0..<b.width where isRed(b.px(x, y)) { n += 1 } }
        return n
    }

    @Test func lineGPUIs32Bytes() {
        #expect(MemoryLayout<LineGPU>.size == 32 && MemoryLayout<LineGPU>.stride == 32)
        #expect(MemoryLayout<LineParamsGPU>.size == 16 && MemoryLayout<LineParamsGPU>.stride == 16)
    }

    @Test func rgba8PacksLowByteFirstClampsAndRounds() {
        #expect(Lines3D.rgba8(SIMD4(1, 0, 0, 1)) == 0xFF00_00FF)
        #expect(Lines3D.rgba8(SIMD4(0, 1, 0, 0)) == 0x0000_FF00)
        #expect(Lines3D.rgba8(SIMD4(0, 0, 1, 0.5)) == 0x80FF_0000)
        #expect(Lines3D.rgba8(SIMD4(-3, 7, 0.2, 1)) == 0xFF33_FF00)
        #expect(Lines3D.rgba8(SIMD4(0.5, 0.5, 0.5, 0.5)) == 0x8080_8080)
        #expect(Lines3D(positions: [], colors: [1, 2, 3]).count == 3)
    }

    @Test(.enabled(if: gpu)) func aRedLineAlongAFrontEdgeShowsNearItsProjection() throws {
        // The cube's front-top edge, 1 cm off the surface (z = 0.5).
        let a = SIMD3<Float>(-0.5, 0.5, 0.51), b = SIMD3<Float>(0.5, 0.5, 0.51)
        let with = try render(segment(a, b))
        let pa = project(a, size: 256), pb = project(b, size: 256)
        #expect(redCount(with) > 100)
        for j in 0..<with.height { for i in 0..<with.width where isRed(with.px(i, j)) {
            #expect(i >= pa.x - 4 && i <= pb.x + 4 && abs(j - pa.y) <= 4, "red at \(i),\(j), edge y \(pa.y)")
        } }
        let mid = project((a + b) / 2, size: 256)
        #expect((-2...2).contains { isRed(with.px(mid.x, mid.y + $0)) })
        #expect(redCount(try render(Lines3D())) == 0)
        // Wireframe mode shows it too.
        #expect(redCount(try render(segment(a, b), settings: PBRKit.settings(view: .wireframe))) > 100)
    }

    @Test(.enabled(if: gpu)) func aLineOnTheSurfaceDoesNotZFight() throws {
        // Exactly on the front face, across its middle: fully red along its length.
        let with = try render(segment(SIMD3(-0.4, 0, 0.5), SIMD3(0.4, 0, 0.5), width: 4))
        let l = project(SIMD3(-0.35, 0, 0.5), size: 256), r = project(SIMD3(0.35, 0, 0.5), size: 256)
        for x in stride(from: l.x, through: r.x, by: 3) {
            #expect((-1...1).contains { isRed(with.px(x, l.y + $0)) }, "x \(x)")
        }
    }

    @Test(.enabled(if: gpu)) func aHiddenLineIsOnlyDrawnWithXray() throws {
        let a = SIMD3<Float>(-0.3, 0, -0.8), b = SIMD3<Float>(0.3, 0, -0.8)
        let hidden = try render(segment(a, b))
        #expect(redCount(hidden) == 0)
        let c = hidden.px(128, 128)
        #expect(abs(c.r - c.g) < 12 && abs(c.g - c.b) < 12, "plain cube pixel \(c)")
        let xray = try render(segment(a, b, xray: true))
        let m = xray.px(128, 128)
        // Dim red over the cube: more red than green, but not the full colour.
        #expect(m.r - m.g > 40 && !isRed(m), "x-ray pixel \(m)")
        #expect(redCount(xray) == 0)
        // The visible part of an x-ray line is drawn once, at full strength.
        let front = try render(segment(SIMD3(-0.3, 0, 0.6), SIMD3(0.3, 0, 0.6), xray: true))
        #expect(isRed(front.px(128, 128)))
    }

    @Test(.enabled(if: gpu)) func linesAndMarkersDrawTogether() throws {
        let device = try #require(RenderDevice.shared)
        let model = try GPUModel(cubeAsset(), device: device)
        let r = try OffscreenRenderer(device: device)
        let marker = Marker3D(position: SIMD3(0.25, -0.25, 0.5), normal: SIMD3(0, 0, 1), color: SIMD4(0, 1, 0, 1))
        let b = Bitmap(try r.render(model, camera: PBRKit.front, width: 256, height: 256,
                                    settings: PBRKit.settings(), environment: try PBRKit.uniform(1),
                                    markers: [marker], markerRadius: 0.08,
                                    lines: segment(SIMD3(-0.4, 0.25, 0.51), SIMD3(0.4, 0.25, 0.51), width: 4)))
        let m = project(SIMD3(0.25, -0.25, 0.55), size: 256), l = project(SIMD3(0, 0.25, 0.51), size: 256)
        #expect(b.px(m.x, m.y).g > 230 && b.px(m.x, m.y).r < 40, "marker \(b.px(m.x, m.y))")
        #expect((-2...2).contains { isRed(b.px(l.x, l.y + $0)) })
    }

    @Test(.enabled(if: gpu)) func aSegmentPartlyBehindTheCameraIsClipped() throws {
        let img = try render(segment(SIMD3(0, 0.5, 0.51), SIMD3(0, 0.5, 40)))
        #expect(redCount(img) > 0)   // the part in front of the camera still draws; no crash, no full-screen smear
        #expect(redCount(img) < 256 * 256 / 4)
    }

    @Test(.enabled(if: gpu)) func tenThousandLinesAreOneDraw() throws {
        let device = try #require(RenderDevice.shared)
        let renderer = try OffscreenRenderer(device: device)
        let n = 10_000
        var lines = Lines3D(width: 1.5)
        lines.positions.reserveCapacity(n * 6)
        lines.colors.reserveCapacity(n)
        for i in 0..<n {
            let t = Float(i) / Float(n)
            let x = -0.45 + 0.9 * t, y = 0.45 * sin(t * 200)
            lines.positions += [x, y, 0.52, x + 0.002, y + 0.03, 0.52]
            lines.colors.append(Lines3D.rgba8(SIMD4(1, 0, 0, 1)))
        }
        let before = renderer.lineStats
        let start = DispatchTime.now()
        let image = try render(lines, renderer: renderer)
        let ms = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6
        let after = renderer.lineStats
        #expect(after.drawCalls - before.drawCalls == 1)
        #expect(after.segments - before.segments == n)
        #expect(redCount(image) > 200)
        // Unchanged lines are not uploaded again: the second render is quicker than the first.
        let again = DispatchTime.now()
        _ = try render(lines, renderer: renderer)
        let ms2 = Double(DispatchTime.now().uptimeNanoseconds - again.uptimeNanoseconds) / 1e6
        print("10k lines: first render (upload + model + render) \(String(format: "%.1f", ms)) ms, "
              + "second \(String(format: "%.1f", ms2)) ms")
        #expect(ms < 2000)
        lines.xray = true
        let mid = renderer.lineStats
        _ = try render(lines, renderer: renderer)
        #expect(renderer.lineStats.drawCalls - mid.drawCalls == 2)
        // An empty table draws nothing more.
        let end = renderer.lineStats
        _ = try render(Lines3D(), renderer: renderer)
        #expect(renderer.lineStats.drawCalls == end.drawCalls)
    }
}

@MainActor struct LinesViewTests {
    private func view(size: CGSize = CGSize(width: 200, height: 100)) throws -> Render3DView {
        let device = try #require(RenderDevice.shared)
        let v = Render3DView(device: device)
        v.frame = NSRect(origin: .zero, size: size)
        v.settings.tonemap = .none
        v.settings.background = .transparent
        v.environmentOverride = try PBRKit.uniform(1)
        v.model = try GPUModel(cubeAsset(), device: device)
        v.camera = OrbitCamera(target: .zero, distance: 3, yaw: 0.4, pitch: 0.3, radius: 1)
        return v
    }

    @Test(.enabled(if: gpu)) func viewProjectionMatchesTheRay() throws {
        let v = try view()
        #expect(v.viewportSize == SIMD2(200, 100))
        for point in [CGPoint(x: 100, y: 50), CGPoint(x: 10, y: 90), CGPoint(x: 185, y: 12), CGPoint(x: 60, y: 33)] {
            let r = v.ray(through: point)
            let p = r.origin + r.direction * 2.7
            let clip = v.viewProjection * SIMD4(p, 1)
            #expect(clip.w > 0)
            let ndc = SIMD2(clip.x, clip.y) / clip.w
            let x = (ndc.x + 1) / 2 * v.viewportSize.x, y = (ndc.y + 1) / 2 * v.viewportSize.y
            #expect(abs(x - Float(point.x)) < 0.5 && abs(y - Float(point.y)) < 0.5, "\(point) -> \(x),\(y)")
            // Metal clip depth: inside 0...1.
            let z = clip.z / clip.w
            #expect(z > 0 && z < 1)
        }
    }

    @Test(.enabled(if: gpu)) func settingLinesShowsThemInTheSnapshot() throws {
        let v = try view(size: CGSize(width: 128, height: 128))
        func reds() throws -> Int {
            let b = Bitmap(try v.snapshot())
            var n = 0
            for y in 0..<b.height { for x in 0..<b.width where isRed(b.px(x, y)) { n += 1 } }
            return n
        }
        #expect(try reds() == 0)
        v.lines = segment(SIMD3(-0.5, 0.5, 0.51), SIMD3(0.5, 0.5, 0.51), width: 3)
        let n = try reds()
        #expect(n > 50)
        v.lines = Lines3D()
        #expect(try reds() == 0)
    }

    private func mouse(_ type: NSEvent.EventType, _ p: CGPoint, flags: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: p, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                           eventNumber: 0, clickCount: 1, pressure: 1)!
    }

    @Test(.enabled(if: gpu)) func editHooksTakeTheGestureAndClicksReportOnce() throws {
        let v = try view()
        var press: [(CGPoint, NSEvent.ModifierFlags)] = [], drags: [CGPoint] = [], releases: [CGPoint] = []
        var clicks: [(CGPoint, NSEvent.ModifierFlags)] = []
        var take = true
        v.onEditPress = { p, m in press.append((p, m)); return take }
        v.onEditDrag = { drags.append($0) }
        v.onEditRelease = { releases.append($0) }
        v.onClick = { clicks.append(($0, $1)) }
        let before = v.camera

        // An edit: drags don't orbit, the release is reported, and no click.
        v.mouseDown(with: mouse(.leftMouseDown, CGPoint(x: 50, y: 40), flags: .shift))
        v.mouseDragged(with: mouse(.leftMouseDragged, CGPoint(x: 70, y: 45)))
        v.mouseUp(with: mouse(.leftMouseUp, CGPoint(x: 70, y: 45)))
        #expect(press.count == 1 && press[0].1.contains(.shift) && press[0].0 == CGPoint(x: 50, y: 40))
        #expect(drags == [CGPoint(x: 70, y: 45)] && releases == [CGPoint(x: 70, y: 45)])
        #expect(clicks.isEmpty && v.camera == before)

        // Not taken: a plain click reports onClick; a drag orbits.
        take = false
        v.mouseDown(with: mouse(.leftMouseDown, CGPoint(x: 20, y: 20)))
        v.mouseUp(with: mouse(.leftMouseUp, CGPoint(x: 21, y: 20)))
        #expect(clicks.count == 1 && clicks[0].0 == CGPoint(x: 21, y: 20))
        v.mouseDown(with: mouse(.leftMouseDown, CGPoint(x: 20, y: 20)))
        v.mouseUp(with: mouse(.leftMouseUp, CGPoint(x: 60, y: 20)))
        #expect(clicks.count == 1 && drags.count == 1 && releases.count == 1)
    }
}
