import AVFoundation
import Foundation
import GraphRuntime
import ImageIO
import MovieCore
import NodesRemote
import ChatKit

/// What the 4K upscaler needs to know about a file: its pixel size (and for a clip its length and frame rate).
package struct UpscaleMediaInfo {
    package var width: Int
    package var height: Int
    var isVideo: Bool
    var seconds: Double = 0
    var fps: Double = 0
}

/// "Upscale to 4K" in the full-window viewer: SeedVR2 on the Cloud GPU server (`upscale-image` / `upscale-video`), a
/// cost sheet first, the result saved to the outputs (`upscaled/<name>-4k.<ext>`) and shown in the viewer.
extension AppModel {
    static let upscaleImageExtensions: Set<String> = ["png", "jpg", "jpeg", "heic", "heif", "webp"]
    /// The server refuses longer clips.
    package static let upscaleMaxSeconds = 30.5

    private static let upscaleInfoCache = NSCache<NSURL, Box<UpscaleMediaInfo>>()
    private final class Box<T> { let value: T; init(_ v: T) { value = v } }

    /// The file's size by ImageIO, or by the video track (its rotation applied); nil for anything else.
    package static func upscaleInfo(_ url: URL) -> UpscaleMediaInfo? {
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

    /// The size `url` is upscaled to (`target`: "2x", "4x" or "4k"), nil when it isn't an image or clip, or that
    /// wouldn't make it bigger (or a clip is too long).
    package static func upscaleOutputSize(_ url: URL, target: String = "4k") -> (width: Int, height: Int)? {
        guard let info = upscaleInfo(url), info.width > 0, info.height > 0 else { return nil }
        if info.isVideo, info.seconds > upscaleMaxSeconds { return nil }
        return Upscale.targetSize(width: info.width, height: info.height, target: target,
                                  maxLong: info.isVideo ? Upscale.videoMaxLong : Upscale.imageMaxLong)
    }

    package func canUpscale(_ url: URL) -> Bool { Self.upscaleOutputSize(url) != nil }

    /// The GPU work of upscaling `url`: output megapixels (a picture), or megapixels × frames (a clip).
    func upscaleWork(_ url: URL, target: String = "4k") -> (work: Double, video: Bool)? {
        guard let info = Self.upscaleInfo(url), let size = Self.upscaleOutputSize(url, target: target) else { return nil }
        if info.isVideo {
            let fps = info.fps > 0 ? info.fps : 24
            return (MovieShots.work(width: size.width, height: size.height, frames: max(1, Int((info.seconds * fps).rounded()))), true)
        }
        return (Double(size.width * size.height) / 1e6, false)
    }

    static func upscaleModeName(fast: Bool) -> String { fast ? "Fast (SeedVR2 3B)" : "Quality (SeedVR2 7B)" }

    /// What a cost sheet for upscaling needs from the GPU server: its answer (nil when it didn't), the idle wait, the
    /// GPU and its price per second for the task, and the learned job times.
    struct UpscalePricing {
        var info: GPUServerInfo?
        var idle: Double
        var gpu: String
        var price: Double
        var timings: GPUTimings
        var serverTask: String

        /// One job's GPU seconds at its learned (or guessed) time.
        func jobSeconds(fast: Bool, work: Double) -> Double {
            timings.seconds(task: GPUTimings.timingTask(serverTask, fast: fast), megapixels: work)
        }

        /// The model's load when the worker is cold (else 0), and the wait after the last job: both once per run.
        var startAndIdleSeconds: Double {
            (timings.isWarm(task: serverTask, idleSeconds: idle) ? 0 : timings.loadSeconds(task: serverTask)) + idle
        }

        var notes: [String] {
            var notes = ["A rough figure: the job time is what this model took before (or a first guess), plus loading it "
                         + "when it's cold and the \(Int(idle)) s the GPU stays up after the last job. Billing is per GPU second."]
            if info == nil { notes.append("The GPU server didn't answer, so its prices aren't known.") }
            return notes
        }
    }

    /// Asks the GPU server (`serverID`, else the first) about the upscale task `serverTask` ("upscale-image" or
    /// "upscale-video") and gathers the prices and learned times.
    func upscalePricing(serverTask: String, serverID: String? = nil) async -> UpscalePricing {
        let server = connections.gpuServers.first { $0.id == serverID } ?? connections.gpuServers.first
        if let server { await connections.test(server.id) }
        let info: GPUServerInfo? = server.flatMap {
            if case .gpuOnline(let i)? = connections.status[$0.id] { return i }
            return nil
        }
        let t = info?.task(serverTask)
        return UpscalePricing(info: info, idle: Double(info?.idleSeconds ?? 120), gpu: t?.gpu ?? "GPU",
                              price: t?.pricePerSecond ?? t.flatMap { MovieCost.price(gpu: $0.gpu) } ?? 0,
                              timings: GPUTimings.load(gpuTimingsURL), serverTask: serverTask)
    }

    /// The cost sheet: one line, the job at its learned (or guessed) time, plus loading when cold and the idle wait.
    package func upscaleEstimate(_ url: URL, fast: Bool, target: String = "4k") async -> CostEstimate {
        let w = upscaleWork(url, target: target)
        let p = await upscalePricing(serverTask: (w?.video ?? false) ? "upscale-video" : "upscale-image")
        let seconds = p.jobSeconds(fast: fast, work: w?.work ?? 1) + p.startAndIdleSeconds
        let goal = target == "4k" ? "4K" : target.replacingOccurrences(of: "x", with: "×")
        return CostEstimate(title: "Upscale “\(url.lastPathComponent)” to \(goal)",
                            lines: [CostEstimate.Line(label: "Upscale to \(goal) · \(Self.upscaleModeName(fast: fast))",
                                                      count: 1, gpu: p.gpu, seconds: seconds, usd: seconds * p.price)],
                            notes: p.notes)
    }

    /// Asks (always) with the cost sheet, then upscales; the result opens in the viewer in place of the original.
    package func upscale(_ url: URL, fast: Bool, source: WelcomeRecents.Open?) {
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
        do {
            let result = try await upscaleNow(url, fast: fast, target: "4k") { [weak self] in self?.upscaling[url] = $0 }
            if chatViewer == nil || chatViewer.map({ $0.urls.indices.contains($0.index) && $0.urls[$0.index] == url }) == true {
                chatViewer = ChatViewerItem(urls: [result.url], index: 0, sources: source.map { [$0] })
            }
        } catch {
            lastError = "Couldn't upscale \(url.lastPathComponent): \(error.localizedDescription)"
        }
    }

    /// Upscales a picture or clip with no UI (the viewer's button and the Studio agent go through it; the caller has
    /// shown the cost sheet): the result is saved in `outputs/upscaled/` and the history reloaded. `costUSD` is what
    /// the server billed, when it said.
    package func upscaleNow(_ url: URL, fast: Bool, target: String = "4k",
                    progress: @escaping @MainActor (String) -> Void = { _ in }) async throws -> (url: URL, costUSD: Double?) {
        let result = try await upscaleRun(url, fast: fast, target: target, to: nil, progress: progress)
        reloadHistory()
        return result
    }

    /// The upscale itself: Load → SeedVR2 → Save in a temp folder, the job's time learned, the result copied to
    /// `destination` (replacing a file there) or, with none, to `outputs/upscaled/<name>-4k.<ext>`.
    func upscaleRun(_ url: URL, fast: Bool, target: String, to destination: URL?,
                    progress: @escaping @MainActor (String) -> Void = { _ in }) async throws -> (url: URL, costUSD: Double?) {
        guard let (work, video) = upscaleWork(url, target: target) else { throw UpscaleError.unsupported }
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("upscale-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temp) }
        let (outputs, jobs) = try await runHeadlessGraph(
            graph: Self.upscaleGraph(url, video: video, fast: fast, target: target, temp: temp),
            title: "Upscale to \(target == "4k" ? "4K" : target)", progress: progress)
        let cost = recordGPUJobs(jobs, work: work)
        guard let made = outputs.first(where: { $0.kind == (video ? .video : .image) })?.url else {
            throw UpscaleError.noOutput
        }
        let result = try destination ?? upscaleDestination(
            for: url, ext: made.pathExtension.isEmpty ? (video ? "mp4" : "png") : made.pathExtension, target: target)
        try FileManager.default.createDirectory(at: result.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: result)
        try FileManager.default.copyItem(at: made, to: result)
        return (result, cost)
    }

    enum UpscaleError: LocalizedError {
        case noOutput, unsupported
        var errorDescription: String? {
            switch self {
            case .noOutput: "the server returned no result"
            case .unsupported: "it isn't a picture or clip that 4K would make bigger (or the clip is over 30 s)"
            }
        }
    }

    /// Load → SeedVR2 → Save, the result going to `temp`.
    static func upscaleGraph(_ url: URL, video: Bool, fast: Bool, target: String = "4k", temp: URL) -> Graph {
        Graph(nodes: [
            GraphNode(id: "source", type: video ? "LoadVideo" : "LoadImage", inputs: ["path": .value(.string(url.path))]),
            GraphNode(id: "upscale", type: video ? "RemoteUpscaleVideo" : "RemoteUpscaleImage", inputs: [
                (video ? "video" : "image"): .link(node: "source", output: video ? "video" : "image"),
                "target": .value(.string(target)), "fast": .value(.bool(fast)),
            ]),
            GraphNode(id: "save", type: video ? "SaveVideo" : "SaveImage", inputs: [
                (video ? "video" : "image"): .link(node: "upscale", output: video ? "video" : "image"),
                "directory": .value(.string(temp.path)), "filename_prefix": .value(.string("upscaled")),
            ]),
        ])
    }

    /// `outputs/upscaled/<name>-4k.<ext>` (`-2x`, `-4x` for those targets), with -2, -3… when it exists.
    func upscaleDestination(for url: URL, ext: String, target: String = "4k") throws -> URL {
        let out = URL(fileURLWithPath: (outputDirectory as NSString).expandingTildeInPath).appendingPathComponent("upscaled")
        let base = url.deletingPathExtension().lastPathComponent
        var candidate = out.appendingPathComponent("\(base)-\(target).\(ext)")
        var n = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = out.appendingPathComponent("\(base)-\(target)-\(n).\(ext)")
            n += 1
        }
        return candidate
    }
}
