import CoreGraphics
import CoreText
import Foundation
import ImageIO
import Render3D
import Retopo
import UniformTypeIdentifiers

/// Wireframe comparison sheets: one PNG per model, rows = targets, columns = source + methods.
public enum BenchSheets {
    public static let cell = 480
    public static let labelWidth = 90
    public static let headerHeight = 40
    public static let captionHeight = 28

    /// Pixel size of a sheet with `rows` target rows and `columns` columns (source included).
    public static func sheetSize(rows: Int, columns: Int) -> (width: Int, height: Int) {
        (labelWidth + columns * cell, headerHeight + rows * (cell + captionHeight))
    }

    /// Triangles of one primitive and the quads of another (each quad as two consecutive triangles).
    static func asset(for mesh: PolyMesh) -> Model3DAsset {
        var pos = [SIMD3<Float>](); pos.reserveCapacity(mesh.vertexCount)
        for v in 0..<mesh.vertexCount { pos.append(mesh.position(v)) }
        var quadTris = [UInt32](), other = [UInt32]()
        for f in 0..<mesh.faceCount {
            let s = Int(mesh.faceStart[f]), n = mesh.faceSize(f)
            if n == 4 {
                let a = UInt32(mesh.faceVerts[s]), b = UInt32(mesh.faceVerts[s + 1])
                let c = UInt32(mesh.faceVerts[s + 2]), d = UInt32(mesh.faceVerts[s + 3])
                quadTris += [a, b, c, a, c, d]
            } else if n >= 3 {
                let a = UInt32(mesh.faceVerts[s])
                for i in 1..<(n - 1) { other += [a, UInt32(mesh.faceVerts[s + i]), UInt32(mesh.faceVerts[s + i + 1])] }
            }
        }
        var asset = Model3DAsset()
        if !quadTris.isEmpty { asset.appendPrimitive(positions: pos, indices: quadTris, quadPairs: true) }
        if !other.isEmpty { asset.appendPrimitive(positions: pos, indices: other) }
        return asset
    }

    public static func render(dir: URL, rows: [BenchRow]) throws {
        let device = try RenderDevice()
        let renderer = try OffscreenRenderer(device: device)
        let sheets = dir.appendingPathComponent("report/sheets")
        try FileManager.default.createDirectory(at: sheets, withIntermediateDirectories: true)
        var settings = RenderSettings()
        settings.viewMode = .wireframe
        settings.background = .color(SIMD4(1, 1, 1, 1))
        let sources = Dictionary(BenchSource.models(in: dir).map { ($0.name, $0.url) }, uniquingKeysWith: { a, _ in a })
        let t0 = Date()
        var count = 0
        for model in Set(rows.map(\.model)).sorted() {
            guard let url = sources[model] else { continue }
            let source = try BenchSource.load(url)
            let mine = rows.filter { $0.model == model }
            let targets = Set(mine.map(\.target)).sorted()
            let methods = Set(mine.map(\.method)).sorted()
            var srcAsset = Model3DAsset()
            let tris = source.triangulated()
            var pos = [SIMD3<Float>](); pos.reserveCapacity(source.vertexCount)
            for v in 0..<source.vertexCount { pos.append(source.position(v)) }
            srcAsset.appendPrimitive(positions: pos, indices: tris.map { UInt32($0) })
            let camera = Camera3D.framing(srcAsset.bounds, azimuth: .pi / 4, elevation: 20 * .pi / 180)
            let srcImage = try renderer.render(GPUModel(srcAsset, device: device), camera: camera, width: cell, height: cell,
                                               settings: settings)
            // one image per result, kept by (target, method)
            var images = [String: CGImage]()
            for r in mine {
                let result = try OBJ.read(dir.appendingPathComponent("results/\(r.method)/\(model)-\(r.target).obj"))
                let gpu = try GPUModel(asset(for: result), device: device)
                images["\(r.target)/\(r.method)"] = try renderer.render(gpu, camera: camera, width: cell, height: cell,
                                                                        settings: settings)
            }
            let size = sheetSize(rows: targets.count, columns: methods.count + 1)
            guard let ctx = CGContext(data: nil, width: size.width, height: size.height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                throw RetopoError.empty("could not create a \(size.width)x\(size.height) context")
            }
            ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: size.width, height: size.height))
            let ink = CGColor(red: 0.1, green: 0.1, blue: 0.1, alpha: 1)
            // y from the top
            func rect(x: Int, top: Int, w: Int, h: Int) -> CGRect { CGRect(x: x, y: size.height - top - h, width: w, height: h) }
            func text(_ s: String, x: Int, baseline top: Int, size pt: CGFloat) {
                let attrs: [NSAttributedString.Key: Any] = [
                    NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, pt, nil),
                    NSAttributedString.Key(kCTForegroundColorAttributeName as String): ink]
                let line = CTLineCreateWithAttributedString(NSAttributedString(string: s, attributes: attrs))
                ctx.textPosition = CGPoint(x: x, y: size.height - top)
                CTLineDraw(line, ctx)
            }
            text("source", x: labelWidth + 8, baseline: 26, size: 16)
            for (i, m) in methods.enumerated() { text(m, x: labelWidth + (i + 1) * cell + 8, baseline: 26, size: 16) }
            for (ri, target) in targets.enumerated() {
                let top = headerHeight + ri * (cell + captionHeight)
                text("\(target)", x: 8, baseline: top + cell / 2, size: 16)
                ctx.draw(srcImage, in: rect(x: labelWidth, top: top, w: cell, h: cell))
                text("source · \(tris.count / 3) tris", x: labelWidth + 8, baseline: top + cell + 19, size: 13)
                for (ci, m) in methods.enumerated() {
                    let x = labelWidth + (ci + 1) * cell
                    guard let img = images["\(target)/\(m)"], let r = mine.first(where: { $0.target == target && $0.method == m }) else { continue }
                    ctx.draw(img, in: rect(x: x, top: top, w: cell, h: cell))
                    text(String(format: "%@ · %d faces · %d poles · err %.2f%%", m, r.score.faces, r.score.poles, r.score.meanError),
                         x: x + 8, baseline: top + cell + 19, size: 13)
                }
            }
            guard let image = ctx.makeImage(),
                  let dest = CGImageDestinationCreateWithURL(sheets.appendingPathComponent("\(model).png") as CFURL,
                                                             UTType.png.identifier as CFString, 1, nil) else {
                throw RetopoError.empty("could not write the sheet for \(model)")
            }
            CGImageDestinationAddImage(dest, image, nil)
            guard CGImageDestinationFinalize(dest) else { throw RetopoError.empty("could not write the sheet for \(model)") }
            count += 1
        }
        print(String(format: "[perf] sheets: %d in %.2f s", count, Date().timeIntervalSince(t0)))
    }
}
