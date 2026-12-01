import CoreGraphics
import Foundation
import ImageIO
import Testing
import simd
@testable import Render3D

/// Linear HDR readback (`renderLinear`), EXR writing, batch sizing and purging cached targets.
struct OffscreenTests {
    private static let gpu = RenderDevice.shared != nil

    private static func half(_ bits: UInt16) -> Float { Float(Float16(bitPattern: bits)) }

    private struct Fixture {
        var asset: Model3DAsset
        var model: GPUModel
        var renderer: OffscreenRenderer
    }

    private static func fixture() throws -> Fixture {
        let url = try #require(Bundle.module.url(forResource: "cube", withExtension: "glb", subdirectory: "Fixtures"))
        let asset = try GLTFLoader.load(contentsOf: url)
        let device = try #require(RenderDevice.shared)
        return Fixture(asset: asset, model: try GPUModel(asset, device: device),
                       renderer: try OffscreenRenderer(device: device))
    }

    private static var settings: RenderSettings {
        var s = RenderSettings()
        s.background = .transparent
        return s
    }

    private static func pixel(_ image: LinearImage, _ x: Int, _ y: Int) -> SIMD4<Float> {
        let i = (y * image.width + x) * 4
        return SIMD4(half(image.pixels[i]), half(image.pixels[i + 1]), half(image.pixels[i + 2]), half(image.pixels[i + 3]))
    }

    private static func rgba8(_ image: CGImage, _ x: Int, _ y: Int) -> [UInt8] {
        let data = image.dataProvider!.data! as Data
        let i = (y * image.width + x) * 4
        return Array(data[i..<i + 4])
    }

    @Test func batchSizes() {
        #expect(OffscreenRenderer.batchSize(width: 1024, height: 1024, sampleCount: 4) == 8)
        #expect(OffscreenRenderer.batchSize(width: 2160, height: 2160, sampleCount: 4) == 1)   // 280 MB per view: 512 MiB / 280 MB = 1
        #expect(OffscreenRenderer.batchSize(width: 1920, height: 1080, sampleCount: 4) == 4)
        #expect(OffscreenRenderer.batchSize(width: 8192, height: 8192, sampleCount: 4) == 1)
        #expect(OffscreenRenderer.batchSize(width: 64, height: 64) == 8)
        // One sample: 12 + 4 = 16 bytes per pixel, so 32 MiB per view at 2048² -> 512 MiB / 64 MiB = 8; 4096² -> 2.
        #expect(OffscreenRenderer.batchSize(width: 4096, height: 2048, sampleCount: 1) == 4)
        #expect(OffscreenRenderer.batchSize(width: 4096, height: 4096, sampleCount: 1) == 2)
    }

    @Test(.enabled(if: gpu)) func linearImageOfTheCube() throws {
        let f = try Self.fixture()
        let view = OffscreenView(camera: .framing(f.asset.bounds), width: 64, height: 48)
        let images = try f.renderer.renderLinear(f.model, views: [view], settings: Self.settings)
        #expect(images.count == 1)
        let image = images[0]
        #expect(image.width == 64 && image.height == 48 && image.pixels.count == 64 * 48 * 4)
        #expect(Self.pixel(image, 0, 0).w == 0)
        let c = Self.pixel(image, 32, 24)
        #expect(abs(c.w - 1) < 0.01, "\(c)")
        #expect(c.x.isFinite && c.y.isFinite && c.z.isFinite && c.x >= 0 && c.y >= 0 && c.z >= 0)
        #expect(max(c.x, c.y, c.z) > 0)
    }

    @Test(.enabled(if: gpu)) func severalViewsKeepTheirOrderAndSizes() throws {
        let f = try Self.fixture()
        let camera = Camera3D.framing(f.asset.bounds)
        let sizes = [(32, 32), (48, 24), (32, 32), (16, 40)]
        let views = sizes.map { OffscreenView(camera: camera, width: $0.0, height: $0.1) }
        let images = try f.renderer.renderLinear(f.model, views: views, settings: Self.settings)
        #expect(images.count == 4)
        for (image, size) in zip(images, sizes) {
            #expect(image.width == size.0 && image.height == size.1 && image.pixels.count == size.0 * size.1 * 4)
        }
        // The two 32x32 views are the same picture.
        #expect(images[0] == images[2])
        #expect(Self.pixel(images[1], 24, 12).w > 0.9)
    }

    @Test(.enabled(if: gpu)) func markersStillDrawAfterALinearRender() throws {
        let f = try Self.fixture()
        let camera = Camera3D.framing(f.asset.bounds)
        let center = f.asset.bounds.center
        let normal = simd_normalize(camera.position - center)
        let marker = Marker3D(position: center + normal * f.asset.bounds.radius * 0.3, normal: normal,
                              color: SIMD4(0, 1, 0, 1))
        let radius = f.asset.bounds.radius * 0.4
        let plain = try f.renderer.render(f.model, camera: camera, width: 64, height: 64, settings: Self.settings)
        _ = try f.renderer.render(f.model, camera: camera, width: 64, height: 64, settings: Self.settings,
                                  markers: [marker], markerRadius: radius)
        _ = try f.renderer.renderLinear(f.model, views: [OffscreenView(camera: camera, width: 64, height: 64)],
                                        settings: Self.settings)
        let before = f.renderer.markerStats.instances
        let withMarker = try f.renderer.render(f.model, camera: camera, width: 64, height: 64,
                                               settings: Self.settings, markers: [marker], markerRadius: radius)
        #expect(f.renderer.markerStats.instances - before == 1)
        #expect(Self.rgba8(withMarker, 32, 32) != Self.rgba8(plain, 32, 32))
    }

    @Test(.enabled(if: gpu)) func purgeFreesTheTargets() throws {
        let f = try Self.fixture()
        let camera = Camera3D.framing(f.asset.bounds)
        _ = try f.renderer.render(f.model, camera: camera, width: 64, height: 64, settings: Self.settings)
        #expect(f.renderer.cachedTargetCount > 0)
        f.renderer.purgeTargets()
        #expect(f.renderer.cachedTargetCount == 0)
        let image = try f.renderer.render(f.model, camera: camera, width: 64, height: 64, settings: Self.settings)
        #expect(image.width == 64 && f.renderer.cachedTargetCount > 0)
        f.renderer.purgeTargets()
        let linear = try f.renderer.renderLinear(f.model, views: [OffscreenView(camera: camera, width: 64, height: 64)],
                                                 settings: Self.settings)
        #expect(linear.count == 1)
    }

    @Test(.enabled(if: gpu)) func exrRoundTrip() throws {
        let f = try Self.fixture()
        let view = OffscreenView(camera: .framing(f.asset.bounds), width: 64, height: 48)
        let image = try #require(try f.renderer.renderLinear(f.model, views: [view], settings: Self.settings).first)
        let cg = try #require(image.cgImage())
        #expect(cg.bitsPerComponent == 16 && cg.bitsPerPixel == 64)

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("offscreen-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("still.exr")
        try image.writeEXR(to: url)
        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        let read = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(read.width == 64 && read.height == 48)
    }

    @Test(.enabled(if: gpu)) func linearAgreesWithToneMappedCoverage() throws {
        let f = try Self.fixture()
        let camera = Camera3D.framing(f.asset.bounds)
        let linear = try #require(try f.renderer.renderLinear(
            f.model, views: [OffscreenView(camera: camera, width: 64, height: 64)], settings: Self.settings).first)
        let mapped = try f.renderer.render(f.model, camera: camera, width: 64, height: 64, settings: Self.settings)
        let p = Self.rgba8(mapped, 32, 32)
        let l = Self.pixel(linear, 32, 32)
        #expect(p[0] > 0 || p[1] > 0 || p[2] > 0)
        #expect(max(l.x, l.y, l.z) > 0)
    }
}
