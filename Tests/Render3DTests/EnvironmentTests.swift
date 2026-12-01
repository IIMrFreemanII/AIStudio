import Foundation
import Metal
import Testing
import simd
@testable import Render3D

/// HDR decoding, the baked IBL environments and the split-sum table.
struct EnvironmentTests {
    private static let gpu = RenderDevice.shared != nil

    // MARK: Helpers

    private static func header(width: Int, height: Int) -> Data {
        Data("#?RADIANCE\nFORMAT=32-bit_rle_rgbe\n\n-Y \(height) +X \(width)\n".utf8)
    }

    /// The decoder's formula for one RGBE pixel, as Float.
    private static func rgbe(_ c: UInt8, _ e: UInt8) -> Float {
        e == 0 ? 0 : (Float(c) + 0.5) * Float(sign: .plus, exponent: Int(e) - 136, significand: 1)
    }

    /// Evaluates the 9 SH coefficients at a normal (the contract's order and constants).
    private static func evalSH(_ sh: [SIMD4<Float>], _ n: SIMD3<Float>) -> SIMD3<Float> {
        let (x, y, z) = (n.x, n.y, n.z)
        let basis: [Float] = [0.282095, 0.488603 * y, 0.488603 * z, 0.488603 * x, 1.092548 * x * y, 1.092548 * y * z,
                              0.315392 * (3 * z * z - 1), 1.092548 * x * z, 0.546274 * (x * x - y * y)]
        var r = SIMD3<Float>.zero
        for i in 0..<9 { r += SIMD3(sh[i].x, sh[i].y, sh[i].z) * basis[i] }
        return r
    }

    private static let directions: [SIMD3<Float>] = [SIMD3(1, 0, 0), SIMD3(-1, 0, 0), SIMD3(0, 1, 0), SIMD3(0, -1, 0),
                                                     SIMD3(0, 0, 1), SIMD3(0, 0, -1)]

    private static let sampleSource = """
        #include <metal_stdlib>
        using namespace metal;
        kernel void sampleCube(texturecube<float> t [[texture(0)]], const device float4 *dirs [[buffer(0)]],
                               device float4 *out [[buffer(1)]], constant float &lod [[buffer(2)]],
                               uint i [[thread_position_in_grid]]) {
            constexpr sampler s(filter::linear, mip_filter::linear);
            out[i] = t.sample(s, dirs[i].xyz, level(lod));
        }
        """

    /// Samples a cube with the hardware sampler (what the PBR shader does) at `level`, once per direction.
    private static func sampleCube(_ cube: any MTLTexture, _ dirs: [SIMD3<Float>], level: Float) throws
        -> [SIMD3<Float>] {
        let device = RenderDevice.shared!.device
        let library = try device.makeLibrary(source: sampleSource, options: nil)
        let pipeline = try device.makeComputePipelineState(function: library.makeFunction(name: "sampleCube")!)
        let input = dirs.map { SIMD4($0, 0) }
        let inBuf = device.makeBuffer(bytes: input, length: input.count * 16, options: .storageModeShared)!
        let outBuf = device.makeBuffer(length: input.count * 16, options: .storageModeShared)!
        var lod = level
        let queue = device.makeCommandQueue()!
        let cb = queue.makeCommandBuffer()!
        let enc = cb.makeComputeCommandEncoder()!
        enc.setComputePipelineState(pipeline)
        enc.setTexture(cube, index: 0)
        enc.setBuffer(inBuf, offset: 0, index: 0)
        enc.setBuffer(outBuf, offset: 0, index: 1)
        enc.setBytes(&lod, length: 4, index: 2)
        enc.dispatchThreads(MTLSize(width: dirs.count, height: 1, depth: 1),
                            threadsPerThreadgroup: MTLSize(width: 1, height: 1, depth: 1))
        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        let out = outBuf.contents().bindMemory(to: SIMD4<Float>.self, capacity: dirs.count)
        return (0..<dirs.count).map { SIMD3(out[$0].x, out[$0].y, out[$0].z) }
    }

    /// Bilinear lookup of an equirect (u wraps, v clamps) at a world direction, using the contract's mapping.
    private static func sampleEquirect(_ image: HDRImage, _ d: SIMD3<Float>) -> SIMD3<Float> {
        let u = 0.5 + atan2(d.x, -d.z) / (2 * .pi)
        let v = acos(max(-1, min(1, d.y))) / .pi
        let fx = u * Float(image.width) - 0.5, fy = v * Float(image.height) - 0.5
        let x0 = Int(floor(fx)), y0 = Int(floor(fy))
        let tx = fx - Float(x0), ty = fy - Float(y0)
        func px(_ x: Int, _ y: Int) -> SIMD3<Float> {
            let xx = ((x % image.width) + image.width) % image.width
            let yy = max(0, min(image.height - 1, y))
            let o = (yy * image.width + xx) * 4
            return SIMD3(Float(image.pixels[o]), Float(image.pixels[o + 1]), Float(image.pixels[o + 2]))
        }
        let top = px(x0, y0) * (1 - tx) + px(x0 + 1, y0) * tx
        let bottom = px(x0, y0 + 1) * (1 - tx) + px(x0 + 1, y0 + 1) * tx
        return top * (1 - ty) + bottom * ty
    }

    /// An equirect whose colour is a smooth function of the direction: (d + 1) / 2.
    private static func gradientImage(width: Int = 256, height: Int = 128) -> HDRImage {
        var pixels = [Float16](repeating: 1, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let phi = ((Float(x) + 0.5) / Float(width) - 0.5) * 2 * .pi
                let theta = (Float(y) + 0.5) / Float(height) * .pi
                let d = SIMD3(sin(theta) * sin(phi), cos(theta), -sin(theta) * cos(phi))
                let o = (y * width + x) * 4
                pixels[o] = Float16(d.x * 0.5 + 0.5)
                pixels[o + 1] = Float16(d.y * 0.5 + 0.5)
                pixels[o + 2] = Float16(d.z * 0.5 + 0.5)
            }
        }
        return HDRImage(width: width, height: height, pixels: pixels)
    }

    private static func ms(_ block: () throws -> Void) rethrows -> Double {
        let t = DispatchTime.now().uptimeNanoseconds
        try block()
        return Double(DispatchTime.now().uptimeNanoseconds - t) / 1e6
    }

    // MARK: Layout

    @Test func bakeParamsHaveFixedSizes() {
        #expect(MemoryLayout<BakeParams>.size == 32 && MemoryLayout<BakeParams>.stride == 32)
        #expect(MemoryLayout<BakeParams>.offset(of: \.sourceTexelSolidAngle) == 16)
        #expect(MemoryLayout<BRDFParams>.size == 16 && MemoryLayout<BRDFParams>.stride == 16)
    }

    // MARK: Decoder

    @Test func decodesRunLengthScanlines() throws {
        // 8 x 2: scanline 0 is run-length coded, scanline 1 is another RLE line with literal runs only.
        var data = Self.header(width: 8, height: 2)
        data.append(contentsOf: [2, 2, 0, 8])
        data.append(contentsOf: [128 + 8, 127])                          // R: run of 8 × 127
        data.append(contentsOf: [8, 0, 1, 2, 3, 4, 5, 6, 7])               // G: literal 0...7
        data.append(contentsOf: [128 + 4, 10, 4, 20, 21, 22, 23])          // B: run of 4 × 10, literal 4
        data.append(contentsOf: [128 + 8, 129])                            // E: run of 8 × 129
        data.append(contentsOf: [2, 2, 0, 8])
        data.append(contentsOf: [8, 1, 2, 3, 4, 5, 6, 7, 8])
        data.append(contentsOf: [8, 0, 0, 0, 0, 0, 0, 0, 0])
        data.append(contentsOf: [8, 9, 9, 9, 9, 9, 9, 9, 9])
        data.append(contentsOf: [128 + 8, 0])                              // E = 0: black
        let image = try HDRDecoder.decode(data)
        #expect(image.width == 8 && image.height == 2 && image.pixels.count == 8 * 2 * 4)
        for x in 0..<8 {
            #expect(abs(Float(image.pixels[x * 4]) - Self.rgbe(127, 129)) < 1e-3)
            #expect(abs(Float(image.pixels[x * 4 + 1]) - Self.rgbe(UInt8(x), 129)) < 1e-3)
            let b: UInt8 = x < 4 ? 10 : UInt8(16 + x)
            #expect(abs(Float(image.pixels[x * 4 + 2]) - Self.rgbe(b, 129)) < 1e-3)
            #expect(image.pixels[x * 4 + 3] == 1)
            let row1 = (8 + x) * 4
            #expect(image.pixels[row1] == 0 && image.pixels[row1 + 1] == 0 && image.pixels[row1 + 2] == 0)
        }
    }

    @Test func decodesFlatScanlines() throws {
        var data = Self.header(width: 3, height: 1)
        data.append(contentsOf: [255, 128, 0, 129, 64, 64, 64, 128, 1, 2, 3, 0])
        let image = try HDRDecoder.decode(data)
        #expect(image.width == 3 && image.height == 1)
        #expect(abs(Float(image.pixels[0]) - Self.rgbe(255, 129)) < 1e-2)
        #expect(abs(Float(image.pixels[1]) - Self.rgbe(128, 129)) < 1e-2)
        #expect(abs(Float(image.pixels[2]) - Self.rgbe(0, 129)) < 1e-3)
        #expect(abs(Float(image.pixels[4]) - Self.rgbe(64, 128)) < 1e-3)
        #expect(image.pixels[8] == 0 && image.pixels[9] == 0 && image.pixels[10] == 0 && image.pixels[11] == 1)
    }

    @Test func rejectsBadFiles() {
        #expect(throws: Render3DError.self) { try HDRDecoder.decode(Data("P6\n1 1\n255\n".utf8)) }
        #expect(throws: Render3DError.self) {
            try HDRDecoder.decode(Data("#?RADIANCE\nFORMAT=32-bit_rle_rgbe\n\n+Y 1 +X 1\n".utf8) + Data([0, 0, 0, 0]))
        }
        #expect(throws: Render3DError.self) {
            try HDRDecoder.decode(Data("#?RADIANCE\nFORMAT=32-bit_rle_xyze\n\n-Y 1 +X 1\n".utf8) + Data([0, 0, 0, 0]))
        }
        // Truncated pixel data.
        #expect(throws: Render3DError.self) { try HDRDecoder.decode(Self.header(width: 4, height: 2) + Data([1, 2, 3])) }
        #expect(throws: Render3DError.self) { try HDRDecoder.decode(Data()) }
    }

    @Test func decodesABundledFile() throws {
        let url = try #require(BundledEnvironment.studio.url)
        let image = try HDRDecoder.decode(Data(contentsOf: url))
        #expect(image.width == 2048 && image.height == 1024)
        #expect(image.pixels.count == 2048 * 1024 * 4)
        var bad = 0
        var maxValue: Float = 0
        for p in image.pixels {
            let f = Float(p)
            if !f.isFinite || f < 0 { bad += 1 }
            maxValue = max(maxValue, f)
        }
        #expect(bad == 0)
        #expect(maxValue > 0)
    }

    // MARK: Environments

    @Test(.enabled(if: gpu)) func uniformEnvironmentIsUniform() throws {
        let radiance = SIMD3<Float>(0.5, 0.25, 2)
        let env = try EnvironmentMap.uniform(radiance, device: RenderDevice.shared!)
        #expect(env.specularMipCount == 4)   // 64, 32, 16, 8
        #expect(env.specular.textureType == .typeCube && env.specular.width == 64)
        for m in 0..<env.specularMipCount {
            for (d, got) in zip(Self.directions, try Self.sampleCube(env.specular, Self.directions, level: Float(m))) {
                let err = simd_length(got - radiance) / simd_length(radiance)
                #expect(err < 0.02, "mip \(m) direction \(d): \(got)")
            }
        }
        #expect(env.irradianceSH.count == 9)
        for d in Self.directions + [simd_normalize(SIMD3<Float>(1, 2, -3))] {
            let diffuse = Self.evalSH(env.irradianceSH, d)   // albedo 1
            #expect(simd_length(diffuse - radiance) / simd_length(radiance) < 0.02, "normal \(d): \(diffuse)")
        }
    }

    @Test(.enabled(if: gpu)) func upperHemisphereLightIsBrighterAbove() throws {
        let w = 256, h = 128
        var pixels = [Float16](repeating: 1, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let v: Float16 = y < h / 2 ? 4 : 0.01
                let o = (y * w + x) * 4
                pixels[o] = v; pixels[o + 1] = v; pixels[o + 2] = v
            }
        }
        let env = try EnvironmentMap(image: HDRImage(width: w, height: h, pixels: pixels), name: "hemisphere",
                                     device: RenderDevice.shared!)
        let up = Self.evalSH(env.irradianceSH, SIMD3(0, 1, 0)), down = Self.evalSH(env.irradianceSH, SIMD3(0, -1, 0))
        #expect(up.x > down.x * 4, "SH up \(up) down \(down)")
        #expect(abs(up.x - 4) < 0.3)   // irradiance/π of a uniform hemisphere of 4 is 4 (cosine-weighted)
        let mip0 = try Self.sampleCube(env.specular, [SIMD3(0, 1, 0), SIMD3(0, -1, 0)], level: 0)
        #expect(mip0[0].x > mip0[1].x * 10)
        let blurry = try Self.sampleCube(env.specular, [SIMD3(0, 1, 0), SIMD3(0, -1, 0)],
                                         level: Float(env.specularMipCount - 1))
        #expect(blurry[0].x > blurry[1].x)
    }

    @Test(.enabled(if: gpu)) func cubeMatchesTheEquirect() throws {
        let image = Self.gradientImage()
        let env = try EnvironmentMap(image: image, name: "gradient", device: RenderDevice.shared!)
        #expect(env.specular.width == 64)
        let dirs: [SIMD3<Float>] = [SIMD3(1, 0, 0), SIMD3(0, 0, -1), SIMD3(0, 1, 0), SIMD3(-1, 0, 0), SIMD3(0, 0, 1),
                                    SIMD3(0, -1, 0), simd_normalize(SIMD3(1, 1, 1)),
                                    simd_normalize(SIMD3(-0.3, 0.2, 0.9)), simd_normalize(SIMD3(0.7, -0.4, -0.5))]
        let got = try Self.sampleCube(env.specular, dirs, level: 0)
        for (d, c) in zip(dirs, got) {
            let expected = Self.sampleEquirect(image, d)
            #expect(simd_length(c - expected) < 0.03, "direction \(d): cube \(c) equirect \(expected)")
            // And the analytic value (d + 1) / 2 the image was built from.
            #expect(simd_length(c - (d * 0.5 + 0.5)) < 0.04, "direction \(d): cube \(c)")
        }
    }

    @Test(.enabled(if: gpu)) func bundledEnvironmentsLoadAndAreCached() throws {
        let device = RenderDevice.shared!
        for env in BundledEnvironment.allCases {
            let map = try EnvironmentMap.bundled(env, device: device)
            #expect(map.specular.width == 512 && map.specularMipCount == 7)
            #expect(map.irradianceSH.allSatisfy { $0.x.isFinite && $0.y.isFinite && $0.z.isFinite })
            #expect(map.irradianceSH[0].x > 0)
            let level0 = try Self.sampleCube(map.specular, [SIMD3(0, 0, -1)], level: 0)[0]
            #expect(level0.x.isFinite && level0.x >= 0)
            #expect(try EnvironmentMap.bundled(env, device: device) === map)
        }
    }

    // MARK: LUT

    @Test(.enabled(if: gpu)) func brdfTableIsPlausible() throws {
        let tables = try BRDFTables.shared(RenderDevice.shared!)
        let lut = tables.lut
        #expect(lut.width == 128 && lut.height == 128 && lut.pixelFormat == .rgba16Float)
        var texels = [Float16](repeating: 0, count: 128 * 128 * 4)
        lut.getBytes(&texels, bytesPerRow: 128 * 8, from: MTLRegionMake2D(0, 0, 128, 128), mipmapLevel: 0)
        func at(_ x: Int, _ y: Int) -> SIMD4<Float> {
            let o = (y * 128 + x) * 4
            return SIMD4(Float(texels[o]), Float(texels[o + 1]), Float(texels[o + 2]), Float(texels[o + 3]))
        }
        let smooth = at(127, 0)   // N·V ≈ 1, roughness ≈ 0
        #expect(abs(smooth.x + smooth.y - 1) < 0.05, "A+B \(smooth.x + smooth.y)")
        let rough = at(63, 127)    // N·V ≈ 0.5, roughness ≈ 1
        #expect(rough.x + rough.y > 0.4 && rough.x + rough.y < 0.9, "A+B \(rough.x + rough.y)")
        var bad = 0
        var sheenMax: Float = 0
        for i in 0..<128 * 128 {
            for c in 0..<3 {
                let f = Float(texels[i * 4 + c])
                if !f.isFinite || f < 0 || f > 1 { bad += 1 }
            }
            sheenMax = max(sheenMax, Float(texels[i * 4 + 2]))
            if texels[i * 4 + 3] != 1 { bad += 1 }
        }
        #expect(bad == 0)
        #expect(sheenMax > 0.05, "sheen albedo max \(sheenMax)")
        #expect(try BRDFTables.shared(RenderDevice.shared!) === tables)
    }

    // MARK: Timing

    @Test(.enabled(if: gpu)) func timings() throws {
        let device = RenderDevice.shared!
        let url = try #require(BundledEnvironment.outdoor.url)
        let data = try Data(contentsOf: url)
        var image = HDRImage(width: 0, height: 0, pixels: [])
        let decode = try Self.ms { image = try HDRDecoder.decode(data) }
        print("[perf] HDR decode 2048x1024: \(String(format: "%.1f", decode)) ms")
        #expect(decode < 1500)

        _ = try EnvironmentMap.uniform(SIMD3(1, 1, 1), device: device)   // builds the pipelines
        var bakes = [Double]()
        for _ in 0..<3 { bakes.append(try Self.ms { _ = try EnvironmentMap(image: image, name: "t", device: device) }) }
        let best = bakes.min()!
        print("[perf] environment bake (SH + 512 cube, 7 mips, 256 samples): "
              + bakes.map { String(format: "%.1f", $0) }.joined(separator: ", ") + " ms")
        #expect(best < 1500)

        let sh = Self.ms { _ = EnvironmentMap.projectIrradiance(image) }
        print("[perf] irradiance SH (CPU, 256x128): \(String(format: "%.1f", sh)) ms")

        let lut = try Self.ms { _ = try BRDFTables.bake(device) }
        print("[perf] BRDF LUT 128x128, 1024 samples (with pipeline build): \(String(format: "%.1f", lut)) ms")
        #expect(lut < 500)
    }
}
