import CoreGraphics
import Foundation
import ImageIO
import Testing
import simd
@testable import Render3D

private let gpu = RenderDevice.shared != nil

/// Quad pairs in the wireframe: each quad's diagonal is left out, in the vertex and the mesh-shader paths.
@Suite struct QuadWireframeTests {
    @Test func rotationPutsTheOffDiagonalCornerSecond() {
        let p: [SIMD3<Float>] = [SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(1, 1, 0), SIMD3(0, 1, 0)]
        var out = [UInt32]()
        // Pairs given in any rotation: (1,2,0) and (3,0,2) are the same two triangles.
        #expect(Model3DAsset.rotateQuadPairs([1, 2, 0, 3, 0, 2], positions: p) { out.append($0) })
        #expect(out == [0, 1, 2, 2, 3, 0])
        out.removeAll()
        #expect(!Model3DAsset.rotateQuadPairs([0, 1, 2], positions: p) { out.append($0) })
        #expect(!Model3DAsset.rotateQuadPairs([0, 1, 2, 0, 1, 3, 0, 1, 2], positions: p) { out.append($0) } && out.isEmpty)
    }

    /// An n × n grid of unit quads in the XY plane, facing +Z, as quad pairs (a,b,c) + (a,c,d).
    private static func grid(_ n: Int, quads: Bool) -> Model3DAsset {
        var positions = [SIMD3<Float>](), indices = [UInt32]()
        for y in 0...n { for x in 0...n { positions.append(SIMD3(Float(x), Float(y), 0)) } }
        for y in 0..<n {
            for x in 0..<n {
                let a = UInt32(y * (n + 1) + x), b = a + 1, c = a + UInt32(n + 2), d = a + UInt32(n + 1)
                indices += [a, b, c, a, c, d]
            }
        }
        var asset = Model3DAsset(materials: [PBRMaterial()])
        asset.appendPrimitive(positions: positions, normals: Array(repeating: SIMD3(0, 0, 1), count: positions.count),
                              indices: indices, material: 0, quadPairs: quads)
        return asset
    }

    /// Dark pixels along one cell's diagonal and along its bottom edge, in a 4 × 4 grid seen straight on.
    private static func darkness(quads: Bool, meshlets: Bool) throws -> (diagonal: Int, edge: Int) {
        let device = try #require(RenderDevice.shared)
        let asset = grid(4, quads: quads)
        #expect(asset.primitives[0].quadPairs == quads)
        let model = try GPUModel(asset, device: device)
        var s = RenderSettings()
        s.viewMode = .wireframe
        s.background = .color(SIMD4(1, 1, 1, 1))
        s.meshletCulling = meshlets
        s.ground.enabled = false
        let camera = Camera3D(position: SIMD3(2, 2, 6), target: SIMD3(2, 2, 0), fieldOfView: 40, near: 0.1, far: 20)
        let size = 400
        let image = try OffscreenRenderer(device: device).render(model, camera: camera, width: size, height: size, settings: s)
        var px = [UInt8](repeating: 0, count: size * size * 4)
        let ctx = CGContext(data: &px, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
        if let dir = ProcessInfo.processInfo.environment["AISTUDIO_QUAD_DEBUG"],
           let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: dir).appendingPathComponent("wire-\(quads)-\(meshlets).png") as CFURL, "public.png" as CFString, 1, nil) {
            CGImageDestinationAddImage(dest, image, nil); _ = CGImageDestinationFinalize(dest)
        }
        func darkest(_ p: SIMD3<Float>) -> Int {
            guard let uv = camera.project(p, aspect: 1) else { return 255 }
            let x = Int(uv.x * Float(size)), y = size - 1 - Int(uv.y * Float(size))   // project: from the bottom-left
            var d = 255
            for dy in -1...1 { for dx in -1...1 {
                let i = ((y + dy) * size + (x + dx)) * 4
                d = min(d, (Int(px[i]) + Int(px[i + 1]) + Int(px[i + 2])) / 3)
            } }
            return d
        }
        // The lines are a darker grey than the clay surface: compare with a spot inside the cell, away from edges.
        let surface = darkest(SIMD3(1.3, 1.7, 0))
        func dark(_ p: SIMD3<Float>) -> Bool { darkest(p) < surface - 25 }
        // Cell (1,1): its diagonal runs (1,1) → (2,2); its bottom edge (1,1) → (2,1). Sample the inner 80 %.
        var diagonal = 0, edge = 0
        for k in 1...20 {
            let t = 0.1 + 0.8 * Float(k) / 21
            if dark(SIMD3(1 + t, 1 + t, 0)) { diagonal += 1 }
            if dark(SIMD3(1 + t, 1, 0)) { edge += 1 }
        }
        return (diagonal, edge)
    }

    @Test(.enabled(if: gpu), arguments: [false, true]) func diagonalsHiddenOnlyForQuadPairs(meshlets: Bool) throws {
        let tris = try Self.darkness(quads: false, meshlets: meshlets)
        let quads = try Self.darkness(quads: true, meshlets: meshlets)
        print("[look] wireframe \(meshlets ? "mesh shaders" : "vertex path"): triangles diagonal \(tris.diagonal)/20 "
              + "edge \(tris.edge)/20; quads diagonal \(quads.diagonal)/20 edge \(quads.edge)/20")
        #expect(tris.diagonal >= 16 && tris.edge >= 16)
        #expect(quads.diagonal <= 2 && quads.edge >= 16)
    }
}
