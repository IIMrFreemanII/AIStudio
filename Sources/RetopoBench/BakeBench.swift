import CoreGraphics
import CoreText
import Foundation
import ImageIO
import Render3D
import Retopo
import RetopoIO
import simd
import UniformTypeIdentifiers

/// One baked result: the unwrap and bake reports (ours) or the server's stage times (modal), and the image scores.
public struct BakeRow: Sendable, Codable, Equatable {
    public var model: String
    public var target: Int
    public var method: String
    public var unwrap: UnwrapReport?
    public var bake: BakeReport?
    public var unwrapSeconds = 0.0, bakeSeconds = 0.0
    /// Mean absolute sRGB difference (0–255) against the source, over pixels either image covers: unlit base colour
    /// and the lit render (shape, normal map and materials together), averaged over 4 views.
    public var colorError = 0.0, litError = 0.0
    public var colorPSNR = 0.0, litPSNR = 0.0
}

/// The bake benchmark: our unwrap + bake on every remesh result, then image scores against the source for our bake and
/// any other method under DIR/baked/<method>/ (e.g. `modal`, from scripts/retopo_bake_baseline.py).
public enum BakeBench {
    public static let views = 4
    public static let viewSize = 384

    /// For each results/ours/<model>-<target>.obj (models from DIR/models, targets from bench.json or `targets`):
    /// UVUnwrap → Baker.bake from the source GLB → baked/ours/<model>-<target>.glb and baked/ours/bake.json.
    public static func run(dir: URL, only: Set<String>?, targets: [Int]? = nil, size: Int = 2048, useGPU: Bool = true,
                           log: (String) -> Void = { print($0) }) throws {
        let t0 = Date()
        let config = BenchConfig.load(dir)
        let out = dir.appendingPathComponent("baked/ours")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let jsonURL = out.appendingPathComponent("bake.json")
        var rows = (try? JSONDecoder().decode([String: BakeRow].self, from: Data(contentsOf: jsonURL))) ?? [:]
        for model in BenchSource.models(in: dir) where only == nil || only!.contains(model.name) {
            guard model.url.pathExtension.lowercased() == "glb" else { continue }
            let source: BakeSource
            do { source = try BakeSource.load(model.url) } catch { log("\(model.name): skipped, \(error)"); continue }
            for target in targets ?? config.targets {
                let key = "\(model.name)-\(target)"
                let low: PolyMesh
                do { low = try OBJ.read(dir.appendingPathComponent("results/ours/\(key).obj")) } catch {
                    log("\(key): no results/ours OBJ (run --remesh first)"); continue
                }
                var uo = UnwrapOptions(); uo.size = size
                let (layout, ur) = UVUnwrap.unwrap(low, options: uo)
                var bo = BakeOptions(); bo.size = size; bo.useGPU = useGPU
                let (baked, br) = Baker.bake(low, layout: layout, source: source, options: bo)
                do { try GLBWriter.write(baked, to: out.appendingPathComponent("\(key).glb"), name: key) } catch {
                    log("\(key): write failed, \(error)"); continue
                }
                var row = BakeRow(model: model.name, target: target, method: "ours")
                row.unwrap = ur; row.bake = br
                row.unwrapSeconds = ur.seconds; row.bakeSeconds = br.seconds
                rows[key] = row
                log(String(format: "%@ %d: %d charts (lscm %d, projected %d, flipped %d), fill %.2f, angle %.3f, area %.3f, unwrap %.2f s | %d px, covered %d, hits %.1f %%, fallbacks %d, %@, raster %.2f s, rays %.2f s, shade %.2f s, pad %.2f s, bake %.2f s",
                           model.name, target, ur.charts, ur.lscmCharts, ur.projectedCharts, ur.flippedTriangles, ur.fill,
                           ur.angleDistortion, ur.areaDistortion, ur.seconds, br.size, br.coveredTexels,
                           br.coveredTexels > 0 ? Double(br.rayHits) / Double(br.coveredTexels) * 100 : 0, br.fallbacks,
                           br.gpu ? "gpu" : "cpu", br.rasterSeconds, br.raySeconds, br.shadeSeconds, br.padSeconds, br.seconds))
            }
        }
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(rows).write(to: jsonURL, options: .atomic)
        log(String(format: "[perf] bake: %d results in %.2f s", rows.count, Date().timeIntervalSince(t0)))
    }

    /// Renders the source and every baked GLB (all methods under DIR/baked/) from 4 views, unlit base colour and lit;
    /// writes report/bake.md, report/bake.json and (with `sheets`) report/bake-sheets/<model>.png.
    public static func score(dir: URL, only: Set<String>?, sheets: Bool = true, log: (String) -> Void = { print($0) }) throws {
        let t0 = Date()
        let device = try RenderDevice()
        let renderer = try OffscreenRenderer(device: device)
        let bakedDir = dir.appendingPathComponent("baked")
        let methods = ((try? FileManager.default.contentsOfDirectory(atPath: bakedDir.path)) ?? [])
            .filter { var d: ObjCBool = false; return FileManager.default.fileExists(atPath: bakedDir.appendingPathComponent($0).path, isDirectory: &d) && d.boolValue }
            .sorted()
        let ours = (try? JSONDecoder().decode([String: BakeRow].self,
                                              from: Data(contentsOf: bakedDir.appendingPathComponent("ours/bake.json")))) ?? [:]
        var color = RenderSettings(); color.viewMode = .baseColor; color.background = .color(SIMD4(1, 1, 1, 1))
        var lit = RenderSettings(); lit.background = .color(SIMD4(1, 1, 1, 1))
        var rows = [BakeRow]()
        let sheetDir = dir.appendingPathComponent("report/bake-sheets")
        if sheets { try FileManager.default.createDirectory(at: sheetDir, withIntermediateDirectories: true) }
        for model in BenchSource.models(in: dir) where only == nil || only!.contains(model.name) {
            guard let srcAsset = try? GLTFLoader.load(contentsOf: model.url) else { continue }
            let srcGPU = try GPUModel(srcAsset, device: device)
            let cams = (0..<views).map { i in
                OffscreenView(camera: Camera3D.framing(srcAsset.bounds, azimuth: .pi / 4 + Float(i) * .pi / 2,
                                                       elevation: 20 * .pi / 180),
                              width: viewSize, height: viewSize)
            }
            let srcColor = try renderer.render(srcGPU, views: cams, settings: color).map(pixels)
            let srcLit = try renderer.render(srcGPU, views: cams, settings: lit).map(pixels)
            var sheetCells = [(label: String, image: CGImage)]()
            if sheets { if let im = try renderer.render(srcGPU, views: [cams[0]], settings: lit).first { sheetCells.append(("source", im)) } }
            for method in methods {
                let files = ((try? FileManager.default.contentsOfDirectory(atPath: bakedDir.appendingPathComponent(method).path)) ?? [])
                    .filter { $0.hasPrefix(model.name + "-") && $0.hasSuffix(".glb") }
                let targets = files.compactMap { Int($0.dropFirst(model.name.count + 1).dropLast(4)) }.sorted()
                let times = method == "ours" ? [:] : modalTimes(bakedDir.appendingPathComponent("\(method)/times.json"))
                for target in targets {
                    let key = "\(model.name)-\(target)"
                    guard let asset = try? GLTFLoader.load(contentsOf: bakedDir.appendingPathComponent("\(method)/\(key).glb")) else {
                        log("\(method) \(key): unreadable GLB"); continue
                    }
                    let gpu = try GPUModel(asset, device: device)
                    let c = try renderer.render(gpu, views: cams, settings: color).map(pixels)
                    let l = try renderer.render(gpu, views: cams, settings: lit).map(pixels)
                    var row = method == "ours" ? (ours[key] ?? BakeRow(model: model.name, target: target, method: method))
                                               : BakeRow(model: model.name, target: target, method: method)
                    if let t = times[key] { row.unwrapSeconds = t.unwrap; row.bakeSeconds = t.bake }
                    (row.colorError, row.colorPSNR) = compare(srcColor, c)
                    (row.litError, row.litPSNR) = compare(srcLit, l)
                    rows.append(row)
                    log(String(format: "%@ %@: colour error %.2f (PSNR %.1f dB), lit error %.2f (PSNR %.1f dB)", method, key,
                               row.colorError, row.colorPSNR, row.litError, row.litPSNR))
                    if sheets, let im = try renderer.render(gpu, views: [cams[0]], settings: lit).first {
                        sheetCells.append(("\(method) \(target)", im))
                    }
                }
            }
            if sheets && sheetCells.count > 1 { try writeSheet(sheetCells, to: sheetDir.appendingPathComponent("\(model.name).png")) }
        }
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(rows).write(to: dir.appendingPathComponent("report/bake.json"), options: .atomic)
        try markdown(rows).write(to: dir.appendingPathComponent("report/bake.md"), atomically: true, encoding: .utf8)
        log(String(format: "[perf] bake score: %d results in %.2f s", rows.count, Date().timeIntervalSince(t0)))
    }

    // MARK: pieces

    /// Server stage times from baked/<method>/times.json ("<model>-<target>" → stats with seconds_unwrap, seconds_bake).
    static func modalTimes(_ url: URL) -> [String: (unwrap: Double, bake: Double)] {
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        var out = [String: (unwrap: Double, bake: Double)]()
        for (k, v) in obj {
            guard let d = v as? [String: Any] else { continue }
            out[k] = ((d["seconds_unwrap"] as? Double) ?? 0, (d["seconds_bake"] as? Double) ?? 0)
        }
        return out
    }

    /// RGBA8 bytes of an image (sRGB, premultiplied over the opaque background, so effectively RGB).
    static func pixels(_ image: CGImage) -> [UInt8] {
        let w = image.width, h = image.height
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        buf.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        return buf
    }

    /// Mean absolute difference (0–255, over RGB) and PSNR over the pixels where either image differs from its
    /// background (the colour of its top-left pixel; the renderer's flat background isn't exactly the requested white).
    static func compare(_ a: [[UInt8]], _ b: [[UInt8]]) -> (Double, Double) {
        var sumAbs = 0.0, sumSq = 0.0, n = 0.0
        for (x, y) in zip(a, b) where x.count == y.count && x.count >= 4 {
            @inline(__always) func isBackground(_ p: [UInt8], _ i: Int) -> Bool {
                abs(Int(p[i]) - Int(p[0])) <= 2 && abs(Int(p[i + 1]) - Int(p[1])) <= 2 && abs(Int(p[i + 2]) - Int(p[2])) <= 2
            }
            var i = 0
            while i < x.count {
                if !(isBackground(x, i) && isBackground(y, i)) {
                    for c in 0..<3 {
                        let d = Double(x[i + c]) - Double(y[i + c])
                        sumAbs += abs(d); sumSq += d * d
                    }
                    n += 3
                }
                i += 4
            }
        }
        guard n > 0 else { return (0, 0) }
        let mse = sumSq / n
        return (sumAbs / n, mse > 0 ? 10 * log10(255 * 255 / mse) : 99)
    }

    /// One lit picture of every source model (GLB with its materials, OBJ plain) into report/gallery.png.
    public static func gallery(dir: URL, only: Set<String>?) throws -> URL {
        let device = try RenderDevice()
        let renderer = try OffscreenRenderer(device: device)
        var lit = RenderSettings(); lit.background = .color(SIMD4(1, 1, 1, 1))
        var clay = lit; clay.viewMode = .clay
        var cells = [(label: String, image: CGImage)]()
        for model in BenchSource.models(in: dir) where only == nil || only!.contains(model.name) {
            let asset: Model3DAsset
            let textured = ["glb", "gltf"].contains(model.url.pathExtension.lowercased())
            if ["glb", "gltf"].contains(model.url.pathExtension.lowercased()) {
                guard let a = try? GLTFLoader.load(contentsOf: model.url) else { continue }
                asset = a
            } else {
                guard let m = try? OBJ.read(model.url) else { continue }
                // Smooth area-weighted vertex normals (the bench OBJs carry none).
                let tm = TriMesh(m)
                var pos = [SIMD3<Float>](), nrm = [SIMD3<Float>](repeating: .zero, count: tm.vertexCount)
                pos.reserveCapacity(tm.vertexCount)
                for v in 0..<tm.vertexCount { pos.append(tm.position(Int32(v))) }
                var idx = [UInt32](); idx.reserveCapacity(tm.tris.count)
                for t in 0..<(tm.tris.count / 3) where tm.tris[t * 3] >= 0 {
                    let a = Int(tm.tris[t * 3]), b = Int(tm.tris[t * 3 + 1]), c = Int(tm.tris[t * 3 + 2])
                    let n = cross(pos[b] - pos[a], pos[c] - pos[a])
                    nrm[a] += n; nrm[b] += n; nrm[c] += n
                    idx += [UInt32(a), UInt32(b), UInt32(c)]
                }
                for v in 0..<nrm.count { let l = length(nrm[v]); nrm[v] = l > 0 ? nrm[v] / l : SIMD3(0, 1, 0) }
                var a = Model3DAsset(); a.appendPrimitive(positions: pos, normals: nrm, indices: idx)
                asset = a
            }
            let gpu = try GPUModel(asset, device: device)
            let view = OffscreenView(camera: Camera3D.framing(asset.bounds, azimuth: .pi / 4, elevation: 20 * .pi / 180),
                                     width: viewSize, height: viewSize)
            if let im = try renderer.render(gpu, views: [view], settings: textured ? lit : clay).first {
                cells.append(("\(model.name) · \(asset.mesh.indices.count / 3) tris", im))
            }
        }
        let report = dir.appendingPathComponent("report")
        try FileManager.default.createDirectory(at: report, withIntermediateDirectories: true)
        let url = report.appendingPathComponent("gallery.png")
        try writeSheet(cells, to: url)
        return url
    }

    static func writeSheet(_ cells: [(label: String, image: CGImage)], columns maxColumns: Int = 4, cell: Int = viewSize,
                           to url: URL) throws {
        let caption = 24, columns = min(cells.count, maxColumns)
        let rowsCount = (cells.count + columns - 1) / columns
        let w = columns * cell, h = rowsCount * (cell + caption)
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        let ink = CGColor(red: 0.1, green: 0.1, blue: 0.1, alpha: 1)
        for (i, c) in cells.enumerated() {
            let col = i % columns, row = i / columns
            let top = row * (cell + caption)
            ctx.draw(c.image, in: CGRect(x: col * cell, y: h - top - cell, width: cell, height: cell))
            let attrs: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, 14, nil),
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): ink]
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: c.label, attributes: attrs))
            ctx.textPosition = CGPoint(x: col * cell + 8, y: h - top - cell - 17)
            CTLineDraw(line, ctx)
        }
        guard let image = ctx.makeImage(),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, image, nil)
        _ = CGImageDestinationFinalize(dest)
    }

    static func markdown(_ rows: [BakeRow]) -> String {
        var out = "# Bake benchmark\n\n"
        out += "Image error = mean absolute sRGB difference (0–255) against the source over 4 views of \(viewSize) px, on pixels either covers (background = each image's corner colour); colour = unlit base colour, lit = the full render.\n\n"
        let targets = Set(rows.map(\.target)).sorted(), methods = Set(rows.map(\.method)).sorted()
        for t in targets {
            out += "## \(t) quads\n\n| method | models | colour error | colour PSNR | lit error | lit PSNR | unwrap s | bake s | charts | fill | ray hits % |\n|---|---|---|---|---|---|---|---|---|---|---|\n"
            for m in methods {
                let r = rows.filter { $0.target == t && $0.method == m }
                guard !r.isEmpty else { continue }
                func mean(_ f: (BakeRow) -> Double) -> Double { r.map(f).reduce(0, +) / Double(r.count) }
                let charts = r.compactMap(\.unwrap).map { Double($0.charts) }
                let fill = r.compactMap(\.unwrap).map(\.fill)
                let hits = r.compactMap(\.bake).map { $0.coveredTexels > 0 ? Double($0.rayHits) / Double($0.coveredTexels) * 100 : 0 }
                func avg(_ a: [Double]) -> String { a.isEmpty ? "–" : String(format: "%.2f", a.reduce(0, +) / Double(a.count)) }
                out += String(format: "| %@ | %d | %.2f | %.1f | %.2f | %.1f | %.2f | %.2f | %@ | %@ | %@ |\n", m, r.count,
                              mean(\.colorError), mean(\.colorPSNR), mean(\.litError), mean(\.litPSNR),
                              mean(\.unwrapSeconds), mean(\.bakeSeconds), avg(charts), avg(fill), avg(hits))
            }
            out += "\n"
        }
        out += "## Per model\n\n| model | target | method | colour error | lit error |\n|---|---|---|---|---|\n"
        for r in rows.sorted(by: { ($0.model, $0.target, $0.method) < ($1.model, $1.target, $1.method) }) {
            out += String(format: "| %@ | %d | %@ | %.2f | %.2f |\n", r.model, r.target, r.method, r.colorError, r.litError)
        }
        return out
    }
}
