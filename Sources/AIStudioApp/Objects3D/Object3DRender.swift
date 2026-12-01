import AIStudioLibrary
import AppKit
import CoreGraphics
import Foundation
import ImageIO
import SceneKit

/// The pictures the object agent judges a model from: a textured + clay turnaround, a close look at a pinned spot, and
/// numbered grids of pictures. Static and off the main thread (SceneKit renders with Metal, like the poster).
enum Object3DRender {
    // MARK: models

    /// A 4×2 sheet on white: row 1 textured, row 2 clay; columns front, right, back, left. Nil when the USDZ won't load.
    static func views(usdz: URL, size: Int = 320) -> CGImage? {
        guard let textured = Model3DScene.load(usdz), let clay = Model3DScene.load(usdz) else { return nil }
        applyClay(to: clay.scene)
        let names = ["front", "right", "back", "left"]
        var cells: [[CGImage]] = [[], []]
        for (row, m) in [textured, clay].enumerated() {
            for i in 0..<4 {
                let cam = Model3DScene.camera(for: m, azimuth: CGFloat(i) * .pi / 2)
                guard let frame = Model3DScene.render(m, camera: cam, size: size, background: .white) else { return nil }
                cam.removeFromParentNode()
                cells[row].append(frame)
            }
        }
        return canvas(width: size * 4, height: size * 2) { ctx in
            let scale = CGFloat(size) / 320
            for row in 0..<2 {
                for col in 0..<4 {
                    let x = CGFloat(col * size), top = CGFloat((2 - row) * size)
                    ctx.draw(cells[row][col], in: CGRect(x: x, y: top - CGFloat(size), width: CGFloat(size), height: CGFloat(size)))
                    label(row == 0 ? names[col] : names[col] + " · clay", at: CGPoint(x: x + 8 * scale, y: top - 8 * scale),
                          fontSize: 14 * scale)
                }
            }
            ctx.setStrokeColor(NSColor(white: 0.85, alpha: 1).cgColor)
            ctx.setLineWidth(1)
            for c in 1..<4 { ctx.move(to: CGPoint(x: c * size, y: 0)); ctx.addLine(to: CGPoint(x: c * size, y: size * 2)) }
            ctx.move(to: CGPoint(x: 0, y: size)); ctx.addLine(to: CGPoint(x: size * 4, y: size))
            ctx.strokePath()
        }
    }

    /// A close view of a pinned spot (the camera on the pin's normal, looking at the spot) with a red ring on it, and
    /// the whole model (front-right) in the bottom-right corner with the spot ringed too.
    static func pin(usdz: URL, pin: Object3DPin, size: Int = 768) -> CGImage? {
        guard let m = Model3DScene.load(usdz), pin.position.count == 3 else { return nil }
        let p = SCNVector3(pin.position[0], pin.position[1], pin.position[2])
        var n = pin.normal.count == 3 ? SCNVector3(pin.normal[0], pin.normal[1], pin.normal[2]) : SCNVector3(0, 1, 0)
        let len = sqrt(n.x * n.x + n.y * n.y + n.z * n.z)
        n = len > 1e-6 ? SCNVector3(n.x / len, n.y / len, n.z / len) : SCNVector3(0, 1, 0)

        // The window around the spot is ~70% of the model's radius high.
        let r = m.radius
        let d = 0.7 * r / tan(Model3DScene.fieldOfView * .pi / 360)
        func offset(_ dir: SCNVector3) -> SCNVector3 { SCNVector3(p.x + dir.x * d, p.y + dir.y * d, p.z + dir.z * d) }
        var at = offset(n)
        func fromCenter(_ v: SCNVector3) -> CGFloat {
            sqrt(pow(v.x - m.center.x, 2) + pow(v.y - m.center.y, 2) + pow(v.z - m.center.z, 2))
        }
        if fromCenter(at) < r * 1.1 {
            // A normal pointing into the model: look from outside along the line from the centre instead.
            var out = SCNVector3(p.x - m.center.x, p.y - m.center.y, p.z - m.center.z)
            let l = sqrt(out.x * out.x + out.y * out.y + out.z * out.z)
            out = l > 1e-6 ? SCNVector3(out.x / l, out.y / l, out.z / l) : SCNVector3(0, 0, 1)
            at = offset(out)
        }
        let cam = SCNCamera()
        cam.fieldOfView = Model3DScene.fieldOfView
        cam.zNear = Double(d * 0.05)
        cam.zFar = Double(d + r * 4)
        let node = SCNNode()
        node.camera = cam
        node.position = at
        let toward = SCNVector3(at.x - p.x, at.y - p.y, at.z - p.z)
        let up: SCNVector3 = abs(toward.y) > 0.95 * d ? SCNVector3(0, 0, toward.y > 0 ? -1 : 1) : SCNVector3(0, 1, 0)
        node.look(at: p, up: up, localFront: SCNVector3(0, 0, -1))
        guard let main = Model3DScene.render(m, camera: node, size: size, background: .white) else { return nil }
        let spot = project(p, through: node, scene: m.scene, fieldOfView: Model3DScene.fieldOfView)
        node.removeFromParentNode()

        let inset = max(size / 4, 64)
        let overview = Model3DScene.camera(for: m, azimuth: Model3DScene.azimuth)
        let small = Model3DScene.render(m, camera: overview, size: inset, background: .white)
        let spotSmall = project(p, through: overview, scene: m.scene, fieldOfView: Model3DScene.fieldOfView)
        overview.removeFromParentNode()

        return canvas(width: size, height: size) { ctx in
            let scale = CGFloat(size) / 768
            ctx.draw(main, in: CGRect(x: 0, y: 0, width: size, height: size))
            ring(ctx, at: CGPoint(x: spot.x * CGFloat(size), y: spot.y * CGFloat(size)), radius: 28 * scale, width: 4 * scale)
            if let small {
                let margin = 10 * scale
                let box = CGRect(x: CGFloat(size - inset) - margin, y: margin, width: CGFloat(inset), height: CGFloat(inset))
                ctx.setFillColor(NSColor.white.cgColor)
                ctx.fill(box)
                ctx.draw(small, in: box)
                ctx.setStrokeColor(NSColor(white: 0.55, alpha: 1).cgColor)
                ctx.setLineWidth(1.5 * scale)
                ctx.stroke(box)
                ring(ctx, at: CGPoint(x: box.minX + spotSmall.x * box.width, y: box.minY + spotSmall.y * box.height),
                     radius: 7 * scale, width: 2 * scale)
            }
        }
    }

    /// Where `point` lands in `camera`'s square picture: x and y in 0…1 from the bottom-left.
    private static func project(_ point: SCNVector3, through camera: SCNNode, scene: SCNScene, fieldOfView: CGFloat) -> CGPoint {
        let c = camera.convertPosition(point, from: scene.rootNode)
        guard c.z < -1e-6 else { return CGPoint(x: 0.5, y: 0.5) }
        let t = tan(fieldOfView * .pi / 360)
        return CGPoint(x: (c.x / -c.z / t) * 0.5 + 0.5, y: (c.y / -c.z / t) * 0.5 + 0.5)
    }

    private static func ring(_ ctx: CGContext, at p: CGPoint, radius: CGFloat, width: CGFloat) {
        let box = CGRect(x: p.x - radius, y: p.y - radius, width: radius * 2, height: radius * 2)
        // A white edge under the red, so the ring shows on a red model too.
        ctx.setStrokeColor(NSColor.white.cgColor)
        ctx.setLineWidth(width * 2)
        ctx.strokeEllipse(in: box)
        ctx.setStrokeColor(NSColor(srgbRed: 0.93, green: 0.1, blue: 0.1, alpha: 1).cgColor)
        ctx.setLineWidth(width)
        ctx.strokeEllipse(in: CGRect(x: p.x - radius, y: p.y - radius, width: radius * 2, height: radius * 2))
    }

    /// The viewer's clay: light grey, matte.
    private static func applyClay(to scene: SCNScene) {
        let clay = SCNMaterial()
        clay.lightingModel = .physicallyBased
        clay.diffuse.contents = NSColor(white: 0.78, alpha: 1)
        clay.roughness.contents = 0.8
        clay.metalness.contents = 0.0
        clay.isDoubleSided = true
        scene.rootNode.enumerateHierarchy { node, _ in node.geometry?.materials = [clay] }
    }

    // MARK: pictures

    /// Square cells, each picture aspect-fit on white with a badge (its label) in the top-left corner.
    static func grid(_ images: [CGImage], labels: [String], columns: Int, cell: Int = 384) -> CGImage? {
        guard !images.isEmpty else { return nil }
        let cols = max(1, min(columns, images.count))
        let rows = (images.count + cols - 1) / cols
        return canvas(width: cols * cell, height: rows * cell) { ctx in
            let scale = CGFloat(cell) / 384
            for (i, image) in images.enumerated() {
                let x = CGFloat((i % cols) * cell), top = CGFloat((rows - i / cols) * cell)
                let pad = 6 * scale, side = CGFloat(cell) - pad * 2
                let k = min(side / CGFloat(image.width), side / CGFloat(image.height))
                let w = CGFloat(image.width) * k, h = CGFloat(image.height) * k
                ctx.interpolationQuality = .high
                ctx.draw(image, in: CGRect(x: x + pad + (side - w) / 2, y: top - CGFloat(cell) + pad + (side - h) / 2, width: w, height: h))
                badge(i < labels.count ? labels[i] : "\(i + 1)", at: CGPoint(x: x + 10 * scale, y: top - 10 * scale), scale: scale)
            }
            ctx.setStrokeColor(NSColor(white: 0.85, alpha: 1).cgColor)
            ctx.setLineWidth(1)
            for c in 1..<cols { ctx.move(to: CGPoint(x: c * cell, y: 0)); ctx.addLine(to: CGPoint(x: c * cell, y: rows * cell)) }
            for r in 1..<rows { ctx.move(to: CGPoint(x: 0, y: r * cell)); ctx.addLine(to: CGPoint(x: cols * cell, y: r * cell)) }
            ctx.strokePath()
        }
    }

    /// The pictures at `urls` (any image format) as a numbered grid, up to 4 across; a single picture is drawn larger.
    static func pictures(_ urls: [URL], labels: [String]) -> CGImage? {
        var images: [CGImage] = [], names: [String] = []
        for (i, url) in urls.enumerated() {
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                      kCGImageSourceCreateThumbnailFromImageAlways: true,
                      kCGImageSourceCreateThumbnailWithTransform: true,
                      kCGImageSourceThumbnailMaxPixelSize: 768,
                  ] as CFDictionary) else { continue }
            images.append(image)
            names.append(i < labels.count ? labels[i] : "\(i + 1)")
        }
        return grid(images, labels: names, columns: min(images.count, 4), cell: images.count == 1 ? 640 : 384)
    }

    /// A JPEG data URL for the model to see.
    static func dataURL(_ image: CGImage, maxSide: Int = 1280) -> String? { GraphHelper.dataURL(image, maxSide: maxSide) }

    // MARK: drawing

    /// A white bitmap drawn with `draw` (origin bottom-left; NSString drawing works inside).
    private static func canvas(width: Int, height: Int, _ draw: (CGContext) -> Void) -> CGImage? {
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        draw(ctx)
        NSGraphicsContext.restoreGraphicsState()
        return ctx.makeImage()
    }

    /// Small dark text on a light pill, its top-left corner at `p`.
    private static func label(_ text: String, at p: CGPoint, fontSize: CGFloat) {
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: fontSize, weight: .semibold),
                                                    .foregroundColor: NSColor(white: 0.15, alpha: 1)]
        let s = NSAttributedString(string: text, attributes: attrs)
        let size = s.size()
        let pill = CGRect(x: p.x, y: p.y - size.height - 4, width: size.width + 12, height: size.height + 4)
        NSColor(white: 0.93, alpha: 0.92).setFill()
        NSBezierPath(roundedRect: pill, xRadius: pill.height / 2, yRadius: pill.height / 2).fill()
        s.draw(at: CGPoint(x: pill.minX + 6, y: pill.minY + 2))
    }

    /// A dark circle (a capsule for longer labels) with a white bold label, its top-left corner at `p`.
    private static func badge(_ text: String, at p: CGPoint, scale: CGFloat) {
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 18 * scale, weight: .bold),
                                                    .foregroundColor: NSColor.white]
        let s = NSAttributedString(string: text, attributes: attrs)
        let size = s.size()
        let d = 34 * scale
        let rect = CGRect(x: p.x, y: p.y - d, width: max(d, size.width + 18 * scale), height: d)
        NSColor(white: 0.12, alpha: 0.92).setFill()
        NSBezierPath(roundedRect: rect, xRadius: d / 2, yRadius: d / 2).fill()
        s.draw(at: CGPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2))
    }
}
