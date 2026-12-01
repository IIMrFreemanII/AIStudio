import CoreGraphics
import Foundation
import ImageIO
import Testing
import simd
@testable import Render3D

private let gpu = RenderDevice.shared != nil

/// A square in the XY plane at depth `z`, facing +Z (counter-clockwise seen from +Z), spanning x from `x0` to `x1`
/// and half-height `h`. UVs follow glTF: (0,0) at the top-left, v down.
private struct Quad {
    var x0: Float = -1, x1: Float = 1, h: Float = 1, z: Float = 0
    var material: Int?
}

private func quad(h: Float = 1, z: Float = 0, material: Int? = nil) -> Quad {
    Quad(x0: -h, x1: h, h: h, z: z, material: material)
}

private func model(_ quads: [Quad], materials: [PBRMaterial] = [], textures: [TextureRef] = [],
                   images: [ImageSource] = []) -> Model3DAsset {
    var asset = Model3DAsset(materials: materials, textures: textures, images: images)
    for q in quads {
        asset.appendPrimitive(
            positions: [SIMD3(q.x0, -q.h, q.z), SIMD3(q.x1, -q.h, q.z), SIMD3(q.x1, q.h, q.z), SIMD3(q.x0, q.h, q.z)],
            normals: Array(repeating: SIMD3(0, 0, 1), count: 4),
            uv0: [SIMD2(0, 1), SIMD2(1, 1), SIMD2(1, 0), SIMD2(0, 0)],
            indices: [0, 1, 2, 0, 2, 3], material: q.material)
    }
    return asset
}

private func material(_ color: SIMD4<Float>, mode: AlphaMode = .opaque, doubleSided: Bool = false,
                      unlit: Bool = false) -> PBRMaterial {
    var m = PBRMaterial()
    m.baseColorFactor = color
    m.alphaMode = mode
    m.doubleSided = doubleSided
    m.unlit = unlit
    return m
}

private func render(_ asset: Model3DAsset, from position: SIMD3<Float> = SIMD3(0, 0, 3),
                    background: SIMD4<Float>? = nil) throws -> CGImage {
    let device = try #require(RenderDevice.shared)
    let model = try GPUModel(asset, device: device)
    let renderer = try OffscreenRenderer(device: device)
    let camera = Camera3D(position: position, target: .zero)
    // PBR: exact colours need no tone mapping, a transparent (or flat colour) background and a uniform white
    // environment; the background lives in the settings only.
    return try renderer.render(model, camera: camera, width: 64, height: 64,
                               settings: PBRKit.settings(background: background.map { .color($0) } ?? .transparent),
                               environment: try PBRKit.uniform(1))
}

private struct Pixel { var r, g, b, a: Int }

private func pixel(_ image: CGImage, _ x: Int, _ y: Int) -> Pixel {
    let data = image.dataProvider!.data! as Data
    let i = y * image.bytesPerRow + x * 4
    return Pixel(r: Int(data[i]), g: Int(data[i + 1]), b: Int(data[i + 2]), a: Int(data[i + 3]))
}

/// The 8-bit sRGB value of a linear component.
private func encode(_ c: Float) -> Int {
    let v = c <= 0.0031308 ? c * 12.92 : 1.055 * pow(c, 1 / 2.4) - 0.055
    return Int((v * 255).rounded())
}

private func makePNG(width: Int, height: Int, pixels: [UInt8]) -> Data {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    var bytes = pixels
    let ctx = CGContext(data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                        space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let image = ctx.makeImage()!
    let out = NSMutableData()
    let dest = CGImageDestinationCreateWithData(out, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, image, nil)
    CGImageDestinationFinalize(dest)
    return out as Data
}

@Suite struct RenderTests {
    @Test(.enabled(if: gpu)) func redQuadOnTransparent() throws {
        let image = try render(model([quad(material: 0)],
                                            materials: [material(SIMD4(1, 0, 0, 1))]))
        let c = pixel(image, 32, 32)
        // PBR: the default PBR material is a rough metal, so a red one is red under the white furnace (about 255).
        #expect(c.r > 150 && c.g < 60 && c.b < 60 && c.a == 255)
        #expect(pixel(image, 1, 1).a == 0)
    }

    @Test(.enabled(if: gpu)) func backgroundFillsTheCorners() throws {
        let image = try render(model([quad(h: 0.5, material: 0)],
                                            materials: [material(SIMD4(1, 0, 0, 1))]),
                               background: SIMD4(0, 0, 1, 1))
        let corner = pixel(image, 1, 1)
        #expect(corner.b > 250 && corner.r < 5 && corner.g < 5 && corner.a == 255)
    }

    @Test(.enabled(if: gpu)) func texturedQuadKeepsLeftRightAndTopDown() throws {
        // 2x1: left red, right blue.
        let png = makePNG(width: 2, height: 1, pixels: [255, 0, 0, 255, 0, 0, 255, 255])
        var m = PBRMaterial()
        m.baseColorTexture = TextureInfo(texture: 0)
        m.unlit = true
        let asset = model([quad(material: 0)], materials: [m],
                         textures: [TextureRef(image: 0, sampler: SamplerDesc(magFilter: .nearest, minFilter: .nearest, mipmaps: false))],
                         images: [ImageSource(data: png, mimeType: "image/png")])
        let image = try render(asset)
        let left = pixel(image, 20, 32), right = pixel(image, 44, 32)
        #expect(left.r > 200 && left.b < 40)
        #expect(right.b > 200 && right.r < 40)
    }

    @Test(.enabled(if: gpu)) func nearerQuadWinsDepth() throws {
        let asset = model(
            [quad(h: 1.5, z: -0.5, material: 0), quad(h: 0.5, z: 0.5, material: 1)],
            materials: [material(SIMD4(1, 0, 0, 1)), material(SIMD4(0, 1, 0, 1))])
        let c = pixel(try render(asset), 32, 32)
        #expect(c.g > 150 && c.r < 60 && c.b < 60)
    }

    @Test(.enabled(if: gpu)) func singleSidedQuadSeenFromBehindIsCulled() throws {
        let asset = model([quad(material: 0)], materials: [material(SIMD4(1, 0, 0, 1))])
        #expect(pixel(try render(asset, from: SIMD3(0, 0, -3)), 32, 32).a == 0)
        #expect(pixel(try render(asset, from: SIMD3(0, 0, 3)), 32, 32).a == 255)
    }

    @Test(.enabled(if: gpu)) func doubleSidedQuadDrawsFromBehind() throws {
        let asset = model([quad(material: 0)],
                         materials: [material(SIMD4(1, 0, 0, 1), doubleSided: true)])
        let c = pixel(try render(asset, from: SIMD3(0, 0, -3)), 32, 32)
        #expect(c.a == 255 && c.r > 150)
    }

    @Test(.enabled(if: gpu)) func alphaMaskDiscardsBelowCutoff() throws {
        let asset = model([quad(material: 0)],
                         materials: [material(SIMD4(1, 0, 0, 0.3), mode: .mask)])
        #expect(pixel(try render(asset), 32, 32).a == 0)
    }

    @Test(.enabled(if: gpu)) func unlitOutputsTheBaseColour() throws {
        let color = SIMD4<Float>(0.2, 0.5, 0.8, 1)
        let asset = model([quad(material: 0)], materials: [material(color, unlit: true)])
        let c = pixel(try render(asset), 32, 32)
        #expect(abs(c.r - encode(0.2)) <= 3 && abs(c.g - encode(0.5)) <= 3 && abs(c.b - encode(0.8)) <= 3)
    }

    @Test(.enabled(if: gpu)) func twoMaterialsInOneModelColourCorrectly() throws {
        // Left half red, right half green: base_instance -> draws -> materials.
        let asset = model([Quad(x0: -1, x1: 0, material: 0), Quad(x0: 0, x1: 1, material: 1)],
                          materials: [material(SIMD4(1, 0, 0, 1)), material(SIMD4(0, 1, 0, 1))])
        let image = try render(asset)
        let l = pixel(image, 20, 32), r = pixel(image, 44, 32)
        #expect(l.r > 150 && l.g < 60 && l.b < 60)
        #expect(r.g > 150 && r.r < 60 && r.b < 60)
    }

    @Test(.enabled(if: gpu)) func materialNilUsesTheLitWhiteDefault() throws {
        let c = pixel(try render(model([quad(material: nil)])), 32, 32)
        // PBR: white metal, rough, under the white furnace comes out white.
        #expect(c.a == 255 && c.r > 100 && abs(c.r - c.g) <= 2 && abs(c.g - c.b) <= 2)
    }

    @Test(.enabled(if: gpu)) func severalViewsRenderInOneCallAndReuseTargets() throws {
        let device = try #require(RenderDevice.shared)
        let gpuModel = try GPUModel(model([quad(material: 0)], materials: [material(SIMD4(1, 0, 0, 1))]),
                                    device: device)
        let renderer = try OffscreenRenderer(device: device)
        let front = Camera3D(position: SIMD3(0, 0, 3), target: .zero)
        let back = Camera3D(position: SIMD3(0, 0, -3), target: .zero)
        let views = [OffscreenView(camera: front, width: 64, height: 64),
                     OffscreenView(camera: back, width: 64, height: 64),
                     OffscreenView(camera: front, width: 48, height: 32)]
        // PBR: tone mapping off, transparent background (the back view's alpha 0), uniform white environment.
        let settings = PBRKit.settings()
        let env = try PBRKit.uniform(1)
        let images = try renderer.render(gpuModel, views: views, settings: settings, environment: env)
        #expect(images.count == 3)
        #expect(images.map(\.width) == [64, 64, 48] && images.map(\.height) == [64, 64, 32])
        #expect(pixel(images[0], 32, 32).r > 150 && pixel(images[0], 32, 32).a == 255)
        #expect(pixel(images[1], 32, 32).a == 0)
        #expect(pixel(images[2], 24, 16).r > 150 && pixel(images[2], 24, 16).a == 255)
        let cached = renderer.cachedTargetCount
        #expect(cached == 3)
        let again = try renderer.render(gpuModel, views: views, settings: settings, environment: env)
        #expect(renderer.cachedTargetCount == cached)
        #expect(pixel(again[0], 32, 32).r == pixel(images[0], 32, 32).r)
    }
}

@Suite struct Camera3DTests {
    /// A point's clip position and depth after view and projection.
    private func project(_ p: SIMD3<Float>, _ camera: Camera3D, aspect: Float = 1) -> (x: Float, y: Float, z: Float) {
        let c = camera.projectionMatrix(aspect: aspect) * camera.viewMatrix * SIMD4(p, 1)
        return (c.x / c.w, c.y / c.w, c.z / c.w)
    }

    @Test func framingCentresTheBounds() {
        let bounds = Bounds3D(min: SIMD3(1, 2, 3), max: SIMD3(3, 6, 4))
        let p = project(bounds.center, Camera3D.framing(bounds, azimuth: 0.7, elevation: 0.3))
        #expect(abs(p.x) < 1e-4 && abs(p.y) < 1e-4)
    }

    @Test func nearMapsToOneAndFarToZero() {
        let camera = Camera3D(position: SIMD3(0, 0, 5), target: .zero, near: 0.5, far: 50)
        #expect(abs(project(SIMD3(0, 0, 5 - 0.5), camera).z - 1) < 1e-4)
        #expect(abs(project(SIMD3(0, 0, 5 - 50), camera).z) < 1e-4)
    }

    @Test func fieldOfViewSpansTheNarrowerSide() {
        let camera = Camera3D(position: .zero, target: SIMD3(0, 0, -1), fieldOfView: 60)
        let half = tan(Float(30) * .pi / 180)
        // Wide image: the vertical half-angle reaches the edge.
        #expect(abs(project(SIMD3(0, half, -1), camera, aspect: 2).y - 1) < 1e-4)
        // Tall image: the horizontal half-angle reaches the edge.
        #expect(abs(project(SIMD3(half, 0, -1), camera, aspect: 0.5).x - 1) < 1e-4)
    }
}
