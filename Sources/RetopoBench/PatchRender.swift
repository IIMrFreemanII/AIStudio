import CoreGraphics
import Foundation
import Render3D
import Retopo
import simd

/// Pictures of the patch layout with the Metal renderer: every gridded patch in its own light colour, left-out regions
/// red, next to the final quads (wireframe). One sheet per model in DIR/report/patches/<model>.png.
public enum PatchRender {
    public static func run(dir: URL, only: Set<String>?, options: RemeshOptions, targets: [Int]?,
                           log: (String) -> Void = { print($0) }) throws {
        let config = BenchConfig.load(dir)
        let size = 560
        let device = try RenderDevice()
        let renderer = try OffscreenRenderer(device: device)
        var lit = RenderSettings(); lit.background = .color(SIMD4(1, 1, 1, 1))
        var wire = lit; wire.viewMode = .wireframe
        let outDir = dir.appendingPathComponent("report/patches")
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        for model in BenchSource.models(in: dir) where only == nil || only!.contains(model.name) {
            let source: PolyMesh
            do { source = try BenchSource.load(model.url) } catch { log("\(model.name): skipped, \(error)"); continue }
            var cells = [(label: String, image: CGImage)]()
            for target in targets ?? config.targets {
                var o = options
                o.targetFaces = target
                o.layout = .patches
                o.patchDebug = true
                let (quads, r) = QuadRemesher.remesh(source, options: o)
                guard let p = r.patches, let d = p.debug else { log("\(model.name) \(target): no patch layout"); continue }
                let asset = layoutAsset(d)
                let cam = Camera3D.framing(asset.bounds, azimuth: .pi / 4, elevation: 20 * .pi / 180)
                let gpu = try GPUModel(asset, device: device)
                let views = [OffscreenView(camera: cam, width: size, height: size),
                             OffscreenView(camera: Camera3D.framing(asset.bounds, azimuth: .pi * 5 / 4, elevation: 20 * .pi / 180),
                                           width: size, height: size)]
                let ims = try renderer.render(gpu, views: views, settings: lit)
                let out = d.regionUsed.filter { $0 == 0 }.count
                let status = p.failure.map { "fell back: \($0)" } ?? "patches used"
                for (k, im) in ims.enumerated() {
                    cells.append(("\(target) quads · \(k == 0 ? "front" : "back") · \(d.regionUsed.count) patches, \(out) red", im))
                }
                let qa = BenchSheets.asset(for: quads)
                let qgpu = try GPUModel(qa, device: device)
                if let qi = try renderer.render(qgpu, views: [OffscreenView(camera: cam, width: size, height: size)],
                                                settings: wire).first {
                    cells.append(("result: \(p.failure == nil ? "patches" : "fell back to Even") · \(quads.faceCount) quads", qi))
                }
                let si = r.standIn.map { " · stand-in genus \($0.genusBefore) → \($0.genusAfter)\($0.rebuilt ? "" : " (rebuild not kept)")" } ?? ""
                log("\(model.name) \(target): \(status); \(d.regionUsed.count) regions, \(out) left out\(si)")
            }
            if cells.isEmpty { continue }
            try BakeBench.writeSheet(cells, columns: 3, cell: size, to: outDir.appendingPathComponent("\(model.name).png"))
        }
    }

    /// The dense mesh with flat colours: one light colour per gridded region (hashed), red for left-out regions.
    static func layoutAsset(_ d: PatchDebug) -> Model3DAsset {
        let nT = d.tris.count / 3
        var pos = [SIMD3<Float>](), nrm = [SIMD3<Float>](), col = [SIMD4<Float>](), idx = [UInt32]()
        pos.reserveCapacity(nT * 3); nrm.reserveCapacity(nT * 3); col.reserveCapacity(nT * 3); idx.reserveCapacity(nT * 3)
        @inline(__always) func p(_ v: Int32) -> SIMD3<Float> {
            let i = Int(v) * 3
            return SIMD3(d.positions[i], d.positions[i + 1], d.positions[i + 2])
        }
        for t in 0..<nT where d.tris[3 * t] >= 0 {
            let a = p(d.tris[3 * t]), b = p(d.tris[3 * t + 1]), c = p(d.tris[3 * t + 2])
            var n = cross(b - a, c - a)
            let l = length(n); n = l > 0 ? n / l : SIMD3(0, 1, 0)
            let r = Int(d.triRegion[t])
            let colour: SIMD4<Float>
            if r < 0 || r >= d.regionUsed.count || d.regionUsed[r] == 0 {
                colour = SIMD4(0.85, 0.12, 0.10, 1)
            } else {
                // golden-ratio hue per region, pale so the red stands out
                let h = (Float(r) * 0.618_034).truncatingRemainder(dividingBy: 1)
                colour = SIMD4(hsv(h, 0.35, 0.95), 1)
            }
            let base = UInt32(pos.count)
            pos += [a, b, c]; nrm += [n, n, n]; col += [colour, colour, colour]
            idx += [base, base + 1, base + 2]
        }
        var asset = Model3DAsset()
        asset.appendPrimitive(positions: pos, normals: nrm, colors: col, indices: idx)
        return asset
    }

    static func hsv(_ h: Float, _ s: Float, _ v: Float) -> SIMD3<Float> {
        let i = Int(h * 6) % 6, f = h * 6 - Float(Int(h * 6))
        let p = v * (1 - s), q = v * (1 - s * f), t = v * (1 - s * (1 - f))
        switch i {
        case 0: return SIMD3(v, t, p)
        case 1: return SIMD3(q, v, p)
        case 2: return SIMD3(p, v, t)
        case 3: return SIMD3(p, q, v)
        case 4: return SIMD3(t, p, v)
        default: return SIMD3(v, p, q)
        }
    }
}
