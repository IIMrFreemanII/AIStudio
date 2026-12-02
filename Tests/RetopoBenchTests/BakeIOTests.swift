import Foundation
import Render3D
import Retopo
import RetopoIO
import Testing
import simd
@testable import RetopoBench

@Suite struct BakeIOTests {
    static func pattern(_ w: Int, _ h: Int, _ ch: Int, seed: Int) -> TextureImage {
        var p = [UInt8]()
        for y in 0..<h { for x in 0..<w { for c in 0..<ch { p.append(UInt8((x * 17 + y * 31 + c * 57 + seed * 101) % 256)) } } }
        return TextureImage(width: w, height: h, channels: ch, pixels: p)
    }

    /// A quad cube: 6 faces, 24 split vertices, 12 quad-pair triangles.
    static func model(textured: Bool = true) -> BakedModel {
        var m = BakedModel(quadPairs: true)
        let axes: [(SIMD3<Float>, SIMD3<Float>, SIMD3<Float>)] = [
            (SIMD3(1, 0, 0), SIMD3(0, 1, 0), SIMD3(0, 0, 1)), (SIMD3(-1, 0, 0), SIMD3(0, 0, 1), SIMD3(0, 1, 0)),
            (SIMD3(0, 1, 0), SIMD3(0, 0, 1), SIMD3(1, 0, 0)), (SIMD3(0, -1, 0), SIMD3(1, 0, 0), SIMD3(0, 0, 1)),
            (SIMD3(0, 0, 1), SIMD3(1, 0, 0), SIMD3(0, 1, 0)), (SIMD3(0, 0, -1), SIMD3(0, 1, 0), SIMD3(1, 0, 0)),
        ]
        for (f, (n, u, v)) in axes.enumerated() {
            let base = Int32(m.positions.count / 3)
            // corners counter-clockwise seen from outside: n × u = v when (n, u, v) is right-handed, so use u, v order
            let corners: [(Float, Float)] = [(-1, -1), (1, -1), (1, 1), (-1, 1)]
            let right = simd_dot(simd_cross(u, v), n) > 0
            for (k, (a, b)) in corners.enumerated() {
                let p = n + u * a + v * b
                m.positions += [p.x, p.y, p.z]; m.normals += [n.x, n.y, n.z]
                m.tangents += [u.x, u.y, u.z, right ? 1 : -1]
                if textured {
                    let col = Float(f % 3) / 3, row = Float(f / 3) / 2
                    m.uvs += [col + (a + 1) / 2 / 3 * 0.9 + 0.01 * Float(k), row + (1 - (b + 1) / 2) / 2 * 0.9]
                }
            }
            m.triangles += [base, base + 1, base + 2, base, base + 2, base + 3]
        }
        if textured {
            m.baseColor = pattern(16, 16, 4, seed: 1)
            m.metallicRoughness = pattern(16, 16, 3, seed: 2)
            m.normalMap = pattern(16, 16, 3, seed: 3)
        }
        return m
    }

    /// Triangles as sets of corner positions (rotation and index order don't matter).
    static func triangleKeys(positions: [Float], triangles: [Int32]) -> [[SIMD3<Float>]] {
        stride(from: 0, to: triangles.count, by: 3).map { t in
            let pts = (0..<3).map { k -> SIMD3<Float> in
                let i = Int(triangles[t + k]) * 3
                return SIMD3(positions[i], positions[i + 1], positions[i + 2])
            }
            // canonical rotation: start at the lexicographically smallest corner
            let s = (0..<3).min { a, b in
                let p = pts[a], q = pts[b]
                return (p.x, p.y, p.z) < (q.x, q.y, q.z)
            }!
            return [pts[s], pts[(s + 1) % 3], pts[(s + 2) % 3]]
        }.sorted { ($0[0].x, $0[0].y, $0[0].z, $0[1].x, $0[1].y, $0[1].z) < ($1[0].x, $1[0].y, $1[0].z, $1[1].x, $1[1].y, $1[1].z) }
    }

    func tempURL(_ name: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("bakeio-\(UUID().uuidString)-\(name)")
    }

    @Test func pngRoundTrip() throws {
        for ch in [1, 3, 4] {
            let img = Self.pattern(13, 7, ch, seed: ch)
            let data = try #require(PNGCodec.encode(img))
            let back = try #require(PNGCodec.decode(data, channels: ch))
            #expect(back == img)
        }
        // channel conversion
        let rgb = Self.pattern(4, 4, 3, seed: 9)
        let rgbPNG = try #require(PNGCodec.encode(rgb))
        let rgba = try #require(PNGCodec.decode(rgbPNG, channels: 4))
        #expect(rgba.channels == 4 && rgba.pixels.enumerated().allSatisfy { $0.offset % 4 != 3 || $0.element == 255 })
        #expect(PNGCodec.encode(TextureImage(width: 2, height: 2, channels: 2, pixels: [UInt8](repeating: 0, count: 8))) == nil)
    }

    @Test func glbRoundTripThroughRender3D() throws {
        let m = Self.model()
        let glb = try GLBWriter.data(m)
        let asset = try GLTFLoader.load(glb: glb)
        #expect(asset.vertexCount == 24)
        #expect(asset.primitives.count == 1)
        let prim = asset.primitiveCopy(0)
        #expect(asset.primitives[0].quadPairs)
        for i in 0..<24 {
            for c in 0..<3 {
                #expect(abs(prim.positions[i][c] - m.positions[i * 3 + c]) < 1e-6)
                #expect(abs(prim.normals![i][c] - m.normals[i * 3 + c]) < 1e-6)
            }
            for c in 0..<2 { #expect(abs(prim.uv0![i][c] - m.uvs[i * 2 + c]) < 1e-6) }
            for c in 0..<4 { #expect(abs(prim.tangents![i][c] - m.tangents[i * 4 + c]) < 1e-6) }
        }
        #expect(asset.materials.count == 1)
        let mat = asset.materials[0]
        let infos = [mat.baseColorTexture, mat.metallicRoughnessTexture, mat.normalTexture]
        let required = try infos.map { try #require($0) }
        let images = required.map { asset.images[asset.textures[$0.texture].image] }
        #expect(Set(required.map(\.texture)).count == 3)
        #expect(mat.metallicFactor == 1 && mat.roughnessFactor == 1)
        let expected: [(TextureImage, Int)] = [(m.baseColor!, 4), (m.metallicRoughness!, 3), (m.normalMap!, 3)]
        for (img, (want, ch)) in zip(images, expected) {
            #expect(img.mimeType == "image/png")
            #expect(PNGCodec.decode(img.data, channels: ch) == want)
        }
    }

    @Test func bakeSourceLoad() throws {
        let m = Self.model()
        let url = tempURL("cube.glb"); defer { try? FileManager.default.removeItem(at: url) }
        try GLBWriter.write(m, to: url)
        let s = try BakeSource.load(url)
        #expect(s.positions.count == m.positions.count)
        for (a, b) in zip(s.positions, m.positions) { #expect(abs(a - b) < 1e-6) }
        for (a, b) in zip(s.uvs, m.uvs) { #expect(abs(a - b) < 1e-6) }
        #expect(s.normals.count == m.normals.count && s.tangents.count == m.tangents.count)
        #expect(Self.triangleKeys(positions: s.positions, triangles: s.triangles)
                == Self.triangleKeys(positions: m.positions, triangles: m.triangles))
        #expect(s.baseColor == m.baseColor)
        #expect(s.metallicRoughness == m.metallicRoughness)
        #expect(s.normalMap == m.normalMap)
        #expect(s.metallicFactor == 1 && s.roughnessFactor == 1 && s.baseColorFactor == SIMD4(1, 1, 1, 1))
    }

    @Test func untexturedGLB() throws {
        var m = Self.model(textured: false)
        m.tangents = []; m.quadPairs = false
        let glb = try GLBWriter.data(m)
        let url = tempURL("plain.glb"); defer { try? FileManager.default.removeItem(at: url) }
        try glb.write(to: url)
        let s = try BakeSource.load(url)
        #expect(s.baseColor == nil && s.metallicRoughness == nil && s.normalMap == nil)
        #expect(s.uvs.isEmpty && s.tangents.isEmpty)
        #expect(s.normals.count == 72 && s.triangles.count == 36)
        #expect(s.metallicFactor == 0 && s.roughnessFactor == 1)
    }

    @Test func writerRejectsBadModels() {
        #expect(throws: GLBWriter.WriteError.emptyGeometry) { try GLBWriter.data(BakedModel()) }
        var m = Self.model(textured: false)
        m.normals.removeLast(3)
        #expect(throws: GLBWriter.WriteError.badStreamLength("normal")) { try GLBWriter.data(m) }
    }

}
