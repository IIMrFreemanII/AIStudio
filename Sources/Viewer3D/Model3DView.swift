import AIStudioLibrary
import AppKit
import AVFoundation
import ImageIO
import MGDesign
import QuickLookThumbnailing
import Render3D
import SwiftUI
import UniformTypeIdentifiers

package enum Model3DViewMode: String, CaseIterable, Identifiable {
    case textured, clay, wireframe, normals
    case baseColor = "base_color", roughness, metallic, occlusion = "ao", uvChecker = "uv_checker"
    package var id: String { rawValue }
    package var title: String {
        switch self {
        case .textured: return "Textured"
        case .clay: return "Clay"
        case .wireframe: return "Wireframe"
        case .normals: return "Normals"
        case .baseColor: return "Base Color"
        case .roughness: return "Roughness"
        case .metallic: return "Metallic"
        case .occlusion: return "AO"
        case .uvChecker: return "UV Checker"
        }
    }
    /// The views in the bars' segmented picker.
    package static let main: [Model3DViewMode] = [.textured, .clay, .wireframe, .normals]
    /// The material views, in the bars' Inspect menu.
    static let inspect: [Model3DViewMode] = [.baseColor, .roughness, .metallic, .occlusion, .uvChecker]
}

/// The "Inspect" menu: material views (base colour, roughness, metallic, AO, UV checker).
package struct Model3DInspectMenu: View {
    @Binding package var mode: Model3DViewMode
    package init(mode: Binding<Model3DViewMode>) { _mode = mode }

    package var body: some View {
        let current = mode
        let binding = $mode
        MGMenuButton("Inspect") {
            for m in Model3DViewMode.inspect {
                MGMenuItem.button(m.title, checked: current == m) { binding.wrappedValue = m }
            }
        }
        .mgHelp("Material views: base colour, roughness, metallic, AO and a UV checker")
    }
}

// MARK: poster

package enum Model3DPoster {
    /// The USDZ to show for `url`: url itself when its extension is "usdz"; else the sibling with extension "usdz"
    /// when it exists; else nil.
    static func usdz(for url: URL) -> URL? {
        if url.pathExtension.lowercased() == "usdz" { return url }
        let sibling = url.deletingPathExtension().appendingPathExtension("usdz")
        return FileManager.default.fileExists(atPath: sibling.path) ? sibling : nil
    }

    /// The file a poster is made from: the GLB when there's one and a renderer, else the USDZ (Quick Look).
    private static func source(_ url: URL) -> URL? {
        if Model3DOffscreen.renderer != nil, let glb = Model3DOffscreen.glb(for: url) { return glb }
        return usdz(for: url)
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [String: CGImage] = [:]
    /// One poster renders at a time, so a grid of thumbnails doesn't load every GLB at once.
    private static let queue = DispatchQueue(label: "aistudio.model3d.poster", qos: .utility)

    private static func key(_ url: URL, _ size: Int) -> String {
        let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?.timeIntervalSince1970 ?? 0
        return "\(url.standardizedFileURL.path)|\(date)|\(size)"
    }

    private static func lookup(_ k: String) -> CGImage? {
        lock.lock(); defer { lock.unlock() }
        return cache[k]
    }

    private static func store(_ image: CGImage, _ k: String) {
        lock.lock(); defer { lock.unlock() }
        cache[k] = image
    }

    /// A poster already made for this file (memory cache keyed by path + modification date), or nil.
    static func cached(_ url: URL) -> CGImage? {
        guard let file = source(url) else { return nil }
        lock.lock(); defer { lock.unlock() }
        return cache[key(file, 512)]
    }

    /// A size×size poster of the model: from its GLB a three-quarter view framing the bounding sphere on a
    /// transparent background (rendered one at a time on the Metal 4 renderer); else, from its USDZ, a Quick Look
    /// thumbnail. Caches it. nil when there's neither or loading fails.
    package static func image(for url: URL, size: Int = 512) async -> CGImage? {
        guard let file = source(url) else { return nil }
        let k = key(file, size)
        if let hit = lookup(k) { return hit }
        let image: CGImage?
        if file.pathExtension.lowercased() == "glb" {
            image = await withCheckedContinuation { (cont: CheckedContinuation<CGImage?, Never>) in
                queue.async { cont.resume(returning: render(file, size: size)) }
            }
        } else {
            let request = QLThumbnailGenerator.Request(fileAt: file, size: CGSize(width: size, height: size), scale: 1,
                                                       representationTypes: .thumbnail)
            image = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).cgImage
        }
        if let image { store(image, k) }
        return image
    }

    private static func render(_ glb: URL, size: Int) -> CGImage? {
        guard let renderer = Model3DOffscreen.renderer, let (gpu, bounds) = try? Model3DOffscreen.load(glb) else { return nil }
        return try? renderer.render(gpu, camera: Camera3D.framing(bounds), width: size, height: size,
                                    settings: Model3DOffscreen.settings(.textured))
    }
}

// MARK: thumbnail

/// A thumbnail: the poster, aspect-fit; while rendering (or when there's no model file) a cube placeholder.
package struct Model3DThumb: View {
    package let url: URL
    package init(url: URL) { self.url = url }
    @State private var poster: CGImage?

    package var body: some View {
        Rectangle().fill(MG.fill)
            .overlay {
                if let poster {
                    Image(decorative: poster, scale: 1).resizable().aspectRatio(contentMode: .fit).padding(4)
                } else {
                    Image(systemName: "cube").font(.system(size: 22, weight: .light)).foregroundStyle(MG.tertiaryLabel)
                }
            }
            .task(id: url) {
                poster = Model3DPoster.cached(url)
                if poster == nil { poster = await Model3DPoster.image(for: url) }
            }
    }
}

// MARK: viewer

package struct Model3DView: View {
    let url: URL
    var controls: Bool = true

    package init(url: URL, controls: Bool = true) { self.url = url; self.controls = controls }

    @Environment(MGPresenter.self) private var presenter: MGPresenter?
    @State private var live: LiveModel3D?
    @State private var loading = true
    @State private var mode: Model3DViewMode = .textured
    /// What the bar's status shows while a render job runs ("Turntable 40%", "Rendering still…").
    @State private var job: String?
    @State private var handle = Model3DViewHandle()
    @State private var lighting = Model3DLighting()
    /// Ray-tracing refinement of the live view while it runs (done, target); nil when finished.
    @State private var refine: (done: Int, target: Int)?

    private var usdz: URL? { Model3DPoster.usdz(for: url) }
    private var glb: URL? { Model3DOffscreen.glb(for: url) }

    private var wantsLive: Bool { glb != nil && RenderDevice.shared != nil }

    package var body: some View {
        if usdz != nil || glb != nil {
            VStack(spacing: 0) {
                ZStack {
                    if let live {
                        Model3DLiveView(model: live, mode: mode, handle: handle, lighting: lighting) { done, target in
                            let next: (done: Int, target: Int)? = done < target ? (done, target) : nil
                            if refine?.done != next?.done || refine?.target != next?.target { refine = next }
                        }
                    } else if glb != nil && RenderDevice.shared == nil {
                        MGEmptyState(symbol: "exclamationmark.triangle", title: "3D needs Apple silicon",
                                     message: Model3DOffscreen.unsupported)
                    } else if glb == nil {
                        MGEmptyState(symbol: "cube", title: "No GLB for this model",
                                     message: "Open the USDZ to see it in Quick Look.")
                    }
                    if loading && wantsLive { ProgressView().controlSize(.small) }
                    if !loading && live == nil && wantsLive {
                        MGEmptyState(symbol: "exclamationmark.triangle", title: "Couldn't load the model",
                                     message: "\((glb ?? usdz)?.lastPathComponent ?? url.lastPathComponent) can't be read.")
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                if controls { bar }
            }
            .task(id: url) {
                loading = true
                live = nil
                if wantsLive, let glb { live = await Model3DLiveCache.load(glb) }
                loading = false
            }
        } else {
            VStack(spacing: 0) {
                MGEmptyState(symbol: "cube", title: "No model to show",
                             message: "This model has no GLB or USDZ beside it.")
                if controls {
                    HStack { Spacer(); revealButton }.padding(8)
                }
            }
        }
    }

    private var revealButton: some View {
        Button { NSWorkspace.shared.activateFileViewerSelecting([url]) } label: { Image(systemName: "folder") }
            .buttonStyle(.mg(.bordered)).controlSize(.small).mgHelp("Show in Finder")
    }

    private var bar: some View {
        HStack(spacing: 10) {
            MGSegmentedPicker(selection: $mode, options: Model3DViewMode.main.map { ($0, $0.title) })
                .frame(width: 280)
            Model3DInspectMenu(mode: $mode)
            if let job {
                Text(job).font(.mgCallout).foregroundStyle(MG.secondaryLabel).lineLimit(1)
            } else if let refine {
                Text("Ray tracing \(refine.done)/\(refine.target)")
                    .font(.mgCallout).foregroundStyle(MG.secondaryLabel).lineLimit(1)
            } else if let live {
                Text("\(live.faces.formatted()) faces · \(live.vertices.formatted()) vertices")
                    .font(.mgCallout).foregroundStyle(MG.secondaryLabel).lineLimit(1)
            }
            Spacer(minLength: 8)
            Group {
                Model3DLightingMenu(lighting: $lighting)
                MGMenuButton("Render") {
                    MGMenuItem.button("Still · PNG 2048 px…") { exportStill(2048, .png) }
                    MGMenuItem.button("Still · PNG 4096 px…") { exportStill(4096, .png) }
                    MGMenuItem.button("Still · EXR 2048 px (HDR)…") { exportStill(2048, .exr) }
                    MGMenuItem.divider
                    MGMenuItem.button("Turntable · 1024 px…") { exportTurntable(1024) }
                    MGMenuItem.button("Turntable · 2160 px…") { exportTurntable(2160) }
                }
                .disabled(job != nil || live == nil)
                .mgHelp("Save a picture of the model as it is shown, or a 4 second MP4 of it turning around")
                if let glb {
                    Button("Export GLB…") { save(glb, type: UTType(filenameExtension: "glb")) }
                }
                if let usdz {
                    Button("Export USDZ…") { save(usdz, type: .usdz) }
                    Button("Open USDZ") { NSWorkspace.shared.open(usdz) }
                        .mgHelp("Open in Preview / Quick Look")
                }
                revealButton
            }
            .buttonStyle(.mg(.bordered)).controlSize(.small)
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(MG.barOverContent)
        .overlay(alignment: .top) { Rectangle().fill(MG.separator).frame(height: 1) }
    }

    // MARK: actions

    private func fail(_ title: String, _ error: Error) {
        if let presenter {
            presenter.alert(title, message: "\(error.localizedDescription)", actions: [MGAlertAction(label: "OK")])
        } else {
            let alert = NSAlert()
            alert.messageText = title
            alert.informativeText = "\(error.localizedDescription)"
            alert.runModal()
        }
    }

    private func save(_ source: URL, type: UTType?) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = source.lastPathComponent
        if let type { panel.allowedContentTypes = [type] }
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        do {
            if FileManager.default.fileExists(atPath: dest.path) { try FileManager.default.removeItem(at: dest) }
            try FileManager.default.copyItem(at: source, to: dest)
        } catch {
            fail("Couldn't save \(dest.lastPathComponent)", error)
        }
    }

    /// A still of the model from the viewer's camera, its long side `px`.
    private func exportStill(_ px: Int, _ format: Model3DStill.Format) {
        guard let glb, let camera = handle.camera else { return }
        let (width, height) = Model3DStill.size(long: px, aspect: handle.aspect)
        let panel = NSSavePanel()
        let ext = format == .png ? "png" : "exr"
        if let type = format == .png ? UTType.png : UTType(filenameExtension: "exr") { panel.allowedContentTypes = [type] }
        panel.nameFieldStringValue = url.deletingPathExtension().lastPathComponent + "-still." + ext
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        job = "Rendering still…"
        let mode = mode, lighting = lighting
        Task {
            do {
                try await Task.detached(priority: .userInitiated) {
                    try Model3DStill.export(glb: glb, camera: camera, width: width, height: height, mode: mode,
                                            lighting: lighting, format: format, to: dest)
                }.value
                job = nil
            } catch {
                job = nil
                fail("Couldn't render the still", error)
            }
        }
    }

    private func exportTurntable(_ size: Int) {
        guard let glb else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.mpeg4Movie]
        panel.nameFieldStringValue = url.deletingPathExtension().lastPathComponent + "-turntable.mp4"
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        job = "Turntable 0%"
        let mode = mode, lighting = lighting
        Task {
            do {
                try await Model3DTurntable.export(glb: glb, to: dest, size: size, mode: mode, lighting: lighting) { fraction in
                    Task { @MainActor in job = "Turntable \(Int(fraction * 100))%" }
                }
                job = nil
            } catch {
                job = nil
                fail("Couldn't make the turntable", error)
            }
        }
    }
}

// MARK: still

package enum Model3DStill {
    package enum Format { case png, exr }

    /// Width and height for a picture whose long side is `px` and shape `aspect` (width / height); the short side
    /// rounded to an even number.
    package static func size(long px: Int, aspect: Float) -> (width: Int, height: Int) {
        let a = aspect > 0 ? aspect : 1
        func even(_ v: Float) -> Int { max(2, Int((v / 2).rounded()) * 2) }
        return a >= 1 ? (px, even(Float(px) / a)) : (even(Float(px) * a), px)
    }

    /// Renders the model from `camera` onto a transparent background and writes a PNG, or an EXR with the linear
    /// scene colour. Blocking: call off the main thread.
    package static func export(glb: URL, camera: Camera3D, width: Int, height: Int, mode: Model3DViewMode,
                       lighting: Model3DLighting = .init(), samples: Int = 64, format: Format, to dest: URL) throws {
        guard let renderer = Model3DOffscreen.renderer else { throw Model3DOffscreen.Failure(errorDescription: Model3DOffscreen.unsupported) }
        defer { renderer.purgeTargets() }
        let (gpu, _) = try Model3DOffscreen.load(glb)
        let views = [OffscreenView(camera: camera, width: width, height: height)]
        let settings = Model3DOffscreen.settings(mode, lighting: lighting, samples: samples)
        switch format {
        case .png:
            try Model3DOffscreen.render(gpu, views: views, settings: settings) { _, image in
                guard let out = CGImageDestinationCreateWithURL(dest as CFURL, UTType.png.identifier as CFString, 1, nil) else {
                    throw Model3DOffscreen.Failure(errorDescription: "Can't write \(dest.lastPathComponent).")
                }
                CGImageDestinationAddImage(out, image, nil)
                guard CGImageDestinationFinalize(out) else {
                    throw Model3DOffscreen.Failure(errorDescription: "Can't write \(dest.lastPathComponent).")
                }
            }
        case .exr:
            let images = try renderer.renderLinear(gpu, views: views, settings: settings)
            guard let image = images.first else { throw Model3DOffscreen.Failure(errorDescription: "Rendering failed.") }
            try image.writeEXR(to: dest)
        }
    }
}

// MARK: turntable

package enum Model3DTurntable {
    package static let fps = 30
    /// The app's dark surface colour (`MG.contentBackground`, dark).
    package static let background = NSColor(srgbRed: 0.1216, green: 0.1216, blue: 0.1412, alpha: 1)

    /// An MP4 of the model turning once, `size`×`size`, HEVC above 2048 px else H.264. Frames are rendered in
    /// batches (transparent), then drawn over the dark `background` into the writer's pixel buffers.
    package static func export(glb: URL, to dest: URL, size: Int = 1024, seconds: Double = 4, mode: Model3DViewMode = .textured,
                       lighting: Model3DLighting = .init(), shot: CameraShot = CameraShot(),
                       background fill: CGColor = Model3DTurntable.background.cgColor,
                       progress: @escaping @Sendable (Double) -> Void) async throws {
        try await Task.detached(priority: .userInitiated) {
            guard let renderer = Model3DOffscreen.renderer else {
                throw Model3DOffscreen.Failure(errorDescription: Model3DOffscreen.unsupported)
            }
            defer { renderer.purgeTargets() }
            let (gpu, bounds) = try Model3DOffscreen.load(glb)
            let fail = { (text: String) in Model3DOffscreen.Failure(errorDescription: text) }
            if FileManager.default.fileExists(atPath: dest.path) { try FileManager.default.removeItem(at: dest) }
            let writer = try AVAssetWriter(outputURL: dest, fileType: .mp4)
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: size > 2048 ? AVVideoCodecType.hevc : AVVideoCodecType.h264,
                AVVideoWidthKey: size, AVVideoHeightKey: size,
            ])
            input.expectsMediaDataInRealTime = false
            let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: size, kCVPixelBufferHeightKey as String: size,
            ])
            writer.add(input)
            guard writer.startWriting() else { throw writer.error ?? fail("Can't start writing.") }
            writer.startSession(atSourceTime: .zero)

            let total = max(1, Int(seconds * Double(fps)))
            let settings = Model3DOffscreen.settings(mode, lighting: lighting, samples: 16)
            let batch = OffscreenRenderer.batchSize(width: size, height: size, accumulates: settings.rayTracing.enabled)
            let space = CGColorSpace(name: CGColorSpace.sRGB)!
            let backdrop = fill
            let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            let rect = CGRect(x: 0, y: 0, width: size, height: size)
            var views = [OffscreenView](), frames = [CGImage]()
            views.reserveCapacity(batch)
            frames.reserveCapacity(batch)
            do {
                var next = 0
                while next < total {
                    let n = min(batch, total - next)
                    views.removeAll(keepingCapacity: true)
                    frames.removeAll(keepingCapacity: true)
                    for j in 0..<n {
                        let turn = CameraShot(azimuth: shot.azimuth + 360 * Float(next + j) / Float(total),
                                              elevation: shot.elevation, zoom: shot.zoom)
                        views.append(OffscreenView(camera: turn.orbit(bounds).camera, width: size, height: size))
                    }
                    try Model3DOffscreen.render(gpu, views: views, settings: settings) { _, image in frames.append(image) }
                    for frame in frames {
                        while !input.isReadyForMoreMediaData {
                            if writer.status == .failed { throw writer.error ?? fail("Writing failed.") }
                            try await Task.sleep(nanoseconds: 5_000_000)
                        }
                        guard let pool = adaptor.pixelBufferPool else { throw fail("No pixel buffer pool.") }
                        var buffer: CVPixelBuffer?
                        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
                        guard let buffer else { throw fail("No pixel buffer.") }
                        CVPixelBufferLockBaseAddress(buffer, [])
                        if let ctx = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: size, height: size,
                                               bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                               space: space, bitmapInfo: bitmapInfo) {
                            ctx.setFillColor(backdrop)
                            ctx.fill(rect)
                            ctx.draw(frame, in: rect)
                        }
                        CVPixelBufferUnlockBaseAddress(buffer, [])
                        guard adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(next), timescale: CMTimeScale(fps))) else {
                            throw writer.error ?? fail("Writing frame \(next + 1) failed.")
                        }
                        next += 1
                        progress(Double(next) / Double(total))
                    }
                }
            } catch {
                writer.cancelWriting()
                throw error
            }
            input.markAsFinished()
            await writer.finishWriting()
            if writer.status != .completed { throw writer.error ?? fail("Writing failed.") }
        }.value
    }
}
