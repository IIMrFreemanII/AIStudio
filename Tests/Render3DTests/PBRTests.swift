import CoreGraphics
import Foundation
import ImageIO
import Testing
import simd
@testable import Render3D

private let gpu = RenderDevice.shared != nil

/// One pixel of 8-bit RGBA (sRGB-encoded, premultiplied alpha, as the renderer's images hold it).
struct RGBA8 {
    var r: Int, g: Int, b: Int, a: Int
    /// The mean of the three colour bytes.
    var grey: Double { Double(r + g + b) / 3 }
}

/// A rendered image as bytes, whatever the CGImage's byte order.
struct Bitmap {
    let width: Int
    let height: Int
    let bytes: [UInt8]

    init(_ image: CGImage) {
        width = image.width
        height = image.height
        var data = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let ctx = CGContext(data: &data, width: image.width, height: image.height, bitsPerComponent: 8,
                            bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        bytes = data
    }

    func px(_ x: Int, _ y: Int) -> RGBA8 {
        let i = (y * width + x) * 4
        return RGBA8(r: Int(bytes[i]), g: Int(bytes[i + 1]), b: Int(bytes[i + 2]), a: Int(bytes[i + 3]))
    }

    /// Mean and variance of the grey value over a block.
    func stats(x: Range<Int>, y: Range<Int>) -> (mean: Double, variance: Double) {
        var sum = 0.0, sum2 = 0.0, n = 0.0
        for j in y {
            for i in x {
                let g = px(i, j).grey
                sum += g
                sum2 += g * g
                n += 1
            }
        }
        let mean = sum / n
        return (mean, sum2 / n - mean * mean)
    }
}

/// The linear value of an 8-bit sRGB byte.
func linearValue(_ byte: Int) -> Float {
    let c = Float(byte) / 255
    return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
}

/// The 8-bit sRGB byte of a linear value.
func srgbByte(_ c: Float) -> Int {
    let v = c <= 0.0031308 ? c * 12.92 : 1.055 * pow(c, 1 / 2.4) - 0.055
    return Int((min(max(v, 0), 1) * 255).rounded())
}

/// Shared builders for the PBR tests (internal, so the other Render3D test files can use them).
enum PBRKit {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var environments: [SIMD3<Float>: EnvironmentMap] = [:]

    /// A uniform environment of `radiance`, made once per value (tests share them).
    static func uniform(_ radiance: SIMD3<Float>) throws -> EnvironmentMap {
        let device = try #require(RenderDevice.shared)
        lock.lock()
        defer { lock.unlock() }
        if let e = environments[radiance] { return e }
        let e = try EnvironmentMap.uniform(radiance, device: device)
        environments[radiance] = e
        return e
    }

    static func uniform(_ v: Float) throws -> EnvironmentMap { try uniform(SIMD3(repeating: v)) }

    /// Settings for exact colours: no tone mapping, a transparent background, exposure 0.
    static func settings(background: RenderSettings.Background = .transparent,
                         tonemap: RenderSettings.Tonemap = .none, view: RenderSettings.ViewMode = .lit) -> RenderSettings {
        var s = RenderSettings()
        s.background = background
        s.tonemap = tonemap
        s.viewMode = view
        return s
    }

    static func material(base: SIMD4<Float> = SIMD4(1, 1, 1, 1), metallic: Float = 0, roughness: Float = 0.5)
        -> PBRMaterial {
        var m = PBRMaterial()
        m.baseColorFactor = base
        m.metallicFactor = metallic
        m.roughnessFactor = roughness
        return m
    }

    /// A UV sphere of radius 1 (64 × 32 segments) with normals and uv0, counter-clockwise outside.
    static func sphere(_ material: PBRMaterial, segments: Int = 64, rings: Int = 32) -> Model3DAsset {
        var positions = [SIMD3<Float>](), normals = [SIMD3<Float>](), uvs = [SIMD2<Float>]()
        for i in 0...rings {
            let theta = Float(i) / Float(rings) * .pi
            for j in 0...segments {
                let phi = Float(j) / Float(segments) * 2 * .pi
                let p = SIMD3(sin(theta) * cos(phi), cos(theta), sin(theta) * sin(phi))
                positions.append(p)
                normals.append(p)
                uvs.append(SIMD2(Float(j) / Float(segments), Float(i) / Float(rings)))
            }
        }
        var indices = [UInt32]()
        for i in 0..<rings {
            for j in 0..<segments {
                let a = UInt32(i * (segments + 1) + j), b = a + 1, c = a + UInt32(segments + 1), d = c + 1
                indices += [a, b, c, b, d, c]
            }
        }
        var asset = Model3DAsset(materials: [material])
        asset.appendPrimitive(positions: positions, normals: normals, uv0: uvs, indices: indices, material: 0)
        return asset
    }

    /// A square of half-size `h` at z = 0 facing +Z, uv (0,0) at the top left.
    static func quad(_ material: PBRMaterial, h: Float = 1, textures: [TextureRef] = [], images: [ImageSource] = [],
                     tangent: SIMD4<Float>? = nil, uv1: SIMD2<Float>? = nil) -> Model3DAsset {
        var asset = Model3DAsset(materials: [material], textures: textures, images: images)
        asset.appendPrimitive(
            positions: [SIMD3(-h, -h, 0), SIMD3(h, -h, 0), SIMD3(h, h, 0), SIMD3(-h, h, 0)],
            normals: Array(repeating: SIMD3(0, 0, 1), count: 4),
            tangents: tangent.map { Array(repeating: $0, count: 4) },
            uv0: [SIMD2(0, 1), SIMD2(1, 1), SIMD2(1, 0), SIMD2(0, 0)],
            uv1: uv1.map { Array(repeating: $0, count: 4) },
            indices: [0, 1, 2, 0, 2, 3], material: 0)
        return asset
    }

    /// Crisp sampling, so a few texels can be told apart.
    static let nearest = SamplerDesc(magFilter: .nearest, minFilter: .nearest, mipmaps: false)

    /// PNG images from raw RGBA rows, with one texture (nearest sampler) per image, in order.
    static func textures(_ images: [(width: Int, height: Int, rgba: [UInt8])]) -> (textures: [TextureRef], images: [ImageSource]) {
        (images.indices.map { TextureRef(image: $0, sampler: nearest) },
         images.map { ImageSource(data: png(width: $0.width, height: $0.height, pixels: $0.rgba), mimeType: "image/png") })
    }

    /// A 1×1 texture.
    static func pixel(_ r: UInt8, _ g: UInt8, _ b: UInt8, _ a: UInt8 = 255) -> (width: Int, height: Int, rgba: [UInt8]) {
        (1, 1, [r, g, b, a])
    }

    /// 2×2: red, blue / blue, red.
    static let checker: (width: Int, height: Int, rgba: [UInt8]) =
        (2, 2, [255, 0, 0, 255, 0, 0, 255, 255, 0, 0, 255, 255, 255, 0, 0, 255])

    /// Mean absolute byte difference between two images.
    static func meanDifference(_ a: Bitmap, _ b: Bitmap) -> Double {
        var d = 0
        for i in 0..<a.bytes.count { d += abs(Int(a.bytes[i]) - Int(b.bytes[i])) }
        return Double(d) / Double(a.bytes.count)
    }

    static let front = Camera3D(position: SIMD3(0, 0, 3), target: .zero)

    static func render(_ asset: Model3DAsset, camera: Camera3D = front, size: Int = 128,
                       settings: RenderSettings = settings(), environment: EnvironmentMap? = nil) throws -> Bitmap {
        let device = try #require(RenderDevice.shared)
        let model = try GPUModel(asset, device: device)
        let renderer = try OffscreenRenderer(device: device)
        let env = try environment ?? uniform(1)
        return Bitmap(try renderer.render(model, camera: camera, width: size, height: size, settings: settings,
                                          environment: env))
    }

    static func png(width: Int, height: Int, pixels: [UInt8]) -> Data {
        var bytes = pixels
        let ctx = CGContext(data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let out = NSMutableData()
        let dest = CGImageDestinationCreateWithData(out, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
        CGImageDestinationFinalize(dest)
        return out as Data
    }

    /// An environment whose half around −Z (the way the camera looks) is `ahead` and the rest is `behind`.
    static func splitEnvironment(ahead: SIMD3<Float>, behind: SIMD3<Float>) throws -> EnvironmentMap {
        let device = try #require(RenderDevice.shared)
        let w = 256, h = 128
        var pixels = [Float16](repeating: 1, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let c = x >= w / 4 && x < 3 * w / 4 ? ahead : behind
                let o = (y * w + x) * 4
                pixels[o] = Float16(c.x); pixels[o + 1] = Float16(c.y); pixels[o + 2] = Float16(c.z)
            }
        }
        return try EnvironmentMap(image: HDRImage(width: w, height: h, pixels: pixels), name: "split", device: device)
    }
}

@Suite struct PBRTests {
    // MARK: Pictures for a human look

    /// Writes four PNGs when `PBR_CHECK_DIR` is set (run with `TEST_RUNNER_PBR_CHECK_DIR=<dir>`): a lit sphere under
    /// .studio and under .sunset with the default AgX settings, the fixture cube, and a gallery of materials.
    @Test(.enabled(if: gpu && ProcessInfo.processInfo.environment["PBR_CHECK_DIR"] != nil))
    func writeVisualChecks() throws {
        let dir = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["PBR_CHECK_DIR"]))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let device = try #require(RenderDevice.shared)
        let renderer = try OffscreenRenderer(device: device)
        func save(_ image: CGImage, _ name: String) throws {
            let url = dir.appendingPathComponent(name)
            let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
            CGImageDestinationAddImage(dest, image, nil)
            #expect(CGImageDestinationFinalize(dest))
        }
        var studio = RenderSettings()
        studio.environment = .studio
        var sunset = RenderSettings()
        sunset.environment = .sunset
        let gold = PBRKit.material(base: SIMD4(1.0, 0.77, 0.34, 1), metallic: 1, roughness: 0.3)
        let red = PBRKit.material(base: SIMD4(0.8, 0.08, 0.05, 1), metallic: 0, roughness: 0.35)
        try save(renderer.render(GPUModel(PBRKit.sphere(gold), device: device), camera: PBRKit.front, width: 512,
                                 height: 512, settings: studio), "sphere-studio.png")
        try save(renderer.render(GPUModel(PBRKit.sphere(red), device: device), camera: PBRKit.front, width: 512,
                                 height: 512, settings: sunset), "sphere-sunset.png")
        let url = try #require(Bundle.module.url(forResource: "cube", withExtension: "glb", subdirectory: "Fixtures"))
        let cube = try GLTFLoader.load(contentsOf: url)
        try save(renderer.render(GPUModel(cube, device: device), camera: .framing(cube.bounds), width: 512,
                                 height: 512, settings: studio), "cube-studio.png")

        // Five spheres in a row: rough dielectric, glossy dielectric, rough metal, clearcoat + sheen cloth, glass.
        var coat = PBRKit.material(base: SIMD4(0.05, 0.2, 0.6, 1), metallic: 0, roughness: 0.5)
        coat.clearcoatFactor = 1
        coat.clearcoatRoughnessFactor = 0.03
        var cloth = PBRKit.material(base: SIMD4(0.1, 0.1, 0.12, 1), metallic: 0, roughness: 0.9)
        cloth.sheenColorFactor = SIMD3(0.9, 0.7, 0.9)
        cloth.sheenRoughnessFactor = 0.4
        var glass = PBRKit.material(base: SIMD4(0.9, 1, 0.95, 1), metallic: 0, roughness: 0.05)
        glass.transmissionFactor = 1
        glass.thicknessFactor = 1
        let row = [PBRKit.material(base: SIMD4(0.8, 0.8, 0.8, 1), metallic: 0, roughness: 0.9),
                   PBRKit.material(base: SIMD4(0.8, 0.8, 0.8, 1), metallic: 0, roughness: 0.15),
                   PBRKit.material(base: SIMD4(0.95, 0.64, 0.54, 1), metallic: 1, roughness: 0.5), coat, cloth, glass]
        var gallery = Model3DAsset(materials: row)
        for (i, _) in row.enumerated() {
            let one = PBRKit.sphere(row[i])
            let c = one.primitiveCopy(0)
            gallery.appendPrimitive(positions: c.positions.map { $0 + SIMD3(Float(i) * 2.2, 0, 0) },
                                    normals: c.normals, uv0: c.uv0, indices: c.indices, material: i)
        }
        var wide = sunset
        wide.background = .environment(blur: 0.8)
        let camera = Camera3D(position: SIMD3(5.5, 0.6, 12), target: SIMD3(5.5, 0, 0), fieldOfView: 30)
        try save(renderer.render(GPUModel(gallery, device: device), camera: camera, width: 1024, height: 320,
                                 settings: wide), "gallery-sunset.png")
    }

    // MARK: White furnace

    @Test(.enabled(if: gpu), arguments: [0.0, 0.5, 1.0] as [Float])
    func whiteMetalIsInvisibleInAFurnace(roughness: Float) throws {
        let m = PBRKit.material(metallic: 1, roughness: roughness)
        for radiance: Float in [1, 0.5] {
            let c = try PBRKit.render(PBRKit.sphere(m), environment: PBRKit.uniform(radiance)).px(64, 64)
            // Within 5 % of the environment (the 1.0 case saturates, so it can only fall short).
            for v in [c.r, c.g, c.b] {
                #expect(abs(linearValue(v) / radiance - 1) < 0.05, "roughness \(roughness), radiance \(radiance): \(c)")
            }
        }
    }

    @Test(.enabled(if: gpu)) func whiteDielectricConservesEnergy() throws {
        let m = PBRKit.material(metallic: 0, roughness: 0.5)
        for radiance: Float in [1, 0.5] {
            let c = try PBRKit.render(PBRKit.sphere(m), environment: PBRKit.uniform(radiance)).px(64, 64)
            for v in [c.r, c.g, c.b] {
                let ratio = linearValue(v) / radiance
                #expect(ratio > 0.9 && ratio < 1.1, "radiance \(radiance): \(c)")
            }
        }
    }

    // MARK: Colours

    @Test(.enabled(if: gpu)) func redMetalIsRed() throws {
        let m = PBRKit.material(base: SIMD4(1, 0, 0, 1), metallic: 1, roughness: 0.4)
        let c = try PBRKit.render(PBRKit.sphere(m)).px(64, 64)
        #expect(c.r > 230 && c.g < 30 && c.b < 30, "\(c)")
    }

    @Test(.enabled(if: gpu)) func redDielectricShowsWhiteSpecularAtGrazingAngles() throws {
        let m = PBRKit.material(base: SIMD4(1, 0, 0, 1), metallic: 0, roughness: 0.2)
        let image = try PBRKit.render(PBRKit.sphere(m), size: 256)
        let centre = image.px(128, 128)
        #expect(centre.r > 200 && centre.g < 90 && centre.b < 90, "\(centre)")
        // Near the limb the Fresnel term lifts green and blue towards white.
        var best = 0
        for x in 128..<256 {
            let p = image.px(x, 128)
            if p.a == 255 { best = max(best, min(p.g, p.b)) }
        }
        #expect(best > centre.g + 60 && best > 130, "centre \(centre), limb green/blue up to \(best)")
    }

    @Test(.enabled(if: gpu)) func emissiveGreenOnBlackShowsGreen() throws {
        var m = PBRKit.material(base: SIMD4(0, 0, 0, 1), metallic: 0, roughness: 0.5)
        m.emissiveFactor = SIMD3(0, 1, 0)
        let c = try PBRKit.render(PBRKit.quad(m), environment: PBRKit.uniform(0)).px(64, 64)
        #expect(c.g > 240 && c.r < 10 && c.b < 10, "\(c)")
    }

    @Test(.enabled(if: gpu)) func emissiveStrengthScalesTheLight() throws {
        var m = PBRKit.material(base: SIMD4(0, 0, 0, 1), metallic: 0, roughness: 0.5)
        m.emissiveFactor = SIMD3(0.2, 0.2, 0.2)
        m.emissiveStrength = 2
        let c = try PBRKit.render(PBRKit.quad(m), environment: PBRKit.uniform(0)).px(64, 64)
        #expect(abs(linearValue(c.g) - 0.4) < 0.02, "\(c)")
    }

    // MARK: Normal mapping

    @Test(.enabled(if: gpu)) func aTiltedNormalMapChangesTheShading() throws {
        // A constant normal map tilted towards +x, on a quad with no tangents (the shader derives the frame).
        let n = simd_normalize(SIMD3<Float>(0.5, 0, 0.866))
        let pixel: [UInt8] = [UInt8((n.x * 0.5 + 0.5) * 255), 128, UInt8((n.z * 0.5 + 0.5) * 255), 255]
        let png = PBRKit.png(width: 2, height: 2, pixels: pixel + pixel + pixel + pixel)
        var flat = PBRKit.material(metallic: 0, roughness: 0.5)
        flat.baseColorFactor = SIMD4(0.8, 0.8, 0.8, 1)
        var mapped = flat
        mapped.normalTexture = TextureInfo(texture: 0)
        let textures = [TextureRef(image: 0)], images = [ImageSource(data: png, mimeType: "image/png")]
        let env = try EnvironmentMap.bundled(.sunset, device: try #require(RenderDevice.shared))
        let a = try PBRKit.render(PBRKit.quad(flat), environment: env).px(64, 64)
        let b = try PBRKit.render(PBRKit.quad(mapped, textures: textures, images: images), environment: env).px(64, 64)
        #expect(abs(a.r - b.r) + abs(a.g - b.g) + abs(a.b - b.b) > 12, "flat \(a), mapped \(b)")
    }

    // MARK: View modes

    @Test(.enabled(if: gpu)) func normalsModeShowsPlusZAsBlueGrey() throws {
        let c = try PBRKit.render(PBRKit.quad(PBRKit.material()), settings: PBRKit.settings(view: .normals)).px(64, 64)
        #expect(abs(c.r - 128) <= 3 && abs(c.g - 128) <= 3 && c.b >= 252, "\(c)")
    }

    @Test(.enabled(if: gpu)) func baseColorModeShowsTheExactBaseColour() throws {
        let color = SIMD4<Float>(0.2, 0.5, 0.8, 1)
        let c = try PBRKit.render(PBRKit.quad(PBRKit.material(base: color)),
                                  settings: PBRKit.settings(view: .baseColor)).px(64, 64)
        #expect(abs(c.r - srgbByte(0.2)) <= 3 && abs(c.g - srgbByte(0.5)) <= 3 && abs(c.b - srgbByte(0.8)) <= 3, "\(c)")
    }

    /// Roughness, metallic and occlusion are data: the shader writes them so the 8-bit pixel is value × 255 (0.5 → 128),
    /// not sRGB-encoded.
    @Test(.enabled(if: gpu)) func scalarModesShowTheirValueAsGrey() throws {
        let m = PBRKit.material(metallic: 0.25, roughness: 0.5)
        let rough = try PBRKit.render(PBRKit.quad(m), settings: PBRKit.settings(view: .roughness)).px(64, 64)
        #expect(abs(rough.r - 128) <= 3 && abs(rough.g - 128) <= 3 && abs(rough.b - 128) <= 3, "\(rough)")
        let metal = try PBRKit.render(PBRKit.quad(m), settings: PBRKit.settings(view: .metallic)).px(64, 64)
        #expect(abs(metal.r - 64) <= 3 && abs(metal.g - metal.r) <= 1 && abs(metal.b - metal.r) <= 1, "\(metal)")
        let ao = try PBRKit.render(PBRKit.quad(m), settings: PBRKit.settings(view: .occlusion)).px(64, 64)
        #expect(ao.r >= 252 && ao.g >= 252 && ao.b >= 252, "no occlusion texture is 1: \(ao)")
    }

    @Test(.enabled(if: gpu)) func uvCheckerShowsBothGreys() throws {
        let image = try PBRKit.render(PBRKit.quad(PBRKit.material()), settings: PBRKit.settings(view: .uvChecker))
        // Blue carries only the checker (0.2 × 0.8 = 0.16 and 0.8 × 0.8 = 0.64 as data → bytes 41 and 163).
        var dark = 0, light = 0
        for y in 10..<118 {
            for x in 10..<118 {
                let b = image.px(x, y).b
                if abs(b - 41) <= 4 { dark += 1 } else if abs(b - 163) <= 4 { light += 1 }
            }
        }
        #expect(dark > 2000 && light > 2000, "dark \(dark), light \(light)")
        // The uv shows through in red (u): its mean grows from the left of the quad to the right.
        func meanRed(_ xs: Range<Int>) -> Double {
            var sum = 0.0
            for y in 10..<118 { for x in xs { sum += Double(image.px(x, y).r) } }
            return sum / Double(108 * xs.count)
        }
        #expect(meanRed(70..<118) > meanRed(10..<58) + 10)
    }

    @Test(.enabled(if: gpu)) func wireframeDrawsDarkEdges() throws {
        let settings = PBRKit.settings(background: .color(SIMD4(1, 1, 1, 1)), view: .wireframe)
        let image = try PBRKit.render(PBRKit.quad(PBRKit.material(base: SIMD4(0.9, 0.2, 0.2, 1)), h: 0.8), size: 128,
                                      settings: settings)
        // A face point away from the diagonal, and the darkest pixel along the bottom edge and the diagonal.
        let face = image.px(88, 80).grey
        var edge = 255.0
        for y in 0..<128 { edge = min(edge, image.px(64, y).grey) }
        for i in 30..<100 { edge = min(edge, image.px(i, 128 - i).grey) }
        #expect(edge < face - 40, "face \(face), darkest edge \(edge)")
    }

    @Test(.enabled(if: gpu)) func clayIsGreyAndIgnoresTheBaseColour() throws {
        let settings = PBRKit.settings(view: .clay)
        let red = try PBRKit.render(PBRKit.quad(PBRKit.material(base: SIMD4(1, 0, 0, 1), metallic: 1)),
                                    settings: settings).px(64, 64)
        let blue = try PBRKit.render(PBRKit.quad(PBRKit.material(base: SIMD4(0, 0, 1, 1), roughness: 0.1)),
                                     settings: settings).px(64, 64)
        #expect(abs(red.r - red.g) <= 2 && abs(red.g - red.b) <= 2 && red.r > 100, "\(red)")
        #expect(abs(red.r - blue.r) <= 2 && abs(red.g - blue.g) <= 2 && abs(red.b - blue.b) <= 2, "\(red) vs \(blue)")
    }

    // MARK: Backgrounds

    @Test(.enabled(if: gpu)) func colourBackgroundFillsTheCorners() throws {
        let color = SIMD4<Float>(0.1, 0.4, 0.7, 1)
        let image = try PBRKit.render(PBRKit.quad(PBRKit.material(), h: 0.3),
                                      settings: PBRKit.settings(background: .color(color)))
        for (x, y) in [(1, 1), (126, 1), (1, 126), (126, 126)] {
            let c = image.px(x, y)
            #expect(abs(c.r - srgbByte(0.1)) <= 2 && abs(c.g - srgbByte(0.4)) <= 2 && abs(c.b - srgbByte(0.7)) <= 2
                    && c.a == 255, "\(c)")
        }
    }

    @Test(.enabled(if: gpu)) func transparentBackgroundHasAlphaZeroAtTheCorners() throws {
        let image = try PBRKit.render(PBRKit.quad(PBRKit.material(), h: 0.3), settings: PBRKit.settings())
        for (x, y) in [(1, 1), (126, 1), (1, 126), (126, 126)] { #expect(image.px(x, y).a == 0) }
        #expect(image.px(64, 64).a == 255)
    }

    @Test(.enabled(if: gpu)) func blurSmoothsTheEnvironmentBackground() throws {
        let env = try EnvironmentMap.bundled(.sunset, device: try #require(RenderDevice.shared))
        let asset = PBRKit.quad(PBRKit.material(), h: 0.05)
        let sharp = try PBRKit.render(asset, settings: PBRKit.settings(background: .environment(blur: 0)),
                                      environment: env)
        let blurred = try PBRKit.render(asset, settings: PBRKit.settings(background: .environment(blur: 1)),
                                        environment: env)
        func cornerVariance(_ b: Bitmap) -> Double {
            [(0, 0), (96, 0), (0, 96), (96, 96)].map { b.stats(x: $0.0..<$0.0 + 32, y: $0.1..<$0.1 + 32).variance }
                .reduce(0, +) / 4
        }
        let vs = cornerVariance(sharp), vb = cornerVariance(blurred)
        #expect(sharp.bytes != blurred.bytes)
        #expect(vb < vs, "variance sharp \(vs), blurred \(vb)")
        print("[pbr] background corner variance: blur 0 \(vs), blur 1 \(vb)")
    }

    // MARK: Tone mapping and exposure

    @Test(.enabled(if: gpu)) func toneMapsDifferAndExposureBrightens() throws {
        var m = PBRKit.material(base: SIMD4(2.5, 1.2, 0.3, 1))
        m.unlit = true
        var results: [RenderSettings.Tonemap: RGBA8] = [:]
        for t in RenderSettings.Tonemap.allCases {
            let c = try PBRKit.render(PBRKit.quad(m), settings: PBRKit.settings(tonemap: t)).px(64, 64)
            results[t] = c
            #expect(c.a == 255 && c.r <= 255 && c.g <= 255 && c.b <= 255 && c.r + c.g + c.b > 30, "\(t): \(c)")
        }
        print("[pbr] tone maps of (2.5, 1.2, 0.3): \(results)")
        let all = RenderSettings.Tonemap.allCases
        for i in 0..<all.count {
            for j in (i + 1)..<all.count {
                let a = results[all[i]]!, b = results[all[j]]!
                #expect(abs(a.r - b.r) + abs(a.g - b.g) + abs(a.b - b.b) > 6, "\(all[i]) vs \(all[j]): \(a) \(b)")
            }
        }
        var grey = PBRKit.material(base: SIMD4(0.18, 0.18, 0.18, 1))
        grey.unlit = true
        for t in all {
            var s0 = PBRKit.settings(tonemap: t), s1 = s0
            s1.exposure = 1
            s0.exposure = 0
            let a = try PBRKit.render(PBRKit.quad(grey), settings: s0).px(64, 64)
            let b = try PBRKit.render(PBRKit.quad(grey), settings: s1).px(64, 64)
            #expect(b.grey > a.grey + 5, "\(t): exposure 0 \(a), +1 \(b)")
        }
        // Mid grey stays mid grey under the filmic curves (it is a sanity check on the matrices and the polynomial).
        for t in [RenderSettings.Tonemap.agx, .aces, .neutral] {
            let c = try PBRKit.render(PBRKit.quad(grey), settings: PBRKit.settings(tonemap: t)).px(64, 64)
            #expect(c.grey > 90 && c.grey < 190, "\(t): 18% grey became \(c)")
        }
    }

    // MARK: Texture slots

    private func isRed(_ c: RGBA8) -> Bool { c.r > 200 && c.b < 60 }
    private func isBlue(_ c: RGBA8) -> Bool { c.b > 200 && c.r < 60 }

    @Test(.enabled(if: gpu)) func metallicRoughnessTextureDrivesBothFactors() throws {
        func view(_ mode: RenderSettings.ViewMode, g: UInt8, b: UInt8) throws -> RGBA8 {
            let t = PBRKit.textures([PBRKit.pixel(0, g, b)])
            var m = PBRKit.material(metallic: 1, roughness: 1)
            m.metallicRoughnessTexture = TextureInfo(texture: 0)
            return try PBRKit.render(PBRKit.quad(m, textures: t.textures, images: t.images),
                                     settings: PBRKit.settings(view: mode)).px(64, 64)
        }
        // B is metallic, G is roughness (data views: byte = value × 255).
        #expect(try view(.metallic, g: 128, b: 255).r >= 252)
        #expect(try view(.metallic, g: 128, b: 0).r <= 3)
        let rough = try view(.roughness, g: 128, b: 255)
        #expect(abs(rough.r - 128) <= 3, "\(rough)")
        // Lit, a red base: a metal keeps it pure, a dielectric picks up the white specular.
        func lit(b: UInt8) throws -> RGBA8 {
            let t = PBRKit.textures([PBRKit.pixel(0, 100, b)])
            var m = PBRKit.material(base: SIMD4(1, 0, 0, 1), metallic: 1, roughness: 1)
            m.metallicRoughnessTexture = TextureInfo(texture: 0)
            return try PBRKit.render(PBRKit.quad(m, textures: t.textures, images: t.images)).px(64, 64)
        }
        let metal = try lit(b: 255), dielectric = try lit(b: 0)
        #expect(dielectric.g > metal.g + 20, "metal \(metal), dielectric \(dielectric)")
    }

    @Test(.enabled(if: gpu)) func occlusionTextureDarkensTheLitResult() throws {
        let t = PBRKit.textures([PBRKit.pixel(64, 255, 255)])
        var m = PBRKit.material(metallic: 0, roughness: 0.5)
        let plain = try PBRKit.render(PBRKit.quad(m)).px(64, 64)
        m.occlusionTexture = TextureInfo(texture: 0)
        let asset = PBRKit.quad(m, textures: t.textures, images: t.images)
        let dark = try PBRKit.render(asset).px(64, 64)
        #expect(dark.grey < plain.grey - 60, "plain \(plain), occluded \(dark)")
        let view = try PBRKit.render(asset, settings: PBRKit.settings(view: .occlusion)).px(64, 64)
        #expect(abs(view.r - 64) <= 3 && abs(view.g - 64) <= 3, "\(view)")
    }

    @Test(.enabled(if: gpu)) func emissiveTimesFactorTimesStrength() throws {
        // sRGB texel (255, 128, 0) → linear (1, 0.216, 0); × factor 0.5 × strength 2 leaves it unchanged.
        let t = PBRKit.textures([PBRKit.pixel(255, 128, 0)])
        var m = PBRKit.material(base: SIMD4(0, 0, 0, 1), metallic: 0, roughness: 0.5)
        m.emissiveTexture = TextureInfo(texture: 0)
        m.emissiveFactor = SIMD3(0.5, 0.5, 0.5)
        m.emissiveStrength = 2
        let c = try PBRKit.render(PBRKit.quad(m, textures: t.textures, images: t.images),
                                  environment: PBRKit.uniform(0)).px(64, 64)
        #expect(c.r >= 252 && abs(c.g - 128) <= 4 && c.b <= 3, "\(c)")
    }

    @Test(.enabled(if: gpu)) func textureTransformMovesAndTilesTheTexture() throws {
        func base(_ transform: TextureTransform?) throws -> (left: RGBA8, middle: RGBA8) {
            let t = PBRKit.textures([PBRKit.checker])
            var m = PBRKit.material()
            m.baseColorTexture = TextureInfo(texture: 0, transform: transform)
            let image = try PBRKit.render(PBRKit.quad(m, textures: t.textures, images: t.images),
                                          settings: PBRKit.settings(view: .baseColor))
            // u ≈ 0.23 at x = 32 and 0.37 at x = 49; the top row of the checker is red, blue.
            return (image.px(32, 32), image.px(49, 32))
        }
        let none = try base(nil)
        #expect(isRed(none.left) && isRed(none.middle), "\(none)")
        let scaled = try base(TextureTransform(scale: SIMD2(2, 2)))   // u 0.37 → 0.74, blue
        #expect(isRed(scaled.left) && isBlue(scaled.middle), "\(scaled)")
        let moved = try base(TextureTransform(offset: SIMD2(0.5, 0)))   // u 0.23 → 0.73, blue
        #expect(isBlue(moved.left) && isBlue(moved.middle), "\(moved)")
    }

    @Test(.enabled(if: gpu)) func texCoordOneReadsTheSecondUVSet() throws {
        let t = PBRKit.textures([PBRKit.checker])
        func left(_ texCoord: Int) throws -> RGBA8 {
            var m = PBRKit.material()
            m.baseColorTexture = TextureInfo(texture: 0, texCoord: texCoord)
            // uv1 is constant (0.75, 0.25): the top-right texel, blue. uv0 at the left of the quad is red.
            return try PBRKit.render(PBRKit.quad(m, textures: t.textures, images: t.images, uv1: SIMD2(0.75, 0.25)),
                                     settings: PBRKit.settings(view: .baseColor)).px(32, 32)
        }
        let first = try left(0), second = try left(1)
        #expect(isRed(first) && isBlue(second), "uv0 \(first), uv1 \(second)")
    }

    @Test(.enabled(if: gpu)) func vertexTangentHandednessMirrorsTheGreenAxis() throws {
        // The normal map tilts towards green (the bitangent, N × T × w): up for w = 1, down for w = −1.
        let n = simd_normalize(SIMD3<Float>(0, 0.5, 0.866))
        let px: [UInt8] = [128, UInt8((n.y * 0.5 + 0.5) * 255), UInt8((n.z * 0.5 + 0.5) * 255), 255]
        let t = PBRKit.textures([(2, 2, px + px + px + px)])
        var m = PBRKit.material(metallic: 0, roughness: 0.8)
        m.normalTexture = TextureInfo(texture: 0)
        // Bright sky (+Y, the top half of the equirect), dark ground.
        let device = try #require(RenderDevice.shared)
        var pixels = [Float16](repeating: 1, count: 256 * 128 * 4)
        for y in 0..<128 { for x in 0..<256 { for k in 0..<3 { pixels[(y * 256 + x) * 4 + k] = y < 64 ? 0.8 : 0.02 } } }
        let env = try EnvironmentMap(image: HDRImage(width: 256, height: 128, pixels: pixels), name: "sky", device: device)
        func centre(w: Float) throws -> RGBA8 {
            try PBRKit.render(PBRKit.quad(m, textures: t.textures, images: t.images, tangent: SIMD4(1, 0, 0, w)),
                              environment: env).px(64, 64)
        }
        let up = try centre(w: 1), down = try centre(w: -1)
        #expect(up.grey > down.grey + 30, "w=1 \(up), w=-1 \(down)")
    }

    /// A glossy sphere under a two-tone environment: the layer textures change what the shader draws.
    private func layerImage(_ edit: (inout PBRMaterial) -> Void, textures: [(width: Int, height: Int, rgba: [UInt8])] = [])
        throws -> Bitmap {
        var m = PBRKit.material(base: SIMD4(0.2, 0.2, 0.25, 1), metallic: 0, roughness: 0.3)
        edit(&m)
        var asset = PBRKit.sphere(m)
        let t = PBRKit.textures(textures)
        asset.textures = t.textures
        asset.images = t.images
        let env = try PBRKit.splitEnvironment(ahead: SIMD3(1, 0.5, 0.1), behind: SIMD3(0.1, 0.3, 1))
        return try PBRKit.render(asset, size: 96, environment: env)
    }

    @Test(.enabled(if: gpu)) func clearcoatTextureChangesTheOutput() throws {
        let none = try layerImage({ $0.clearcoatFactor = 0 })
        let full = try layerImage({ $0.clearcoatFactor = 1; $0.clearcoatRoughnessFactor = 0.02 })
        let zero = try layerImage({ $0.clearcoatFactor = 1; $0.clearcoatRoughnessFactor = 0.02
            $0.clearcoatTexture = TextureInfo(texture: 0) }, textures: [PBRKit.pixel(0, 255, 255)])
        #expect(PBRKit.meanDifference(none, full) > 1, "coat has no effect")
        #expect(PBRKit.meanDifference(zero, full) > 1, "texture R = 0 does not remove the coat")
        #expect(PBRKit.meanDifference(zero, none) < 0.5, "texture R = 0 differs from no coat")
    }

    @Test(.enabled(if: gpu)) func sheenColorTextureChangesTheOutput() throws {
        func edit(_ m: inout PBRMaterial) { m.sheenColorFactor = SIMD3(1, 1, 1); m.sheenRoughnessFactor = 0.5 }
        let none = try layerImage({ $0.sheenColorFactor = .zero })
        let full = try layerImage(edit)
        let black = try layerImage({ edit(&$0); $0.sheenColorTexture = TextureInfo(texture: 0) },
                                   textures: [PBRKit.pixel(0, 0, 0)])
        #expect(PBRKit.meanDifference(none, full) > 1, "sheen has no effect")
        #expect(PBRKit.meanDifference(black, full) > 1, "black sheen texture does not remove the sheen")
        #expect(PBRKit.meanDifference(black, none) < 0.5, "black sheen texture differs from no sheen")
    }

    @Test(.enabled(if: gpu)) func specularTextureChangesTheOutput() throws {
        let full = try layerImage({ $0.specularFactor = 1 })
        let off = try layerImage({ $0.specularFactor = 0 })
        let zero = try layerImage({ $0.specularFactor = 1; $0.specularTexture = TextureInfo(texture: 0) },
                                  textures: [PBRKit.pixel(255, 255, 255, 0)])
        #expect(PBRKit.meanDifference(off, full) > 1, "specular has no effect")
        #expect(PBRKit.meanDifference(zero, full) > 1, "texture A = 0 does not remove the specular")
        #expect(PBRKit.meanDifference(zero, off) < 0.5, "texture A = 0 differs from specular 0")
    }

    @Test(.enabled(if: gpu)) func specularColorTextureTintsTheHighlights() throws {
        let plain = try layerImage({ $0.specularFactor = 1 })
        let tinted = try layerImage({ $0.specularColorTexture = TextureInfo(texture: 0) },
                                    textures: [PBRKit.pixel(255, 0, 0)])
        #expect(PBRKit.meanDifference(plain, tinted) > 1)
    }

    // MARK: Environment rotation

    @Test(.enabled(if: gpu)) func rotatingTheEnvironmentChangesAMirrorSphere() throws {
        let env = try EnvironmentMap.bundled(.sunset, device: try #require(RenderDevice.shared))
        let mirror = PBRKit.sphere(PBRKit.material(metallic: 1, roughness: 0))
        var a = PBRKit.settings(), b = PBRKit.settings()
        a.environmentRotation = 0
        b.environmentRotation = .pi / 2
        let ia = try PBRKit.render(mirror, settings: a, environment: env)
        let ib = try PBRKit.render(mirror, settings: b, environment: env)
        var diff = 0
        for i in 0..<ia.bytes.count { diff += abs(Int(ia.bytes[i]) - Int(ib.bytes[i])) }
        #expect(Double(diff) / Double(ia.bytes.count) > 3, "mean byte difference \(Double(diff) / Double(ia.bytes.count))")
    }

    // MARK: Transmission

    @Test(.enabled(if: gpu)) func aTransmissiveQuadShowsTheEnvironmentBehindIt() throws {
        // Orange behind the quad (−Z), blue in front: a clear quad shows orange, a diffuse one the blue it faces.
        let env = try PBRKit.splitEnvironment(ahead: SIMD3(1, 0.4, 0.05), behind: SIMD3(0.05, 0.2, 1))
        var glass = PBRKit.material(metallic: 0, roughness: 0)
        glass.transmissionFactor = 1
        let diffuse = PBRKit.material(metallic: 0, roughness: 0.5)
        let g = try PBRKit.render(PBRKit.quad(glass), environment: env).px(64, 64)
        let d = try PBRKit.render(PBRKit.quad(diffuse), environment: env).px(64, 64)
        #expect(g.r > g.b + 60, "transmissive centre \(g)")
        #expect(d.b > d.r, "diffuse centre \(d)")
    }

    @Test(.enabled(if: gpu)) func volumeAbsorptionTintsTheTransmittedLight() throws {
        let env = try PBRKit.uniform(1)
        var glass = PBRKit.material(metallic: 0, roughness: 0)
        glass.transmissionFactor = 1
        glass.thicknessFactor = 1
        glass.attenuationColor = SIMD3(1, 0.2, 0.2)
        glass.attenuationDistance = 1
        let c = try PBRKit.render(PBRKit.quad(glass), environment: env).px(64, 64)
        #expect(c.r > c.g + 80 && c.r > c.b + 80, "red-tinted: \(c)")
    }

    // MARK: Layers

    @Test(.enabled(if: gpu)) func clearcoatAndSheenAddLightWithoutNaNs() throws {
        var m = PBRKit.material(base: SIMD4(0.5, 0.1, 0.1, 1), metallic: 0, roughness: 0.6)
        let plain = try PBRKit.render(PBRKit.sphere(m), size: 64, environment: PBRKit.uniform(0.5))
        m.clearcoatFactor = 1
        m.clearcoatRoughnessFactor = 0.05
        m.sheenColorFactor = SIMD3(0.8, 0.8, 0.8)
        m.sheenRoughnessFactor = 0.4
        let layered = try PBRKit.render(PBRKit.sphere(m), size: 64, environment: PBRKit.uniform(0.5))
        for y in stride(from: 8, to: 56, by: 4) {
            for x in stride(from: 8, to: 56, by: 4) where plain.px(x, y).a == 255 {
                let p = plain.px(x, y), l = layered.px(x, y)
                #expect(l.a == 255)
                #expect(l.grey > p.grey - 2 && l.grey < 255, "plain \(p), layered \(l)")
            }
        }
    }

    @Test(.enabled(if: gpu)) func blendAndMaskStillWork() throws {
        var blend = PBRKit.material(base: SIMD4(1, 0, 0, 0.5))
        blend.alphaMode = .blend
        let c = try PBRKit.render(PBRKit.quad(blend), settings: PBRKit.settings(background: .color(SIMD4(0, 0, 1, 1))))
            .px(64, 64)
        #expect(c.r > 100 && c.b > 100 && c.a == 255, "red over blue: \(c)")
    }
}

/// The live view and the offscreen renderer draw the same thing.
@MainActor @Suite struct PBRViewTests {
    @Test(.enabled(if: gpu)) func viewMatchesOffscreen() throws {
        let device = try #require(RenderDevice.shared)
        let env = try EnvironmentMap.bundled(.studio, device: device)
        let asset = PBRKit.sphere(PBRKit.material(base: SIMD4(0.8, 0.3, 0.1, 1), metallic: 0.3, roughness: 0.4))
        let model = try GPUModel(asset, device: device)
        let orbit = OrbitCamera(target: .zero, distance: 3.5, yaw: 0.4, pitch: 0.2, radius: 1)
        var settings = RenderSettings()
        settings.exposure = 0.3
        settings.environmentRotation = 0.7

        let view = Render3DView(device: device)
        view.model = model
        view.camera = orbit
        view.settings = settings
        view.environmentOverride = env
        let a = Bitmap(try view.renderForTesting(size: CGSize(width: 96, height: 96)))
        let b = Bitmap(try OffscreenRenderer(device: device).render(model, camera: orbit.camera, width: 96, height: 96,
                                                                    settings: settings, environment: env))
        for (x, y) in [(48, 48), (30, 40), (5, 5), (90, 90)] {
            let ca = a.px(x, y), cb = b.px(x, y)
            #expect(abs(ca.r - cb.r) <= 3 && abs(ca.g - cb.g) <= 3 && abs(ca.b - cb.b) <= 3 && abs(ca.a - cb.a) <= 3,
                    "(\(x), \(y)): view \(ca), offscreen \(cb)")
        }
    }
}
