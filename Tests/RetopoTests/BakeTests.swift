import Foundation
import simd
import Testing
@testable import Retopo

enum BakeFixture {
    /// Every face gets its own square cell of a grid (2-texel margin at `size`); a quad's corners are placed CCW in
    /// (u, 1 - v), i.e. positive area in the image-up convention. Triangles use the first three unit-square corners.
    static func cellLayout(_ m: PolyMesh, size: Int) -> UVLayout {
        let g = Int(Double(m.faceCount).squareRoot().rounded(.up))
        let margin = 2 / Float(size)
        var uvs = [Float](repeating: 0, count: m.faceVerts.count * 2)
        let corner: [(Float, Float)] = [(0, 0), (1, 0), (1, 1), (0, 1)]
        for f in 0..<m.faceCount {
            let cx = Float(f % g), cy = Float(f / g)
            for k in 0..<m.faceSize(f) {
                let (ux, uy) = corner[k % 4]
                let x = (cx + margin * Float(g) + (1 - 2 * margin * Float(g)) * ux) / Float(g)
                let yUp = (cy + margin * Float(g) + (1 - 2 * margin * Float(g)) * uy) / Float(g)
                let i = Int(m.faceStart[f]) + k
                uvs[i * 2] = x; uvs[i * 2 + 1] = 1 - yUp
            }
        }
        return UVLayout(uvs: uvs, chartOfFace: (0..<Int32(m.faceCount)).map { $0 }, chartCount: m.faceCount)
    }

    static func normalisedCube(_ n: Int) -> PolyMesh {
        var m = Fixture.quadCube(n)
        for v in 0..<m.vertexCount {
            let p = simd_normalize(m.position(v))
            m.positions[v * 3] = p.x; m.positions[v * 3 + 1] = p.y; m.positions[v * 3 + 2] = p.z
        }
        return m
    }

    /// Flat square [-1, 1]² in the xz plane at y = 0, normals +y, uvs over [0, 1]², CCW seen from +y.
    static func flatSource(texture: TextureImage?) -> BakeSource {
        var s = BakeSource(positions: [-1, 0, -1, -1, 0, 1, 1, 0, 1, 1, 0, -1],
                           normals: [0, 1, 0, 0, 1, 0, 0, 1, 0, 0, 1, 0],
                           uvs: [0, 0, 0, 1, 1, 1, 1, 0],
                           triangles: [0, 1, 2, 0, 2, 3])
        s.baseColor = texture
        return s
    }

    static func flatLow(lift: Float) -> PolyMesh {
        PolyMesh(positions: [-1, lift, -1, -1, lift, 1, 1, lift, 1, 1, lift, -1], faceStart: [0, 4], faceVerts: [0, 1, 2, 3])
    }

    /// planar uv (x, z) in [0, 1] for a unit sphere source
    static func sphereSource(rings: Int, segments: Int) -> BakeSource {
        let sp = Fixture.sphere(rings: rings, segments: segments)
        var uvs = [Float]()
        for v in 0..<sp.vertexCount { uvs += [sp.positions[v * 3] * 0.5 + 0.5, sp.positions[v * 3 + 2] * 0.5 + 0.5] }
        return BakeSource(positions: sp.positions, uvs: uvs, triangles: sp.triangulated())
    }

    static func gradient(_ w: Int, _ h: Int) -> TextureImage {
        var p = [UInt8]()
        for y in 0..<h { for x in 0..<w { p += [UInt8(x * 255 / (w - 1)), UInt8(y * 255 / (h - 1)), 128, 255] } }
        return TextureImage(width: w, height: h, channels: 4, pixels: p)
    }
}

@Suite("Bake")
struct BakeTests {
    @Test("prepare splits per chart, quad pairs, unit tangents")
    func prepareCube() {
        let m = Fixture.quadCube(4)
        var sides = BakeFixture.cellLayout(m, size: 256)   // charts by cube side (16 quads each): 6 · 25 vertices
        sides.chartOfFace = (0..<m.faceCount).map { Int32($0 / 16) }; sides.chartCount = 6
        #expect(Baker.prepare(m, layout: sides).positions.count / 3 == 6 * 25)
        let model = Baker.prepare(m, layout: BakeFixture.cellLayout(m, size: 256))   // every quad its own chart
        #expect(model.positions.count / 3 == m.faceVerts.count)
        #expect(model.quadPairs)
        #expect(model.triangles.count / 3 == m.faceCount * 2)
        var worst: Float = 0
        for v in 0..<(model.positions.count / 3) {
            let n = Baker.vec3(model.normals, v)
            let t = SIMD3<Float>(model.tangents[v * 4], model.tangents[v * 4 + 1], model.tangents[v * 4 + 2])
            let w = model.tangents[v * 4 + 3]
            worst = max(worst, abs(simd_length(t) - 1), abs(simd_length(n) - 1), abs((n * t).sum()))
            #expect(abs(w) == 1)
        }
        #expect(worst < 1e-3)
        // the cell layout has T = +u (image right) and up the image = +yUp: for a CCW face w must be +1 everywhere
        #expect((0..<(model.positions.count / 3)).allSatisfy { model.tangents[$0 * 4 + 3] == 1 })
    }

    @Test("hardAngle splits normals per face on a cube, nil stays smooth and unchanged")
    func hardNormals() {
        let m = Fixture.quadCube(1)   // 8 vertices, 6 quads
        var one = BakeFixture.cellLayout(m, size: 256)
        one.chartOfFace = [Int32](repeating: 0, count: m.faceCount); one.chartCount = 1   // one chart: no chart splits
        let hard = Baker.prepare(m, layout: one, hardAngle: 30)
        #expect(hard.positions.count / 3 == 24)
        var worst: Float = 0
        for t in 0..<(hard.triangles.count / 3) {
            let p = (0..<3).map { Baker.vec3(hard.positions, Int(hard.triangles[t * 3 + $0])) }
            let fn = simd_normalize(simd_cross(p[1] - p[0], p[2] - p[0]))
            for k in 0..<3 { worst = max(worst, simd_length(Baker.vec3(hard.normals, Int(hard.triangles[t * 3 + k])) - fn)) }
        }
        #expect(worst < 1e-4)
        let soft = Baker.prepare(m, layout: one)
        #expect(soft.positions.count / 3 == 8)
        var dev: Float = 0
        for v in 0..<8 {
            let n = Baker.vec3(soft.normals, v), p = Baker.vec3(soft.positions, v)
            dev = max(dev, simd_length(n - simd_normalize(p)))
        }
        #expect(dev < 1e-3)
        let again = Baker.prepare(m, layout: one, hardAngle: nil)
        #expect(again.positions == soft.positions && again.normals == soft.normals && again.tangents == soft.tangents
                && again.triangles == soft.triangles && again.uvs == soft.uvs)
        // a flat grid has no edge over the angle: hardAngle changes nothing
        let g = BakeFixture.flatLow(lift: 0)
        let gl = BakeFixture.cellLayout(g, size: 64)
        #expect(Baker.prepare(g, layout: gl, hardAngle: 30).normals == Baker.prepare(g, layout: gl).normals)
    }

    @Test("prepare fans non-quad faces")
    func prepareTriangles() {
        let m = Fixture.sphere(rings: 4, segments: 6)
        let model = Baker.prepare(m, layout: BakeFixture.cellLayout(m, size: 256))
        #expect(!model.quadPairs)
        #expect(model.triangles.count == m.faceVerts.count)
    }

    @Test("colour bake matches the bilinear source sample")
    func colourBake() {
        let tex = BakeFixture.gradient(64, 64)
        let low = BakeFixture.flatLow(lift: 0.01)
        var opt = BakeOptions(); opt.size = 128; opt.useGPU = false
        let (model, rep) = Baker.bake(low, layout: BakeFixture.cellLayout(low, size: 128), source: BakeFixture.flatSource(texture: tex), options: opt)
        print("[info] colour bake: \(rep)")
        #expect(rep.coveredTexels > 10000)
        #expect(rep.rayHits == rep.coveredTexels)
        let layout = BakeFixture.cellLayout(low, size: 128)
        let (texTri, texBary) = Baker.rasterize(model, size: 128)
        let img = model.baseColor!
        var worst = 0
        var checked = 0
        for i in 0..<(128 * 128) where texTri[i] >= 0 {
            let (x, _, _) = Baker.lowPoint(model, texel: i, tri: Int(texTri[i]), bary: texBary)
            let e = ShadeInputs.sample(tex, x.x * 0.5 + 0.5, x.z * 0.5 + 0.5)
            for c in 0..<3 { worst = max(worst, abs(Int(img.pixels[i * 4 + c]) - Int(e[c].rounded()))) }
            checked += 1
        }
        _ = layout
        #expect(checked == rep.coveredTexels)
        #expect(worst <= 3, "worst colour error \(worst)")
    }

    /// the radial direction of the source hit of each covered texel, and the decoded baked normal
    @Test("normal bake on a coarse sphere")
    func normalBake() {
        let low = BakeFixture.normalisedCube(4)
        let S = 256
        let layout = BakeFixture.cellLayout(low, size: S)
        let src = BakeFixture.sphereSource(rings: 64, segments: 128)
        var opt = BakeOptions(); opt.size = S; opt.useGPU = false
        let (model, rep) = Baker.bake(low, layout: layout, source: src, options: opt)
        let (texTri, texBary) = Baker.rasterize(model, size: S)
        var covered = [Int32](), origins = [Float](), dirs = [Float]()
        for i in 0..<(S * S) where texTri[i] >= 0 {
            covered.append(Int32(i))
            let (x, n, _) = Baker.lowPoint(model, texel: i, tri: Int(texTri[i]), bary: texBary)
            let cage = 0.02 * simd_length(SIMD3<Float>(2, 2, 2))
            let o = x + n * cage
            origins += [o.x, o.y, o.z]; dirs += [-n.x, -n.y, -n.z]
        }
        let cage = 0.02 * simd_length(SIMD3<Float>(2, 2, 2))
        let idx = SurfaceIndex(positions: src.positions, triangles: src.triangles)
        let hits = idx.rayHits(origins: origins, directions: dirs, tMax: 2 * cage, center: cage, eps: 2 * cage * 1e-5)
        let nm = model.normalMap!
        var sum: Double = 0, count = 0
        for (k, i) in covered.enumerated() where hits.triangles[k] >= 0 {
            let t = Int(hits.triangles[k])
            let b1 = hits.bary[k * 2], b2 = hits.bary[k * 2 + 1]
            let h = Baker.vec3(src.positions, Int(src.triangles[t * 3])) * (1 - b1 - b2)
                + Baker.vec3(src.positions, Int(src.triangles[t * 3 + 1])) * b1
                + Baker.vec3(src.positions, Int(src.triangles[t * 3 + 2])) * b2
            let radial = simd_normalize(h)
            // decode with the Render3D rule
            let (_, ng0, w) = Baker.lowPoint(model, texel: Int(i), tri: Int(texTri[Int(i)]), bary: texBary)
            let j = [0, 1, 2].map { Int(model.triangles[Int(texTri[Int(i)]) * 3 + $0]) }
            var T4 = SIMD4<Float>.zero
            for c in 0..<3 {
                T4 += SIMD4(model.tangents[j[c] * 4], model.tangents[j[c] * 4 + 1], model.tangents[j[c] * 4 + 2], model.tangents[j[c] * 4 + 3]) * w[c]
            }
            let T3 = SIMD3<Float>(T4.x, T4.y, T4.z)
            let tl = simd_normalize(T3 - ng0 * (ng0 * T3).sum())
            let b = simd_cross(ng0, tl) * (T4.w >= 0 ? 1 : -1)
            let x = 2 * Float(nm.pixels[Int(i) * 3]) / 255 - 1, y = 2 * Float(nm.pixels[Int(i) * 3 + 1]) / 255 - 1
            let z = 2 * Float(nm.pixels[Int(i) * 3 + 2]) / 255 - 1
            let d = simd_normalize(tl * x + b * y + ng0 * z)
            sum += Double(acos(min(1, max(-1, (d * radial).sum())))) * 180 / .pi
            count += 1
        }
        let mean = sum / Double(max(count, 1))
        print("[info] normal bake: mean angle \(mean)°, hits \(rep.rayHits)/\(rep.coveredTexels), fallbacks \(rep.fallbacks)")
        #expect(mean < 4)
        #expect(Double(rep.rayHits) > 0.95 * Double(rep.coveredTexels))
    }

    @Test("metallic and roughness from factors only")
    func factorsOnly() {
        let low = BakeFixture.flatLow(lift: 0.01)
        var src = BakeFixture.flatSource(texture: nil)
        src.metallicFactor = 0.5; src.roughnessFactor = 0.25
        var opt = BakeOptions(); opt.size = 64; opt.useGPU = false
        let (model, _) = Baker.bake(low, layout: BakeFixture.cellLayout(low, size: 64), source: src, options: opt)
        let mr = model.metallicRoughness!
        let g = UInt8((0.25 * 255).rounded()), b = UInt8((0.5 * 255).rounded())
        var ok = true
        for i in 0..<(64 * 64) where !(mr.pixels[i * 3] == 255 && mr.pixels[i * 3 + 1] == g && mr.pixels[i * 3 + 2] == b) { ok = false }
        #expect(ok)
        // flat source facing the same way: the normal map is flat
        let nm = model.normalMap!
        var worst = 0
        for i in 0..<(64 * 64) {
            worst = max(worst, abs(Int(nm.pixels[i * 3]) - 128), abs(Int(nm.pixels[i * 3 + 1]) - 128), abs(Int(nm.pixels[i * 3 + 2]) - 255))
        }
        #expect(worst <= 1)
    }

    @Test("GPU and CPU rays agree")
    func gpuVsCPU() throws {
        guard BakeGPU.available else { print("[info] no Metal ray tracing, skipped"); return }
        let src = BakeFixture.sphereSource(rings: 64, segments: 128)
        let probe = Fixture.sphere(rings: 24, segments: 48)
        var origins = [Float](), dirs = [Float]()
        for v in 0..<probe.vertexCount {
            let n = simd_normalize(probe.position(v) + SIMD3(0.013, 0.007, -0.011))
            let o = n * 1.04
            origins += [o.x, o.y, o.z]; dirs += [-n.x, -n.y, -n.z]
        }
        let cage: Float = 0.07
        let idx = SurfaceIndex(positions: src.positions, triangles: src.triangles)
        let cpu = idx.rayHits(origins: origins, directions: dirs, tMax: 2 * cage, center: cage, eps: 2 * cage * 1e-5)
        let gpu = try #require(BakeGPU.trace(positions: src.positions, triangles: src.triangles, origins: origins,
                                             directions: dirs, center: cage, tMax: 2 * cage, eps: 2 * cage * 1e-5))
        var same = 0
        for k in 0..<cpu.triangles.count where cpu.triangles[k] == gpu.triangles[k] { same += 1 }
        let frac = Double(same) / Double(cpu.triangles.count)
        print("[info] gpu vs cpu rays: \(same)/\(cpu.triangles.count) same triangle")
        #expect(frac >= 0.995)

        // whole bake
        let low = BakeFixture.normalisedCube(4)
        var tex = BakeSource(positions: [], triangles: [])
        tex = src; tex.baseColor = BakeFixture.gradient(64, 64)
        var o = BakeOptions(); o.size = 128
        let layout = BakeFixture.cellLayout(low, size: 128)
        o.useGPU = true
        let (mg, rg) = Baker.bake(low, layout: layout, source: tex, options: o)
        o.useGPU = false
        let (mc, rc) = Baker.bake(low, layout: layout, source: tex, options: o)
        #expect(rg.gpu && !rc.gpu)
        #expect(rg.coveredTexels == rc.coveredTexels)
        var within = 0
        for i in 0..<(128 * 128 * 4) where abs(Int(mg.baseColor!.pixels[i]) - Int(mc.baseColor!.pixels[i])) <= 2 { within += 1 }
        print("[info] gpu vs cpu bake: \(Double(within) / Double(128 * 128 * 4)) within ±2, hits \(rg.rayHits) vs \(rc.rayHits)")
        #expect(Double(within) >= 0.995 * Double(128 * 128 * 4))
    }

    @Test("padding leaves no unset texel")
    func padding() {
        let low = BakeFixture.normalisedCube(2)
        let src = BakeFixture.sphereSource(rings: 32, segments: 64)
        var opt = BakeOptions(); opt.size = 128; opt.useGPU = false
        var s = src; s.baseColor = BakeFixture.gradient(32, 32)
        let (model, rep) = Baker.bake(low, layout: BakeFixture.cellLayout(low, size: 128), source: s, options: opt)
        #expect(rep.coveredTexels < 128 * 128)
        let b = model.baseColor!.pixels, m = model.metallicRoughness!.pixels, n = model.normalMap!.pixels
        var unset = 0
        for i in 0..<(128 * 128) where b[i * 4 + 3] == 0 || m[i * 3] == 0 || n[i * 3 + 2] == 0 { unset += 1 }
        #expect(unset == 0)
    }

    @Test("MSL struct sizes")
    func structSizes() {
        #expect(MemoryLayout<BakeRayParams>.size == 16)
        #expect(MemoryLayout<BakeRayParams>.stride == 16)
        #expect(MemoryLayout<BakeRayParams>.alignment == 4)
    }

    @Test("timing on a 40k triangle source")
    func timing() {
        let src = BakeFixture.sphereSource(rings: 100, segments: 200)   // Release numbers come from the bench (--bake)
        var s = src; s.baseColor = BakeFixture.gradient(256, 256)
        let low = BakeFixture.normalisedCube(12)
        var opt = BakeOptions(); opt.size = 512
        let (model, rep) = Baker.bake(low, layout: BakeFixture.cellLayout(low, size: 1024), source: s, options: opt)
        print("[perf] bake \(src.triangles.count / 3) source triangles, \(low.faceCount) quads: \(rep)")
        #expect(model.baseColor?.width == 512)
        #expect(rep.seconds < 60)
        #expect(rep.rayHits + rep.fallbacks == rep.coveredTexels)
    }
}
