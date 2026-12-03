import AppKit
import Foundation
import ImageIO
import Render3D
import UniformTypeIdentifiers
import Viewer3D

/// Stills for the object agent: a chosen camera, view and background, written as PNG or EXR, plus the text that
/// describes a view or a camera back to the agent. Blocking functions: call them off the main actor.
package enum Object3DPresent {
    package enum Background: String, CaseIterable, Sendable {
        case transparent, white, dark
        /// nil for transparent.
        package var color: CGColor? {
            switch self {
            case .transparent: return nil
            case .white: return CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
            case .dark: return Model3DTurntable.background.cgColor
            }
        }
    }

    package enum StillCamera: Sendable {
        case shot(CameraShot)
        case camera(Camera3D)
    }

    package struct Still {
        package let file: URL
        package let width: Int
        package let height: Int
        /// What the agent looks at (a PNG's own picture, or a small render for an EXR).
        package let preview: CGImage
        package let seconds: Double
    }

    /// Renders one still of `glb` and writes it to `dest` (PNG, or EXR with the linear scene colour).
    package static func still(glb: URL, camera: StillCamera, width: Int, height: Int, mode: Model3DViewMode,
                      lighting: Model3DLighting, format: Model3DStill.Format, background: Background,
                      to dest: URL) throws -> Still {
        let start = Date()
        guard let renderer = Model3DOffscreen.renderer else { throw Model3DOffscreen.Failure(errorDescription: Model3DOffscreen.unsupported) }
        defer { renderer.purgeTargets() }
        let (gpu, bounds) = try Model3DOffscreen.load(glb)
        let cam: Camera3D
        switch camera {
        case .shot(let s): cam = s.orbit(bounds).camera
        case .camera(let c): cam = c
        }
        try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fail = { (text: String) in Model3DOffscreen.Failure(errorDescription: text) }
        let preview: CGImage
        switch format {
        case .png:
            let settings = Model3DOffscreen.settings(mode, lighting: lighting, samples: 64)
            var picture: CGImage?
            try Model3DOffscreen.render(gpu, views: [OffscreenView(camera: cam, width: width, height: height)],
                                        settings: settings) { _, image in picture = image }
            guard let picture else { throw fail("Rendering failed.") }
            let filled = background.color.flatMap { composite(picture, over: $0) } ?? picture
            try write(filled, png: dest)
            preview = background == .transparent ? (composite(picture, over: Background.white.color!) ?? picture) : filled
        case .exr:
            let settings = Model3DOffscreen.settings(mode, lighting: lighting, samples: 64)
            let images = try renderer.renderLinear(gpu, views: [OffscreenView(camera: cam, width: width, height: height)],
                                                   settings: settings)
            guard let image = images.first else { throw fail("Rendering failed.") }
            try image.writeEXR(to: dest)
            let long = min(768, max(width, height))
            let (pw, ph) = width >= height ? (long, max(2, Int((Float(long) * Float(height) / Float(width) / 2).rounded()) * 2))
                                           : (max(2, Int((Float(long) * Float(width) / Float(height) / 2).rounded()) * 2), long)
            var small: CGImage?
            try Model3DOffscreen.render(gpu, views: [OffscreenView(camera: cam, width: pw, height: ph)],
                                        settings: Model3DOffscreen.settings(mode, lighting: lighting, samples: 16)) { _, image in
                small = image
            }
            guard let small else { throw fail("Rendering the preview failed.") }
            preview = composite(small, over: Background.white.color!) ?? small
        }
        return Still(file: dest, width: width, height: height, preview: preview, seconds: Date().timeIntervalSince(start))
    }

    /// `image` drawn over a flat colour (sRGB, premultiplied).
    private static func composite(_ image: CGImage, over color: CGColor) -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let rect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        ctx.setFillColor(color)
        ctx.fill(rect)
        ctx.draw(image, in: rect)
        return ctx.makeImage()
    }

    private static func write(_ image: CGImage, png dest: URL) throws {
        guard let out = CGImageDestinationCreateWithURL(dest as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw Model3DOffscreen.Failure(errorDescription: "Can't write \(dest.lastPathComponent).")
        }
        CGImageDestinationAddImage(out, image, nil)
        guard CGImageDestinationFinalize(out) else {
            throw Model3DOffscreen.Failure(errorDescription: "Can't write \(dest.lastPathComponent).")
        }
    }

    // MARK: names and sizes

    /// "<base> 1.<ext>", the first number not taken by any file called "<base> <n>.…" in `folder` (so a PNG and an EXR of
    /// the same series never share a number).
    package static func nextFile(in folder: URL, base: String, ext: String) -> URL {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        var n = 1
        while names.contains(where: { $0.hasPrefix("\(base) \(n).") }) { n += 1 }
        return folder.appendingPathComponent("\(base) \(n).\(ext)")
    }

    private static let aspects: [String: Float] = ["1:1": 1, "4:3": 4.0 / 3, "3:2": 1.5, "16:9": 16.0 / 9,
                                                   "3:4": 3.0 / 4, "2:3": 2.0 / 3, "9:16": 9.0 / 16]
    package static let aspectNames = ["1:1", "4:3", "3:2", "16:9", "3:4", "2:3", "9:16"]

    /// Width and height for a picture whose long side is `long`; nil for an aspect that isn't one of the seven.
    package static func aspectSize(long: Int, aspect: String) -> (Int, Int)? {
        guard let a = aspects[aspect] else { return nil }
        let s = Model3DStill.size(long: long, aspect: a)
        return (s.width, s.height)
    }

    // MARK: text

    /// "textured · Studio environment · Studio lights · ground shadow on · ray tracing on · effects: bloom, vignette".
    package static func viewText(_ mode: Model3DViewMode, _ l: Model3DLighting) -> String {
        let supported = RenderDevice.shared?.supportsRayTracing == true
        var effects = [String]()
        if l.depthOfField { effects.append("depth of field") }
        if l.bloom { effects.append("bloom") }
        if l.vignette { effects.append("vignette") }
        return [mode.rawValue, "\(l.environment.title) environment", "\(l.rig.title) lights",
                "ground shadow \(l.ground ? "on" : "off")",
                "ray tracing " + (!supported ? "off (no GPU support)" : (l.rayTracing ? "on" : "off")),
                "effects: " + (effects.isEmpty ? "none" : effects.joined(separator: ", "))].joined(separator: " · ")
    }

    /// "45° around, 15° up, zoom 1.0".
    package static func cameraText(_ s: CameraShot) -> String {
        "\(Int(s.azimuth.rounded()))° around, \(Int(s.elevation.rounded()))° up, zoom \(String(format: "%.1f", s.zoom))"
    }
}
