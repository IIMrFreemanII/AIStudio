import CoreGraphics
import Foundation
import Render3D

/// Offscreen pictures of GLBs on the Metal 4 renderer: posters, stills, turntable frames and the object agent's pictures.
package enum Model3DOffscreen {
    package struct Failure: LocalizedError {
        package let errorDescription: String?
        package init(errorDescription: String?) { self.errorDescription = errorDescription }
    }

    package static let unsupported = "3D rendering needs a Mac with Apple silicon (Metal 4)."

    /// The shared renderer (renders are serialized inside it); nil without a Metal 4 GPU.
    package static let renderer: OffscreenRenderer? = RenderDevice.shared.flatMap { try? OffscreenRenderer(device: $0) }

    /// url itself when it's a .glb, else the sibling .glb when it exists, else nil.
    static func glb(for url: URL) -> URL? {
        if url.pathExtension.lowercased() == "glb" { return url }
        let sibling = url.deletingPathExtension().appendingPathExtension("glb")
        return FileManager.default.fileExists(atPath: sibling.path) ? sibling : nil
    }

    /// A GLB on the GPU: the live viewer cache's copy when it holds this file, else loaded now and not cached.
    /// Blocking: call off the main thread.
    package static func load(_ glb: URL) throws -> (gpu: GPUModel, bounds: Bounds3D) {
        guard let device = RenderDevice.shared, renderer != nil else { throw Failure(errorDescription: unsupported) }
        if let hit = Model3DLiveCache.cached(glb) { return (hit.gpu, hit.bounds) }
        // The underlying error goes into the message (a smoke once failed with only "can't be read").
        let asset: Model3DAsset
        do { asset = try GLTFLoader.load(contentsOf: glb) } catch {
            throw Failure(errorDescription: "\(glb.lastPathComponent) can't be read: \(error.localizedDescription)")
        }
        guard !asset.bounds.isEmpty else { throw Failure(errorDescription: "\(glb.lastPathComponent) has no geometry.") }
        do { return (try GPUModel(asset, device: device), asset.bounds) } catch {
            throw Failure(errorDescription: "\(glb.lastPathComponent) can't go on the GPU: \(error.localizedDescription)")
        }
    }

    /// `samples` is the ray-traced samples per image; 0 keeps ray tracing off (raster only, fast).
    /// `lighting` (studio environment, studio rig and ground by default), transparent background, `mode`'s view mode. Pictures are composited onto their backdrop
    /// with CoreGraphics, so backgrounds are exact colours, untouched by tone mapping.
    package static func settings(_ mode: Model3DViewMode, lighting: Model3DLighting = .init(),
                         samples: Int = 0) -> RenderSettings {
        var s = RenderSettings()
        s.viewMode = mode.renderMode
        lighting.apply(to: &s)
        s.rayTracing.samples = max(samples, 1)
        if samples == 0 { s.rayTracing.enabled = false }
        s.background = .transparent
        return s
    }

    /// Renders `views` in batches sized for the largest view, calling `each(index, image)` in order.
    package static func render(_ gpu: GPUModel, views: [OffscreenView], settings: RenderSettings,
                       each: (Int, CGImage) throws -> Void) throws {
        guard let renderer else { throw Failure(errorDescription: unsupported) }
        guard !views.isEmpty else { return }
        var w = 1, h = 1
        for v in views where v.width * v.height > w * h { w = v.width; h = v.height }
        let batch = OffscreenRenderer.batchSize(width: w, height: h, accumulates: settings.rayTracing.enabled)
        var start = 0
        while start < views.count {
            let end = min(start + batch, views.count)
            let images = try renderer.render(gpu, views: Array(views[start..<end]), settings: settings)
            for (i, image) in images.enumerated() { try each(start + i, image) }
            start = end
        }
    }
}
