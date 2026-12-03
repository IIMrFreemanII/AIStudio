import AVFoundation
import Foundation
import GraphRuntime
import ImageIO
import MovieCore
import NodesRemote

/// What the 4K upscaler needs to know about a file: its pixel size (and for a clip its length and frame rate).
struct UpscaleMediaInfo {
    var width: Int
    var height: Int
    var isVideo: Bool
    var seconds: Double = 0
    var fps: Double = 0
}

/// "Upscale to 4K" in the full-window viewer: SeedVR2 on the Cloud GPU server (`upscale-image` / `upscale-video`), a
/// cost sheet first, the result saved to the outputs (`upscaled/<name>-4k.<ext>`) and shown in the viewer.
extension AppModel {
    static let upscaleImageExtensions: Set<String> = ["png", "jpg", "jpeg", "heic", "heif", "webp"]
    /// The server refuses longer clips.
    static let upscaleMaxSeconds = 30.5

    private static let upscaleInfoCache = NSCache<NSURL, Box<UpscaleMediaInfo>>()
    private final class Box<T> { let value: T; init(_ v: T) { value = v } }

    /// The file's size by ImageIO, or by the video track (its rotation applied); nil for anything else.
    static func upscaleInfo(_ url: URL) -> UpscaleMediaInfo? {
        if let hit = upscaleInfoCache.object(forKey: url as NSURL) { return hit.value }
        let ext = url.pathExtension.lowercased()
        var info: UpscaleMediaInfo?
        if upscaleImageExtensions.contains(ext) {
            if let source = CGImageSourceCreateWithURL(url as CFURL, nil),
               let p = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
               let w = p[kCGImagePropertyPixelWidth] as? Int, let h = p[kCGImagePropertyPixelHeight] as? Int {
                let turned = [5, 6, 7, 8].contains((p[kCGImagePropertyOrientation] as? Int) ?? 1)
                info = UpscaleMediaInfo(width: turned ? h : w, height: turned ? w : h, isVideo: false)
            }
        } else if PreviewKind.videoExtensions.contains(ext) {
            let asset = AVURLAsset(url: url)
            // Synchronous on purpose (the viewer's button asks while drawing); the answer is cached.
            if let track = asset.tracks(withMediaType: .video).first {
                let r = CGRect(origin: .zero, size: track.naturalSize).applying(track.preferredTransform)
                let seconds = asset.duration.seconds
                info = UpscaleMediaInfo(width: Int(abs(r.width).rounded()), height: Int(abs(r.height).rounded()),
                                        isVideo: true, seconds: seconds.isFinite ? seconds : 0,
                                        fps: Double(track.nominalFrameRate))
            }
        }
        if let info { upscaleInfoCache.setObject(Box(info), forKey: url as NSURL) }
        return info
    }

    /// The 4K size of a file, nil when it isn't an image or clip, or 4K wouldn't make it bigger (or a clip is too long).
    static func upscaleOutputSize(_ url: URL) -> (width: Int, height: Int)? {
        guard let info = upscaleInfo(url), info.width > 0, info.height > 0 else { return nil }
        if info.isVideo, info.seconds > upscaleMaxSeconds { return nil }
        return Upscale.targetSize(width: info.width, height: info.height, target: "4k",
                                  maxLong: info.isVideo ? Upscale.videoMaxLong : Upscale.imageMaxLong)
    }

    func canUpscale(_ url: URL) -> Bool { Self.upscaleOutputSize(url) != nil }

    /// The GPU work of upscaling `url`: output megapixels (a picture), or megapixels × frames (a clip).
    private func upscaleWork(_ url: URL) -> (work: Double, video: Bool)? {
        guard let info = Self.upscaleInfo(url), let size = Self.upscaleOutputSize(url) else { return nil }
        if info.isVideo {
            let fps = info.fps > 0 ? info.fps : 24
            return (MovieShots.work(width: size.width, height: size.height, frames: max(1, Int((info.seconds * fps).rounded()))), true)
        }
        return (Double(size.width * size.height) / 1e6, false)
    }

    /// The cost sheet: one line, the job at its learned (or guessed) time, plus loading when cold and the idle wait.
    func upscaleEstimate(_ url: URL, fast: Bool) async -> CostEstimate {
        let mode = fast ? "Fast (SeedVR2 3B)" : "Quality (SeedVR2 7B)"
        let w = upscaleWork(url)
        let server = connections.gpuServers.first
        if let server { await connections.test(server.id) }
        let info: GPUServerInfo? = server.flatMap {
            if case .gpuOnline(let i)? = connections.status[$0.id] { return i }
            return nil
        }
        let serverTask = (w?.video ?? false) ? "upscale-video" : "upscale-image"
        let timing = GPUTimings.timingTask(serverTask, fast: fast)
        let timings = GPUTimings.load(gpuTimingsURL)
        let idle = Double(info?.idleSeconds ?? 120)
        let t = info?.task(serverTask)
        let price = t?.pricePerSecond ?? t.flatMap { MovieCost.price(gpu: $0.gpu) } ?? 0
        let warm = timings.isWarm(task: serverTask, idleSeconds: idle)
        let seconds = timings.seconds(task: timing, megapixels: w?.work ?? 1)
            + (warm ? 0 : timings.loadSeconds(task: serverTask)) + idle
        let label = "Upscale to 4K · \(mode)"
        var notes = ["A rough figure: the job time is what this model took before (or a first guess), plus loading it when "
                     + "it's cold and the \(Int(idle)) s the GPU stays up after the last job. Billing is per GPU second."]
        if info == nil { notes.append("The GPU server didn't answer, so its prices aren't known.") }
        return CostEstimate(title: "Upscale “\(url.lastPathComponent)” to 4K",
                            lines: [CostEstimate.Line(label: label, count: 1, gpu: t?.gpu ?? "GPU", seconds: seconds,
                                                      usd: seconds * price)],
                            notes: notes)
    }

    /// Asks (always) with the cost sheet, then upscales; the result opens in the viewer in place of the original.
    func upscale(_ url: URL, fast: Bool, source: WelcomeRecents.Open?) {
        guard upscaling[url] == nil, canUpscale(url) else { return }
        upscaling[url] = "Checking the price"
        Task { @MainActor [weak self] in
            guard let self else { return }
            let estimate = await self.upscaleEstimate(url, fast: fast)
            self.upscaling[url] = nil
            self.pendingCostGate = CostGate(estimate: estimate, run: { [weak self] in
                guard let self else { return }
                self.upscaling[url] = "Starting"
                Task { @MainActor in await self.runUpscale(url, fast: fast, source: source) }
            })
        }
    }

    /// Runs the upscale (after the cost sheet said Run) and shows the saved result; failures go to `lastError`.
    func runUpscale(_ url: URL, fast: Bool, source: WelcomeRecents.Open?) async {
        defer { upscaling[url] = nil }
        guard let (work, video) = upscaleWork(url) else { return }
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("upscale-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temp) }
        do {
            let (outputs, jobs) = try await runHeadlessGraph(
                graph: Self.upscaleGraph(url, video: video, fast: fast, temp: temp), title: "Upscale to 4K",
                progress: { [weak self] in self?.upscaling[url] = $0 })
            _ = recordGPUJobs(jobs, work: work)
            guard let made = outputs.first(where: { $0.kind == (video ? .video : .image) })?.url else {
                throw UpscaleError.noOutput
            }
            let result = try upscaleDestination(for: url, ext: made.pathExtension.isEmpty ? (video ? "mp4" : "png") : made.pathExtension)
            try FileManager.default.createDirectory(at: result.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: made, to: result)
            reloadHistory()
            if chatViewer == nil || chatViewer.map({ $0.urls.indices.contains($0.index) && $0.urls[$0.index] == url }) == true {
                chatViewer = ChatViewerItem(urls: [result], index: 0, sources: source.map { [$0] })
            }
        } catch {
            lastError = "Couldn't upscale \(url.lastPathComponent): \(error.localizedDescription)"
        }
    }

    enum UpscaleError: LocalizedError {
        case noOutput
        var errorDescription: String? { "the server returned no result" }
    }

    /// Load → SeedVR2 → Save, the result going to `temp`.
    static func upscaleGraph(_ url: URL, video: Bool, fast: Bool, temp: URL) -> Graph {
        Graph(nodes: [
            GraphNode(id: "source", type: video ? "LoadVideo" : "LoadImage", inputs: ["path": .value(.string(url.path))]),
            GraphNode(id: "upscale", type: video ? "RemoteUpscaleVideo" : "RemoteUpscaleImage", inputs: [
                (video ? "video" : "image"): .link(node: "source", output: video ? "video" : "image"),
                "target": .value(.string("4k")), "fast": .value(.bool(fast)),
            ]),
            GraphNode(id: "save", type: video ? "SaveVideo" : "SaveImage", inputs: [
                (video ? "video" : "image"): .link(node: "upscale", output: video ? "video" : "image"),
                "directory": .value(.string(temp.path)), "filename_prefix": .value(.string("upscaled")),
            ]),
        ])
    }

    /// `outputs/upscaled/<name>-4k.<ext>`, with -2, -3… when it exists.
    func upscaleDestination(for url: URL, ext: String) throws -> URL {
        let out = URL(fileURLWithPath: (outputDirectory as NSString).expandingTildeInPath).appendingPathComponent("upscaled")
        let base = url.deletingPathExtension().lastPathComponent
        var candidate = out.appendingPathComponent("\(base)-4k.\(ext)")
        var n = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = out.appendingPathComponent("\(base)-4k-\(n).\(ext)")
            n += 1
        }
        return candidate
    }
}
