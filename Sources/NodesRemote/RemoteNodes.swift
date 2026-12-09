import CoreGraphics
import Foundation
import GraphRuntime
import ImageIO
import MLX
import AIStudioProtocol
import MLXDiffusionCore
import NodesStandard

/// Nodes that run a model on a GPU server (server/gpu: Modal or a GPU box) and hand back ordinary images, video and
/// audio, so they mix with local nodes (a cloud Wan clip → local Save Video, a cloud song → local Mix Audio…).
public enum RemoteNodes {
    public static let all: [NodeImplementation.Type] = [
        RemoteWanTextToVideoNode.self, RemoteWanImageToVideoNode.self, RemoteWanSpeechToVideoNode.self,
        RemoteLongCatAvatarNode.self, RemoteInfiniteTalkNode.self, RemoteWanAnimateNode.self, RemoteFluxNode.self, RemoteQwenImageNode.self,
        RemoteQwenImageEditNode.self, RemoteSD35Node.self, RemoteSDXLNode.self, RemoteAnimaNode.self, RemoteChromaNode.self,
        RemoteTextToMusicNode.self, RemoteTextToSoundNode.self, RemoteTextToSpeechNode.self, RemoteBreezeSpeechNode.self, RemoteH3VideoNode.self, RemoteH3ReferencesNode.self, RemoteLTX23Node.self,
        RemoteH3ImageNode.self, RemoteHunyuan3DNode.self, RemoteMeshOpsNode.self,
        RemoteMVAdapterNode.self, RemoteUpscaleImageNode.self, RemoteUpscaleVideoNode.self,
    ]

    /// Nodes that only prepare inputs for the job nodes above (no server, no job of their own).
    public static let helpers: [NodeImplementation.Type] = [RemoteLoRANode.self, PromptEngineNode.self]

    /// The node types that need a GPU server (the app's server picker and presets look for these).
    public static var types: Set<String> { Set(all.map { $0.schema.type }) }

    /// LoRA slots on the server's FLUX, Qwen-Image, SD 3.5 Large, SDXL, Anima, Chroma, Wan 2.2, MiniMax H3 and LTX-2.3 tasks (`lora1` … `lora4`).
    public static let maxFluxLoRAs = 4

    /// The server task each remote node runs (`/v1/info` describes it: GPU, price, installed).
    public static let taskIDs: [String: String] = [
        "RemoteWanTextToVideo": "wan22-t2v", "RemoteWanImageToVideo": "wan22-i2v",
        "RemoteWanSpeechToVideo": "wan22-s2v", "RemoteLongCatAvatar": "longcat-avatar",
        "RemoteInfiniteTalk": "infinitetalk", "RemoteWanAnimate": "wan-animate2", "RemoteFlux": "flux1-dev",
        "RemoteQwenImage": "qwen-image", "RemoteQwenImageEdit": "qwen-image-edit", "RemoteSD35": "sd35-large", "RemoteSDXL": "sdxl",
        "RemoteAnima": "anima", "RemoteChroma": "chroma",
        "RemoteTextToMusic": "ace-step-xl", "RemoteTextToSound": "stable-audio-3", "RemoteTextToSpeech": "qwen3-tts", "RemoteBreezeSpeech": "breeze-tts", "RemoteH3Video": "h3-video", "RemoteH3References": "h3-references",
        "RemoteLTX23": "ltx23-video",
        "RemoteH3Image": "h3-image", "RemoteHunyuan3D": "hunyuan3d",
        "RemoteMeshOps": "mesh-ops", "RemoteMVAdapter": "mv-adapter",
        "RemoteUpscaleImage": "upscale-image", "RemoteUpscaleVideo": "upscale-video",
    ]

    public static func taskID(forNodeType type: String) -> String? { taskIDs[type] }

    /// Qwen3-TTS's built-in voices (the server's `/v1/info` has the authoritative list) and "designed": a voice
    /// made from the description.
    public static let speechVoices = ["Ryan", "Aiden", "Vivian", "Serena", "Uncle_Fu", "Dylan", "Eric", "Ono_Anna",
                                      "Sohee", "designed"]
    public static let speechLanguages = ["Auto", "English", "Chinese", "Japanese", "Korean", "German", "French",
                                         "Russian", "Portuguese", "Spanish", "Italian"]

    /// The standard nodes plus the remote ones.
    public static func makeRegistry() -> NodeRegistry {
        let r = StandardNodes.makeRegistry()
        r.register(all)
        r.register(helpers)
        return r
    }

    /// The library family each cloud image, Wan 2.2 and MiniMax H3 node's `model` and LoRAs come from.
    public static let libraryFamilies: [String: String] = [
        "RemoteFlux": "flux.1", "RemoteQwenImage": "qwen-image", "RemoteSD35": "sd3.5-large", "RemoteSDXL": "sdxl",
        "RemoteAnima": "anima", "RemoteChroma": "chroma", "RemoteWanTextToVideo": "wan-2.2-t2v", "RemoteWanImageToVideo": "wan-2.2-i2v",
        "RemoteH3Video": "minimax-h3", "RemoteH3References": "minimax-h3-ref", "RemoteH3Image": "minimax-h3-image",
        "RemoteLTX23": "ltx-2.3",
    ]

    /// The base model's name in a cloud node's `model` menu.
    public static func baseTitle(family: String) -> String {
        switch family {
        case "qwen-image": return "Qwen-Image (base)"
        case "sdxl": return "SDXL 1.0 (base)"
        case "anima": return "Anima (base)"
        case "chroma": return "Chroma1-HD (base)"
        case "sd3.5-large": return "SD 3.5 Large (base)"
        case "wan-2.2-t2v": return "Wan 2.2 T2V (base)"
        case "wan-2.2-i2v": return "Wan 2.2 I2V (base)"
        case "minimax-h3", "minimax-h3-ref": return "MiniMax H3 (base)"
        case "ltx-2.3": return "LTX-2.3 (base)"
        default: return "FLUX.1 dev (base)"
        }
    }

    /// The samplers the SDXL task offers.
    public static let sdxlSamplers = ["dpmpp-2m-karras", "euler-a", "euler"]

    /// The `server` input every remote node has: a GPU server's id (empty: the first one).
    static let serverInput = InputSpec("server", .string, default: .string(""))
}

public enum RemoteNodeError: Error, CustomStringConvertible {
    case noServer(String)
    case taskMissing(String, String)
    case noLoRAFile
    case loraMissing(String)
    case tooManyLoRAs(Int)
    case fetchFailed(String, String)
    case wrongResult(String)
    public var description: String {
        switch self {
        case .noLoRAFile: return "Pick a LoRA in the LoRA (Cloud GPU) node's menu (or add one: Models window › Add from Link)"
        case .loraMissing(let path): return "LoRA file not found: \(path)"
        case .wrongResult(let kind): return "the server returned \(kind), not a 3D model"
        case .fetchFailed(let name, let why): return "The server couldn't download \(name): \(why)"
        case .tooManyLoRAs(let n):
            return "\(n) LoRAs: a cloud model node takes up to \(RemoteNodes.maxFluxLoRAs)"

        case .noServer(let id):
            return id.isEmpty ? "No GPU server: add one in the Servers panel (+ › GPU server)"
                : "The GPU server this node uses was removed: pick another in the inspector"
        case .taskMissing(let server, let task):
            return "\(server) can't run \(task) yet: run its download step (see docs/remote-server.md)"
        }
    }
}

/// Runs one job and returns the downloaded result file.
func runRemoteJob(task: String, params: [String: Any], images: [String: MLXArray] = [:],
                  audios: [String: AudioClip] = [:], videos: [String: VideoClip] = [:], files: [String: URL] = [:],
                  meshes: [String: URL] = [:], links: [String: LoRARemote] = [:], inputs nodeInputs: NodeInputs,
                  context: ExecutionContext) async throws -> (URL, OutputDescriptor.Kind) {
    let serverID = try nodeInputs.string("server")
    guard let endpoint = RemoteEndpoints.resolve(serverID) else { throw RemoteNodeError.noServer(serverID) }
    let client: GPUJobClient = try await context.resources.get(
        "gpu-client:\(endpoint.id):\(endpoint.baseURL.absoluteString):\(endpoint.token.hashValue)") {
        GPUJobClient(baseURL: endpoint.baseURL, token: endpoint.token)
    }

    // The pictures are encoded here (MLX); everything after is network, so other graphs can use the Mac meanwhile.
    let pngs = try images.mapValues(pngData)
    // Clips go up as MP4: the file they were read from when unchanged (a cloud clip), else encoded here.
    var clips: [String: URL] = [:]
    for (name, clip) in videos {
        if let source = clip.sourceURL {
            clips[name] = source
        } else {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("upload-\(UUID().uuidString).mp4")
            try await MediaIO.writeVideo(clip, to: url, quality: 0.9)
            clips[name] = url
        }
    }
    return try await RemoteWait.outside {
        try await submitRemoteJob(task: task, params: params, pngs: pngs, audios: audios, clips: clips, files: files,
                                  meshes: meshes, links: links, client: client, endpoint: endpoint, context: context)
    }
}

/// `runRemoteJob` past encoding: uploads, runs the job, downloads its result.
private func submitRemoteJob(task: String, params: [String: Any], pngs: [String: Data], audios: [String: AudioClip],
                             clips: [String: URL], files: [String: URL], meshes: [String: URL], links: [String: LoRARemote], client: GPUJobClient,
                             endpoint: RemoteEndpoints.Endpoint, context: ExecutionContext)
    async throws -> (URL, OutputDescriptor.Kind)
{
    var uploaded: [String: String] = [:]
    if !pngs.isEmpty || !audios.isEmpty || !clips.isEmpty || !files.isEmpty || !meshes.isEmpty {
        context.status("Uploading")
        for (name, png) in pngs {
            uploaded[name] = try await client.upload(png, ext: "png", progress: uploadReporter("image", context))
        }
        for (name, clip) in audios {
            uploaded[name] = try await client.upload(MediaIO.wavData(clip), ext: "wav",
                                                     progress: uploadReporter("audio", context))
        }
        for (name, url) in clips.sorted(by: { $0.key < $1.key }) {
            uploaded[name] = try await client.uploadFile(url, ext: "mp4", progress: uploadReporter("video", context))
        }
        for (name, url) in files.sorted(by: { $0.key < $1.key }) {
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            if size > 50 << 20 { context.status("Checking \(url.lastPathComponent)") }  // hashing: once per file
            uploaded[name] = try await client.uploadFile(url, ext: "lora",
                                                         progress: uploadReporter(url.lastPathComponent, context))
        }
        for (name, url) in meshes.sorted(by: { $0.key < $1.key }) {
            uploaded[name] = try await client.uploadFile(url, ext: url.pathExtension.lowercased(),
                                                         progress: uploadReporter(url.lastPathComponent, context))
        }
    }
    for (name, link) in links.sorted(by: { $0.key < $1.key }) {
        uploaded[name] = try await serverFetch(link, client: client, context: context)
    }
    context.status("Submitting")
    if ProcessInfo.processInfo.environment["AISTUDIO_LOG_JOBS"] != nil {  // debugging: what each job sends
        print("[job] \(task) inputs \(uploaded.keys.sorted()) params \(params.keys.sorted())"); fflush(stdout)
    }
    let job: GPUJob
    do {
        job = try await client.submit(task: task, params: params, inputs: uploaded)
    } catch RemoteClient.ClientError.http(503, let message) {
        throw RemoteNodeError.taskMissing(endpoint.name, message.isEmpty ? task : message)
    }

    let result: GPUJobResult = try await withTaskCancellationHandler {
        try await client.follow(job) { e in
            switch e.kind {
            case .nodeStatus: context.status(e.payload.isEmpty ? nil : e.message)
            case .progress: context.progress(step: Int(e.step), total: Int(e.total))
            case .preview:
                // A CGImage: the app shows it as is (no round trip through an array).
                let image = CGImageSourceCreateWithData(e.payload as CFData, nil)
                    .flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
                context.progress(step: Int(e.step), total: Int(e.total), preview: image)
            default: break
            }
        }
    } onCancel: {
        Task { await client.cancel(job.id) }
    }

    context.status("Downloading result")
    let ext = switch result.output.kind { case .video: "mp4"; case .audio: "wav"; case .image: "png"; case .file: "bin"; case .model3d: "zip" }
    let url = try StandardNodes.previewFolder().appendingPathComponent("remote-\(job.id).\(ext)")
    try await client.downloadResult(job.id, to: url)
    let load = (try? await client.job(job.id))?.loadSeconds ?? 0
    context.status(costLine(gpuSeconds: result.gpuSeconds, loadSeconds: load, cost: result.costUSD))
    RemoteJobLog.post(RemoteJobRecord(task: task, serverID: endpoint.id, width: params["width"] as? Int,
                                      height: params["height"] as? Int, gpuSeconds: result.gpuSeconds,
                                      loadSeconds: load, costUSD: result.costUSD, fast: params["fast"] as? Bool,
                                      fastest: (params["distill"] as? String) == "anyflow2" ? true : nil))
    return (url, result.output.kind)
}

/// A finished Cloud GPU job: what it ran, how long the GPU worked, and what it cost (the server's figures).
public struct RemoteJobRecord: Sendable, Equatable {
    public var task: String
    public var serverID: String
    public var width: Int?
    public var height: Int?
    public var gpuSeconds: Double
    /// Model loading before it, on a cold start (billed too).
    public var loadSeconds: Double
    public var costUSD: Double?
    /// `RemoteJobLog.scope` where the job ran: which of several graphs running at once it belongs to.
    public var scope: UUID?
    /// The job's `fast` setting, for tasks that have one (their fast and full modes take very different times).
    public var fast: Bool?
    /// The job ran H3's Fastest mode (AnyFlow 2.0); nil otherwise.
    public var fastest: Bool?

    public init(task: String, serverID: String, width: Int?, height: Int?, gpuSeconds: Double, loadSeconds: Double,
                costUSD: Double?, fast: Bool? = nil, fastest: Bool? = nil, scope: UUID? = RemoteJobLog.scope) {
        self.scope = scope
        self.fast = fast
        self.fastest = fastest
        self.task = task
        self.serverID = serverID
        self.width = width
        self.height = height
        self.gpuSeconds = gpuSeconds
        self.loadSeconds = loadSeconds
        self.costUSD = costUSD
    }
}

/// Where finished Cloud GPU jobs are announced, for whoever ran the graph (the movie studio adds up its costs and
/// learns how long jobs take). Observers are called on the node's thread.
///
/// Several graphs can run at once: run each inside `RemoteJobLog.$scope.withValue(id)` and observe with that
/// `scope`, and an observer hears only its own graph's jobs. An observer without a scope hears every job.
public enum RemoteJobLog {
    @TaskLocal public static var scope: UUID?

    private static let lock = NSLock()
    nonisolated(unsafe) private static var observers: [UUID: (scope: UUID?, f: @Sendable (RemoteJobRecord) -> Void)] = [:]

    @discardableResult
    public static func observe(scope: UUID? = nil, _ f: @escaping @Sendable (RemoteJobRecord) -> Void) -> UUID {
        let id = UUID()
        lock.withLock { observers[id] = (scope, f) }
        return id
    }

    public static func remove(_ id: UUID) { _ = lock.withLock { observers.removeValue(forKey: id) } }

    public static func post(_ r: RemoteJobRecord) {
        for o in lock.withLock({ Array(observers.values) }) where o.scope == nil || o.scope == r.scope { o.f(r) }
    }
}

/// Lets graphs that run at once take turns with this Mac's side of the work (MLX, the executor's bookkeeping, which
/// aren't safe to run side by side) while their GPU jobs overlap: whoever runs a graph holds `gate` for it, set as
/// `RemoteWait.gate`, and a Cloud GPU node lets go of it while it only waits on the server (upload, the job,
/// download).
public enum RemoteWait {
    @TaskLocal public static var gate: AsyncGate?

    /// Runs `body`, which must not touch MLX, with the caller's gate let go meanwhile (when there is one).
    static func outside<T>(_ body: () async throws -> T) async throws -> T {
        guard let gate else { return try await body() }
        await gate.release()
        do {
            let value = try await body()
            await gate.acquire()
            return value
        } catch {
            await gate.acquire()
            throw error
        }
    }
}

/// A first-come, first-served lock for async code. `acquire` waits even when the task is cancelled, so a holder
/// always gets it back to release.
public actor AsyncGate {
    private var held = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    public init() {}

    public func acquire() async {
        guard held else {
            held = true
            return
        }
        await withCheckedContinuation { waiting.append($0) }
    }

    /// Hands the gate to the next waiter, or frees it.
    public func release() {
        if waiting.isEmpty { held = false } else { waiting.removeFirst().resume() }
    }
}

/// Status lines for an upload ("Uploading 230 / 612 MB · 1.9 MB/s · 3 min left (name)"), at most four a second.
func uploadReporter(_ name: String, _ context: ExecutionContext) -> GPUJobClient.UploadProgressHandler {
    uploadReporter(name) { context.status($0) }
}

public func uploadReporter(_ name: String, status: @escaping @Sendable (String) -> Void) -> GPUJobClient.UploadProgressHandler {
    let box = ReporterBox()
    return { sent, total, start in
        guard total >= 1 << 20 else {  // small files go in a blink: no byte counts
            if sent == start { status("Uploading \(name)") }
            return
        }
        let r = box.reporter(total: total, start: start) {
            TransferReporter(verb: "Uploading", name: name, total: total, start: start, emit: status)
        }
        r.update(sent, force: sent >= total)
    }
}

/// One reporter per upload attempt (a resumed attempt starts its speed over).
final class ReporterBox: @unchecked Sendable {
    private let lock = NSLock()
    private var current: (start: Int64, reporter: TransferReporter)?

    func reporter(total: Int64, start: Int64, make: () -> TransferReporter) -> TransferReporter {
        lock.withLock {
            if let c = current, c.start == start { return c.reporter }
            let r = make()
            current = (start, r)
            return r
        }
    }
}

/// For a link preview: whether the GPU server (`serverID`, empty: the first) could download this LoRA.
public func checkLinkOnServer(_ link: LoRARemote, serverID: String) async -> LoRAAvailability {
    guard let endpoint = RemoteEndpoints.resolve(serverID) else {
        return .unavailable("no GPU server: add one in the Servers panel")
    }
    do {
        let check = try await GPUJobClient(baseURL: endpoint.baseURL, token: endpoint.token)
            .checkLink(url: link.downloadURL, sha256: link.sha256)
        if check.stored { return .stored }
        return check.ok ? .available(withKey: false) : .unavailable(check.error ?? "the server can't download it")
    } catch {
        return .unavailable("\(endpoint.name): \(error)")
    }
}

/// Has the GPU server download a LoRA from its link (at datacenter speed: nothing goes through this Mac), unless
/// it already has the file. Returns its name among the server's uploads.
func serverFetch(_ link: LoRARemote, client: GPUJobClient, context: ExecutionContext) async throws -> String {
    try await serverFetch(link, client: client) { context.status($0) }
}

public func serverFetch(_ link: LoRARemote, client: GPUJobClient,
                        status: @escaping @Sendable (String) -> Void) async throws -> String {
    if let sha = link.sha256, try await client.has(sha + ".lora") { return sha + ".lora" }
    status("Asking the server to download \(link.fileName)")
    var fetch = try await client.fetch(url: link.downloadURL, sha256: link.sha256, bytes: link.bytes)
    let reporter = TransferReporter(verb: "Server downloading", name: link.fileName, total: link.bytes ?? fetch.total,
                                    start: fetch.bytes, emit: status)
    do {
        while fetch.state == "downloading" {
            try await Task.sleep(nanoseconds: 500_000_000)
            fetch = try await client.fetchStatus(fetch.id)
            reporter.update(fetch.bytes)
        }
    } catch {
        await client.cancelFetch(fetch.id)
        throw error
    }
    guard fetch.state == "done", let name = fetch.name else {
        throw RemoteNodeError.fetchFailed(link.fileName, fetch.error ?? fetch.state)
    }
    return name
}

/// "GPU 12.3 s · ≈ $0.014", with the model loading of a cold start when there was one.
func costLine(gpuSeconds: Double, loadSeconds: Double, cost: Double?) -> String {
    var s = String(format: "GPU %.1f s", gpuSeconds)
    if loadSeconds >= 1 { s += String(format: " + %.0f s loading", loadSeconds) }
    if let cost { s += cost < 0.01 ? String(format: " · ≈ $%.4f", cost) : String(format: " · ≈ $%.3f", cost) }
    return s
}

func pngData(_ image: MLXArray) throws -> Data {
    let cg = try ImageArray.cgImage(from: image)
    let data = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else {
        throw CocoaError(.fileWriteUnknown)
    }
    CGImageDestinationAddImage(dest, cg, nil)
    CGImageDestinationFinalize(dest)
    return data as Data
}

func loadImage(_ url: URL) throws -> MLXArray { ImageArray.array(from: try ImageArray.load(url)) }

func loadAudio(_ url: URL) async throws -> AudioClip { try await MediaIO.readAudio(url) }

func loadVideo(_ url: URL) async throws -> VideoClip {
    let clip = try await MediaIO.readVideo(url)
    // Unchanged downstream, Save Video copies this file instead of encoding the frames again.
    return VideoClip(frames: clip.frames, fps: clip.fps, audio: clip.audio, sourceURL: url)
}

// MARK: nodes

private func wanInputs(image: Bool) -> [InputSpec] {
    // Image to video: the first frame, and optionally the frame to end on.
    (image ? [InputSpec("image", .image), InputSpec("last_image", .image, optional: true)] : []) + [
        InputSpec("loras", .cloudLoRAs, optional: true),
        RemoteNodes.serverInput,
        InputSpec("prompt", .string, default: .string(""), widget: .text(multiline: true)),
        InputSpec("negative", .string, default: .string(""), widget: .text(multiline: true)),
        InputSpec("seed", .int, default: .int(0), widget: .seed),
        InputSpec("width", .int, default: .int(832), widget: .number(min: 256, max: 1280, step: 16)),
        InputSpec("height", .int, default: .int(480), widget: .number(min: 256, max: 1280, step: 16)),
        // Frames at 16 fps; Wan wants 4k+1 (81 = 5 s).
        InputSpec("length", .int, default: .int(81), widget: .number(min: 5, max: 121, step: 4)),
        // The Lightning 4-step LoRAs: about 10× fewer GPU seconds.
        InputSpec("fast", .bool, default: .bool(true), widget: .toggle),
        // 0 = automatic (4 with fast, else 40).
        InputSpec("steps", .int, default: .int(0), widget: .number(min: 0, max: 60, step: 1), zeroLabel: "auto"),
        // 0 = automatic (none with fast, else Wan's 4 / 3).
        InputSpec("guidance", .float, default: .double(0), widget: .number(min: 0, max: 10, step: 0.5), zeroLabel: "auto"),
        // A Wan 2.2 fine-tune from the library, installed on the server (empty: Wan 2.2 itself).
        InputSpec("model", .string, default: .string(""), widget: .library("model")),
    ]
}

/// The job's parameters, LoRA files and links.
private func wanJob(_ inputs: NodeInputs, family: String) throws
    -> (params: [String: Any], files: [String: URL], links: [String: LoRARemote]) {
    var params: [String: Any] = [
        "prompt": try inputs.string("prompt"), "negative": try inputs.string("negative"),
        "seed": try inputs.int("seed"), "width": try inputs.int("width"), "height": try inputs.int("height"),
        "length": try inputs.int("length"), "fast": try inputs.bool("fast"), "steps": try inputs.int("steps"),
        "guidance": try inputs.float("guidance"),
    ]
    let model = (try? inputs.string("model")) ?? ""
    params["model"] = model.isEmpty ? "base" : model
    let (files, links) = try CloudLoRA.attach(inputs.optionalObject("loras", as: [CloudLoRA].self) ?? [],
                                              family: family, to: &params)
    return (params, files, links)
}

public struct RemoteWanTextToVideoNode: NodeImplementation {
    public static let schema = NodeSchema(
        type: "RemoteWanTextToVideo", displayName: "Wan 2.2 Text to Video (Cloud GPU)", category: "remote",
        inputs: wanInputs(image: false), outputs: [OutputSpec("video", .video)])
    public init() {}

    public func execute(_ inputs: NodeInputs, context: ExecutionContext) async throws -> [String: Value] {
        let job = try wanJob(inputs, family: "wan-2.2-t2v")
        let (url, _) = try await runRemoteJob(task: "wan22-t2v", params: job.params, files: job.files, links: job.links,
                                              inputs: inputs, context: context)
        return ["video": .object(try await loadVideo(url))]
    }
}

public struct RemoteWanImageToVideoNode: NodeImplementation {
    public static let schema = NodeSchema(
        type: "RemoteWanImageToVideo", displayName: "Wan 2.2 Image to Video (Cloud GPU)", category: "remote",
        inputs: wanInputs(image: true), outputs: [OutputSpec("video", .video)])
    public init() {}

    public func execute(_ inputs: NodeInputs, context: ExecutionContext) async throws -> [String: Value] {
        var images: [String: MLXArray] = ["image": try inputs.object("image")]
        images["last_image"] = inputs.optionalObject("last_image", as: MLXArray.self)
        let job = try wanJob(inputs, family: "wan-2.2-i2v")
        let (url, _) = try await runRemoteJob(task: "wan22-i2v", params: job.params, images: images,
                                              files: job.files, links: job.links, inputs: inputs, context: context)
        return ["video": .object(try await loadVideo(url))]
    }
}

/// Wan 2.2 S2V-14B: a talking clip from a still and a speech recording, lips in sync with the words, as long as the
/// audio (at most about 15 s; the server refuses longer). The clip comes back with the audio in it. 40 steps with
/// guidance by default: several minutes of H100 time per clip.
public struct RemoteWanSpeechToVideoNode: NodeImplementation {
    public static let schema = NodeSchema(
        type: "RemoteWanSpeechToVideo", displayName: "Wan 2.2 Speech to Video (Cloud GPU)", category: "remote",
        inputs: [
            InputSpec("image", .image),
            InputSpec("audio", .audio),
            RemoteNodes.serverInput,
            InputSpec("prompt", .string, default: .string(""), widget: .text(multiline: true)),
            InputSpec("negative", .string, default: .string(""), widget: .text(multiline: true)),
            InputSpec("seed", .int, default: .int(0), widget: .seed),
            InputSpec("width", .int, default: .int(832), widget: .number(min: 256, max: 1280, step: 16)),
            InputSpec("height", .int, default: .int(480), widget: .number(min: 256, max: 1280, step: 16)),
            // 0 = automatic (40).
            InputSpec("steps", .int, default: .int(0), widget: .number(min: 0, max: 60, step: 1), zeroLabel: "auto"),
            // 0 = automatic.
            InputSpec("guidance", .float, default: .double(0), widget: .number(min: 0, max: 10, step: 0.5), zeroLabel: "auto"),
        ],
        outputs: [OutputSpec("video", .video)])
    public init() {}

    public func execute(_ inputs: NodeInputs, context: ExecutionContext) async throws -> [String: Value] {
        let params: [String: Any] = [
            "prompt": try inputs.string("prompt"), "negative": try inputs.string("negative"),
            "seed": try inputs.int("seed"), "width": try inputs.int("width"), "height": try inputs.int("height"),
            "steps": try inputs.int("steps"), "guidance": try inputs.float("guidance"),
        ]
        let images: [String: MLXArray] = ["image": try inputs.object("image")]
        let speech: AudioClip = try inputs.object("audio")
        let audios = ["audio": MediaOps.channels(speech, 1)]
        let (url, _) = try await runRemoteJob(task: "wan22-s2v", params: params, images: images, audios: audios,
                                              inputs: inputs, context: context)
        return ["video": .object(try await loadVideo(url))]
    }
}

/// LongCat-Video-Avatar 1.6 (MIT): a talking clip from a picture and speech, like Wan S2V but distilled to 8 steps,
/// so about a minute of H100 time per clip. A second voice (`audio 2`) makes a two-person scene: `audio` is the
/// left-hand person, `audio 2` the right-hand one, on one timeline (silence in one is the other's turn). Use clean
/// speech: the model hears everything in the recording. The clip is as long as the speech, at 25 fps, with it in.
public struct RemoteLongCatAvatarNode: NodeImplementation {
    public static let schema = NodeSchema(
        type: "RemoteLongCatAvatar", displayName: "LongCat Avatar Talking Video (Cloud GPU)", category: "remote",
        inputs: [
            InputSpec("image", .image),
            InputSpec("audio", .audio),
            InputSpec("audio2", .audio, optional: true),
            RemoteNodes.serverInput,
            InputSpec("prompt", .string, default: .string(""), widget: .text(multiline: true)),
            InputSpec("seed", .int, default: .int(0), widget: .seed),
            // The size follows the picture's shape (832×480 for a wide one at 480p).
            InputSpec("resolution", .string, default: .string("480p"), widget: .choice(["480p", "720p"])),
            // 0 = automatic (8).
            InputSpec("steps", .int, default: .int(0), widget: .number(min: 0, max: 50, step: 1), zeroLabel: "auto"),
        ],
        outputs: [OutputSpec("video", .video)])
    public init() {}

    public func execute(_ inputs: NodeInputs, context: ExecutionContext) async throws -> [String: Value] {
        let params: [String: Any] = [
            "prompt": try inputs.string("prompt"), "seed": try inputs.int("seed"),
            "resolution": try inputs.string("resolution"), "steps": try inputs.int("steps"),
        ]
        let speech: AudioClip = try inputs.object("audio")
        var audios = ["audio": MediaOps.channels(speech, 1)]
        if let second = inputs.optionalObject("audio2", as: AudioClip.self) {
            audios["audio2"] = MediaOps.channels(second, 1)
        }
        let (url, _) = try await runRemoteJob(task: "longcat-avatar", params: params,
                                              images: ["image": try inputs.object("image")], audios: audios,
                                              inputs: inputs, context: context)
        return ["video": .object(try await loadVideo(url))]
    }
}

/// InfiniteTalk (Apache 2.0): dubs a clip, re-syncing the speaker's lips, head and body to new speech while keeping
/// the clip's camera move and look. 4 steps (lightx2v LoRA), about a minute of H100 time for a short clip. The
/// result is as long as the speech (past the clip's end its last frame holds), at 25 fps, with the speech in.
public struct RemoteInfiniteTalkNode: NodeImplementation {
    public static let schema = NodeSchema(
        type: "RemoteInfiniteTalk", displayName: "InfiniteTalk Lip-Sync (Cloud GPU)", category: "remote",
        inputs: [
            InputSpec("video", .video),
            InputSpec("audio", .audio),
            RemoteNodes.serverInput,
            InputSpec("prompt", .string, default: .string(""), widget: .text(multiline: true)),
            InputSpec("seed", .int, default: .int(0), widget: .seed),
            InputSpec("resolution", .string, default: .string("480p"), widget: .choice(["480p", "720p"])),
            // 0 = automatic (4).
            InputSpec("steps", .int, default: .int(0), widget: .number(min: 0, max: 40, step: 1), zeroLabel: "auto"),
            // 0 = automatic (2); higher follows the speech more tightly.
            InputSpec("audio_guidance", .float, default: .double(0),
                      widget: .number(min: 0, max: 10, step: 0.5), zeroLabel: "auto"),
        ],
        outputs: [OutputSpec("video", .video)])
    public init() {}

    public func execute(_ inputs: NodeInputs, context: ExecutionContext) async throws -> [String: Value] {
        let params: [String: Any] = [
            "prompt": try inputs.string("prompt"), "seed": try inputs.int("seed"),
            "resolution": try inputs.string("resolution"), "steps": try inputs.int("steps"),
            "audio_guidance": try inputs.float("audio_guidance"),
        ]
        let speech: AudioClip = try inputs.object("audio")
        let (url, _) = try await runRemoteJob(task: "infinitetalk", params: params,
                                              audios: ["audio": MediaOps.channels(speech, 1)],
                                              videos: ["video": try inputs.object("video")], inputs: inputs,
                                              context: context)
        return ["video": .object(try await loadVideo(url))]
    }
}

/// Wan-Animate-2 (Apache 2.0): the picture's character moving as the person in the video moves, expressions included,
/// in the picture's scene. The clip is cut to start … start + seconds; 10 steps, 24 fps, about 2.5 minutes of H200 time
/// for 5 s. The clip's sound stays on the result, and its colours are matched to the picture. With "keep background"
/// it runs Wan-Animate v1's replacement instead (`wan-animate-replace`, 20 steps, 30 fps): the person in the video
/// becomes the picture's character, and the video's own background and lighting stay.
public struct RemoteWanAnimateNode: NodeImplementation {
    public static let schema = NodeSchema(
        type: "RemoteWanAnimate", displayName: "Wan Animate: Copy Motion (Cloud GPU)", category: "remote",
        inputs: [
            InputSpec("image", .image),
            InputSpec("video", .video),
            RemoteNodes.serverInput,
            // The character's look; the scene is the background (empty: as in the picture).
            InputSpec("prompt", .string, default: .string(""), widget: .text(multiline: true)),
            InputSpec("scene", .string, default: .string(""), widget: .text(multiline: false)),
            InputSpec("seed", .int, default: .int(0), widget: .seed),
            InputSpec("seconds", .float, default: .double(5), widget: .number(min: 1, max: 15, step: 0.5)),
            InputSpec("start", .float, default: .double(0), widget: .number(min: 0, max: 600, step: 0.5)),
            // The size: small (640×800 a picture's shape; 832×480 a video's with keep background) or large.
            InputSpec("area", .string, default: .string("small"), widget: .choice(["small", "large"])),
            // 0 = automatic (10; 20 with keep background).
            InputSpec("steps", .int, default: .int(0), widget: .number(min: 0, max: 40, step: 1), zeroLabel: "auto"),
            InputSpec("keep_background", .bool, default: .bool(false), widget: .toggle),
            InputSpec("keep_audio", .bool, default: .bool(true), widget: .toggle),
            InputSpec("color_match", .bool, default: .bool(true), widget: .toggle),
        ],
        outputs: [OutputSpec("video", .video)])
    public init() {}

    public func execute(_ inputs: NodeInputs, context: ExecutionContext) async throws -> [String: Value] {
        let replace = try inputs.bool("keep_background")
        let large = try inputs.string("area") == "large"
        let steps = try inputs.int("steps")
        var params: [String: Any] = [
            "prompt": try inputs.string("prompt"), "seed": try inputs.int("seed"),
            "seconds": try inputs.float("seconds"), "start": try inputs.float("start"),
            "steps": steps > 0 ? steps : (replace ? 20 : 10), "keep_audio": try inputs.bool("keep_audio"),
        ]
        if replace {
            params["area"] = large ? "1280x720" : "832x480"
        } else {
            params["area"] = large ? "720x1280" : "640x800"
            params["scene"] = try inputs.string("scene")
            params["color_match"] = try inputs.bool("color_match")
        }
        let images: [String: MLXArray] = ["image": try inputs.object("image")]
        let (url, _) = try await runRemoteJob(task: Self.task(keepBackground: replace), params: params, images: images,
                                              videos: ["video": try inputs.object("video")], inputs: inputs,
                                              context: context)
        return ["video": .object(try await loadVideo(url))]
    }

    /// The server task: Wan-Animate-2, or Wan-Animate v1's replacement when the video's background stays.
    public static func task(keepBackground: Bool) -> String { keepBackground ? "wan-animate-replace" : "wan-animate2" }
}

// MARK: LoRAs

/// The socket that carries Cloud GPU LoRAs (a chain of LoRA (Cloud GPU) nodes) to a cloud model.
public extension SocketType {
    static let cloudLoRAs = SocketType("CLOUD_LORAS")
}

/// A LoRA for a cloud model: a file on this Mac (uploaded with the job) or a link the server downloads itself.
public struct CloudLoRA: Sendable, Equatable {
    public enum Source: Sendable, Equatable {
        case file(URL)
        case link(LoRARemote)
    }
    public var source: Source
    public var strength: Double
    /// What Civitai says it was made for ("Flux.1 D", "Qwen"…), checked by the model node it feeds.
    public var baseModel: String? = nil
    /// Wan 2.2: the expert a single file is for (`high` / `low`; nil: both). A link with a companion is a pair.
    public var expert: String? = nil

    /// Refuses a LoRA made for another model family before anything is uploaded or downloaded. (Wan 2.2 T2V and
    /// I2V LoRAs are accepted by either Wan node, and a "MiniMax H3" LoRA by either H3 node.)
    public func checkFits(_ family: String) throws {
        guard let base = baseModel, let f = LoRASources.family(forBaseModel: base) else {
            if let base = baseModel { throw LoRASourceError.wrongBaseModel(base, expected: LoRASources.familyName(family)) }
            return
        }
        if f == family || (f.hasPrefix("wan-2.2") && family.hasPrefix("wan-2.2"))
            || (f.hasPrefix("minimax-h3") && family.hasPrefix("minimax-h3")) { return }
        throw LoRASourceError.wrongBaseModel(base, expected: LoRASources.familyName(family))
    }

    /// The job's `loraN` files and links, and their strengths in `params`.
    public static func attach(_ loras: [CloudLoRA], family: String, to params: inout [String: Any])
        throws -> (files: [String: URL], links: [String: LoRARemote]) {
        guard loras.count <= RemoteNodes.maxFluxLoRAs else { throw RemoteNodeError.tooManyLoRAs(loras.count) }
        var files: [String: URL] = [:]
        var links: [String: LoRARemote] = [:]
        let wan = family.hasPrefix("wan-2.2")
        for (i, lora) in loras.enumerated() {
            try lora.checkFits(family)
            switch lora.source {
            case .file(let url): files["lora\(i + 1)"] = url
            case .link(let remote):
                links["lora\(i + 1)"] = remote
                // A Wan 2.2 pair: the low-noise expert's file goes with it.
                if wan, let low = remote.companionRemote { links["lora\(i + 1)_low"] = low }
            }
            params["lora\(i + 1)_strength"] = lora.strength
            if wan { params["lora\(i + 1)_expert"] = lora.expert ?? "both" }
        }
        return (files, links)
    }
}

/// Adds a LoRA to the LoRAs a Cloud GPU model node (FLUX.1 dev, Qwen-Image, SD 3.5 Large, SDXL, Chroma, Wan 2.2, MiniMax H3) uses. Chain several (up to
/// four) to stack them; the model node refuses ones made for another model. A Wan 2.2 LoRA from Civitai or Hugging
/// Face that comes as a high/low pair goes to each expert; a single file to both, or to the one its name says. `lora` picks it from the library (Models window); `path` (a file) is for graphs saved before the library.
/// A LoRA from a link is downloaded by the GPU server itself; one that only exists on this Mac is uploaded with the
/// job, once. The server keeps both, and a warm GPU keeps them loaded.
public struct RemoteLoRANode: NodeImplementation {
    public static let schema = NodeSchema(
        type: "RemoteLoRA", displayName: "LoRA (Cloud GPU)", category: "remote",
        inputs: [
            InputSpec("loras", .cloudLoRAs, optional: true),
            InputSpec("lora", .string, default: .string(""), widget: .library("lora")),
            InputSpec("path", .string, default: .string(""), widget: .filePath),
            InputSpec("strength", .float, default: .double(1), widget: .number(min: -2, max: 2, step: 0.05)),
        ],
        outputs: [OutputSpec("loras", .cloudLoRAs)])
    public init() {}

    public func execute(_ inputs: NodeInputs, context: ExecutionContext) async throws -> [String: Value] {
        var loras = inputs.optionalObject("loras", as: [CloudLoRA].self) ?? []
        let strength = try inputs.float("strength")
        guard strength != 0 else { return ["loras": .object(loras)] }
        let id = (try? inputs.string("lora")) ?? ""
        if !id.isEmpty {
            loras.append(try Self.library(id, strength: strength))
            if let item = Library.item(id) { context.status(StandardNodes.loraSummary(item)) }
        } else {
            let path = try inputs.string("path")
            guard !path.isEmpty else { throw RemoteNodeError.noLoRAFile }
            let url = try StandardNodes.loraFile(path)
            guard FileManager.default.fileExists(atPath: url.path) else { throw RemoteNodeError.loraMissing(url.path) }
            loras.append(CloudLoRA(source: .file(url), strength: strength))
        }
        return ["loras": .object(loras)]
    }
}

extension RemoteLoRANode {
    /// A library LoRA as the job nodes take it: its link (downloaded by the server) or its file on this Mac.
    public static func library(_ id: String, strength: Double) throws -> CloudLoRA {
        guard let item = Library.item(id) else { throw LibraryError.missing(id) }
        if let source = item.source {
            return CloudLoRA(source: .link(source), strength: strength, baseModel: item.baseModel,
                             expert: source.companion == nil ? source.expert : nil)
        }
        if let url = Library.localURL(item) { return CloudLoRA(source: .file(url), strength: strength, baseModel: item.baseModel) }
        throw LibraryError.notOnThisMac(item.title)
    }
}

public struct RemoteFluxNode: NodeImplementation {
    public static let schema = NodeSchema(
        type: "RemoteFlux", displayName: "FLUX.1 dev (Cloud GPU)", category: "remote",
        inputs: [
            InputSpec("loras", .cloudLoRAs, optional: true),
            RemoteNodes.serverInput,
            InputSpec("prompt", .string, default: .string(""), widget: .text(multiline: true)),
            InputSpec("seed", .int, default: .int(0), widget: .seed),
            InputSpec("width", .int, default: .int(1024), widget: .number(min: 256, max: 2048, step: 16)),
            InputSpec("height", .int, default: .int(1024), widget: .number(min: 256, max: 2048, step: 16)),
            InputSpec("steps", .int, default: .int(28), widget: .number(min: 1, max: 60, step: 1)),
            InputSpec("guidance", .float, default: .double(3.5), widget: .number(min: 0, max: 10, step: 0.5)),
            // A FLUX.1 dev fine-tune from the library, installed on the server (empty: FLUX.1 dev itself).
            InputSpec("model", .string, default: .string(""), widget: .library("model")),
        ],
        outputs: [OutputSpec("image", .image)])
    public init() {}

    public func execute(_ inputs: NodeInputs, context: ExecutionContext) async throws -> [String: Value] {
        var params: [String: Any] = [
            "prompt": try inputs.string("prompt"), "seed": try inputs.int("seed"), "width": try inputs.int("width"),
            "height": try inputs.int("height"), "steps": try inputs.int("steps"), "guidance": try inputs.float("guidance"),
        ]
        let model = (try? inputs.string("model")) ?? ""
        params["model"] = model.isEmpty ? "base" : model
        let (files, links) = try CloudLoRA.attach(inputs.optionalObject("loras", as: [CloudLoRA].self) ?? [],
                                                  family: "flux.1", to: &params)
        let (url, _) = try await runRemoteJob(task: "flux1-dev", params: params, files: files, links: links,
                                              inputs: inputs, context: context)
        return ["image": .object(try loadImage(url))]
    }
}

/// Qwen-Image, the original 20B model (strong at text in images and at following long prompts), on a GPU server.
/// `fast` uses its Lightning 8-step LoRA without guidance; the negative prompt needs `cfg` above 1 (the full
/// model's default, 4), which doubles the GPU time per step.
public struct RemoteQwenImageNode: NodeImplementation {
    public static let schema = NodeSchema(
        type: "RemoteQwenImage", displayName: "Qwen-Image (Cloud GPU)", category: "remote",
        inputs: [
            InputSpec("loras", .cloudLoRAs, optional: true),
            RemoteNodes.serverInput,
            InputSpec("prompt", .string, default: .string(""), widget: .text(multiline: true)),
            InputSpec("negative", .string, default: .string(""), widget: .text(multiline: true)),
            InputSpec("seed", .int, default: .int(0), widget: .seed),
            // Its training sizes: 1328², 1664×928, 1472×1140, 1584×1056 (and portrait).
            InputSpec("width", .int, default: .int(1328), widget: .number(min: 256, max: 2048, step: 16)),
            InputSpec("height", .int, default: .int(1328), widget: .number(min: 256, max: 2048, step: 16)),
            // The Lightning 8-step LoRA: about 6× fewer GPU seconds.
            InputSpec("fast", .bool, default: .bool(true), widget: .toggle),
            // 0 = automatic (8 with fast, else 50).
            InputSpec("steps", .int, default: .int(0), widget: .number(min: 0, max: 100, step: 1), zeroLabel: "auto"),
            // True classifier-free guidance; 0 = automatic (1, none, with fast, else 4).
            InputSpec("cfg", .float, default: .double(0), widget: .number(min: 0, max: 10, step: 0.5), zeroLabel: "auto"),
            // A Qwen-Image fine-tune from the library, installed on the server (empty: Qwen-Image itself).
            InputSpec("model", .string, default: .string(""), widget: .library("model")),
        ],
        outputs: [OutputSpec("image", .image)])
    public init() {}

    public func execute(_ inputs: NodeInputs, context: ExecutionContext) async throws -> [String: Value] {
        var params: [String: Any] = [
            "prompt": try inputs.string("prompt"), "negative": try inputs.string("negative"),
            "seed": try inputs.int("seed"), "width": try inputs.int("width"), "height": try inputs.int("height"),
            "fast": try inputs.bool("fast"), "steps": try inputs.int("steps"), "cfg": try inputs.float("cfg"),
        ]
        let model = (try? inputs.string("model")) ?? ""
        params["model"] = model.isEmpty ? "base" : model
        let (files, links) = try CloudLoRA.attach(inputs.optionalObject("loras", as: [CloudLoRA].self) ?? [],
                                                  family: "qwen-image", to: &params)
        let (url, _) = try await runRemoteJob(task: "qwen-image", params: params, files: files, links: links,
                                              inputs: inputs, context: context)
        return ["image": .object(try loadImage(url))]
    }
}

/// Qwen-Image-Edit 2511 on a GPU server: a new picture from an instruction and one to three pictures ("picture 1 is
/// the woman, picture 2 the room: she sits by the window"). The movie studio makes its keyframes with it from the
/// cast's reference sheets. Width and height 0 keep picture 1's shape at about a megapixel.
public struct RemoteQwenImageEditNode: NodeImplementation {
    public static let pictures = ["image1", "image2", "image3"]

    public static let schema = NodeSchema(
        type: "RemoteQwenImageEdit", displayName: "Qwen-Image-Edit (Cloud GPU)", category: "remote",
        inputs: [
            InputSpec("image1", .image),
            InputSpec("image2", .image, optional: true),
            InputSpec("image3", .image, optional: true),
            RemoteNodes.serverInput,
            InputSpec("prompt", .string, default: .string(""), widget: .text(multiline: true)),
            InputSpec("negative", .string, default: .string(""), widget: .text(multiline: true)),
            InputSpec("seed", .int, default: .int(0), widget: .seed),
            InputSpec("width", .int, default: .int(0), widget: .number(min: 0, max: 2048, step: 16), zeroLabel: "auto"),
            InputSpec("height", .int, default: .int(0), widget: .number(min: 0, max: 2048, step: 16), zeroLabel: "auto"),
            // The Lightning 8-step LoRA: about 10× fewer GPU seconds.
            InputSpec("fast", .bool, default: .bool(true), widget: .toggle),
            // 0 = automatic (8 with fast, else 40).
            InputSpec("steps", .int, default: .int(0), widget: .number(min: 0, max: 100, step: 1), zeroLabel: "auto"),
            // True classifier-free guidance; 0 = automatic (1, none, with fast, else 4).
            InputSpec("cfg", .float, default: .double(0), widget: .number(min: 0, max: 10, step: 0.5), zeroLabel: "auto"),
            // fal's multi-angle camera LoRA on the server (0 = off, else its strength); the prompt names the view:
            // "<sks> back view eye-level shot medium shot".
            InputSpec("angles", .float, default: .double(0), widget: .number(min: 0, max: 2, step: 0.1), zeroLabel: "off"),
        ],
        outputs: [OutputSpec("image", .image)])
    public init() {}

    public func execute(_ inputs: NodeInputs, context: ExecutionContext) async throws -> [String: Value] {
        var images: [String: MLXArray] = ["image1": try inputs.object("image1")]
        for name in Self.pictures.dropFirst() {
            if let image = inputs.optionalObject(name, as: MLXArray.self) { images[name] = image }
        }
        let params: [String: Any] = [
            "prompt": try inputs.string("prompt"), "negative": try inputs.string("negative"),
            "seed": try inputs.int("seed"), "width": try inputs.int("width"), "height": try inputs.int("height"),
            "fast": try inputs.bool("fast"), "steps": try inputs.int("steps"), "cfg": try inputs.float("cfg"),
            "angles": try inputs.float("angles"),
        ]
        let (url, _) = try await runRemoteJob(task: "qwen-image-edit", params: params, images: images, inputs: inputs,
                                              context: context)
        return ["image": .object(try loadImage(url))]
    }
}

/// Stable Diffusion 3.5 Large on a GPU server. `fast` runs its Large Turbo (4 steps, no guidance); the negative
/// prompt needs `guidance` above 1 (the full model's default, 3.5), which doubles the GPU time per step.
public struct RemoteSD35Node: NodeImplementation {
    public static let schema = NodeSchema(
        type: "RemoteSD35", displayName: "Stable Diffusion 3.5 Large (Cloud GPU)", category: "remote",
        inputs: [
            InputSpec("loras", .cloudLoRAs, optional: true),
            RemoteNodes.serverInput,
            InputSpec("prompt", .string, default: .string(""), widget: .text(multiline: true)),
            InputSpec("negative", .string, default: .string(""), widget: .text(multiline: true)),
            InputSpec("seed", .int, default: .int(0), widget: .seed),
            InputSpec("width", .int, default: .int(1024), widget: .number(min: 256, max: 2048, step: 16)),
            InputSpec("height", .int, default: .int(1024), widget: .number(min: 256, max: 2048, step: 16)),
            // Large Turbo: 4 steps without guidance.
            InputSpec("fast", .bool, default: .bool(true), widget: .toggle),
            // 0 = automatic (4 with fast, else 28).
            InputSpec("steps", .int, default: .int(0), widget: .number(min: 0, max: 100, step: 1), zeroLabel: "auto"),
            // 0 = automatic (0, none, with fast, else 3.5).
            InputSpec("guidance", .float, default: .double(0), widget: .number(min: 0, max: 20, step: 0.5), zeroLabel: "auto"),
        ],
        outputs: [OutputSpec("image", .image)])
    public init() {}

    public func execute(_ inputs: NodeInputs, context: ExecutionContext) async throws -> [String: Value] {
        var params: [String: Any] = [
            "prompt": try inputs.string("prompt"), "negative": try inputs.string("negative"),
            "seed": try inputs.int("seed"), "width": try inputs.int("width"), "height": try inputs.int("height"),
            "fast": try inputs.bool("fast"), "steps": try inputs.int("steps"), "guidance": try inputs.float("guidance"),
        ]
        let (files, links) = try CloudLoRA.attach(inputs.optionalObject("loras", as: [CloudLoRA].self) ?? [],
                                                  family: "sd3.5-large", to: &params)
        let (url, _) = try await runRemoteJob(task: "sd35-large", params: params, files: files, links: links,
                                              inputs: inputs, context: context)
        return ["image": .object(try loadImage(url))]
    }
}

/// SDXL 1.0 on a GPU server, or an SDXL fine-tune (Juggernaut, Pony, Illustrious…) from the library. A face picture
/// keeps the face (the server's IP-Adapter).
public struct RemoteSDXLNode: NodeImplementation {
    public static let schema = NodeSchema(
        type: "RemoteSDXL", displayName: "SDXL (Cloud GPU)", category: "remote",
        inputs: [
            InputSpec("loras", .cloudLoRAs, optional: true),
            InputSpec("face", .image, optional: true),
            RemoteNodes.serverInput,
            InputSpec("prompt", .string, default: .string(""), widget: .text(multiline: true)),
            InputSpec("negative", .string, default: .string(""), widget: .text(multiline: true)),
            InputSpec("seed", .int, default: .int(0), widget: .seed),
            InputSpec("width", .int, default: .int(1024), widget: .number(min: 512, max: 2048, step: 8)),
            InputSpec("height", .int, default: .int(1024), widget: .number(min: 512, max: 2048, step: 8)),
            InputSpec("steps", .int, default: .int(30), widget: .number(min: 1, max: 100, step: 1)),
            InputSpec("guidance", .float, default: .double(6), widget: .number(min: 0, max: 20, step: 0.5)),
            InputSpec("sampler", .string, default: .string("dpmpp-2m-karras"), widget: .choice(RemoteNodes.sdxlSamplers)),
            // An SDXL fine-tune from the library (Juggernaut, Pony, Illustrious…), installed on the server (empty: SDXL 1.0 itself).
            InputSpec("model", .string, default: .string(""), widget: .library("model")),
            InputSpec("face_strength", .float, default: .double(0.6), widget: .number(min: 0, max: 1, step: 0.05)),
        ],
        outputs: [OutputSpec("image", .image)])
    public init() {}

    public func execute(_ inputs: NodeInputs, context: ExecutionContext) async throws -> [String: Value] {
        var params: [String: Any] = [
            "prompt": try inputs.string("prompt"), "negative": try inputs.string("negative"),
            "seed": try inputs.int("seed"), "width": try inputs.int("width"), "height": try inputs.int("height"),
            "steps": try inputs.int("steps"), "guidance": try inputs.float("guidance"),
            "sampler": try inputs.string("sampler"), "face_strength": try inputs.float("face_strength"),
        ]
        var images: [String: MLXArray] = [:]
        if let face = inputs.optionalObject("face", as: MLXArray.self) { images["face"] = face }
        let model = (try? inputs.string("model")) ?? ""
        params["model"] = model.isEmpty ? "base" : model
        let (files, links) = try CloudLoRA.attach(inputs.optionalObject("loras", as: [CloudLoRA].self) ?? [],
                                                  family: "sdxl", to: &params)
        let (url, _) = try await runRemoteJob(task: "sdxl", params: params, images: images, files: files, links: links,
                                              inputs: inputs, context: context)
        return ["image": .object(try loadImage(url))]
    }
}

/// Anima: a 2B anime text-to-image model (Danbooru-style tags or natural language) on the cloud GPU, or an Anima fine-tune from the library.
public struct RemoteAnimaNode: NodeImplementation {
    public static let schema = NodeSchema(
        type: "RemoteAnima", displayName: "Anima (Cloud GPU)", category: "remote",
        inputs: [
            InputSpec("loras", .cloudLoRAs, optional: true),
            RemoteNodes.serverInput,
            InputSpec("prompt", .string, default: .string(""), widget: .text(multiline: true)),
            InputSpec("negative", .string,
                      default: .string("worst quality, low quality, score_1, score_2, score_3, artist name, blurry, jpeg artifacts, chromatic aberration"),
                      widget: .text(multiline: true)),
            InputSpec("seed", .int, default: .int(0), widget: .seed),
            InputSpec("width", .int, default: .int(1024), widget: .number(min: 512, max: 1536, step: 16)),
            InputSpec("height", .int, default: .int(1024), widget: .number(min: 512, max: 1536, step: 16)),
            InputSpec("steps", .int, default: .int(30), widget: .number(min: 1, max: 80, step: 1)),
            InputSpec("guidance", .float, default: .double(4), widget: .number(min: 1, max: 10, step: 0.5)),
            // An Anima fine-tune from the library, installed on the server (empty: Anima itself).
            InputSpec("model", .string, default: .string(""), widget: .library("model")),
        ],
        outputs: [OutputSpec("image", .image)])
    public init() {}

    public func execute(_ inputs: NodeInputs, context: ExecutionContext) async throws -> [String: Value] {
        var params: [String: Any] = [
            "prompt": try inputs.string("prompt"), "negative": try inputs.string("negative"),
            "seed": try inputs.int("seed"), "width": try inputs.int("width"), "height": try inputs.int("height"),
            "steps": try inputs.int("steps"), "guidance": try inputs.float("guidance"),
        ]
        let model = (try? inputs.string("model")) ?? ""
        params["model"] = model.isEmpty ? "base" : model
        let (files, links) = try CloudLoRA.attach(inputs.optionalObject("loras", as: [CloudLoRA].self) ?? [],
                                                  family: "anima", to: &params)
        let (url, _) = try await runRemoteJob(task: "anima", params: params, images: [:], files: files, links: links,
                                              inputs: inputs, context: context)
        return ["image": .object(try loadImage(url))]
    }
}

/// Chroma1-HD on a GPU server (Flux-based, uncensored), or a Chroma fine-tune from the library. `fast` runs
/// Chroma1-Flash (CFG baked in: few steps, no guidance pass); the negative prompt needs `guidance` above 1 (the full
/// model's default, 3), which doubles the GPU time per step. A face picture keeps the face (the server's FLUX.1
/// IP-Adapter). A fine-tune always runs as full Chroma.
public struct RemoteChromaNode: NodeImplementation {
    public static let schema = NodeSchema(
        type: "RemoteChroma", displayName: "Chroma (Cloud GPU)", category: "remote",
        inputs: [
            InputSpec("loras", .cloudLoRAs, optional: true),
            InputSpec("face", .image, optional: true),
            RemoteNodes.serverInput,
            InputSpec("prompt", .string, default: .string(""), widget: .text(multiline: true)),
            InputSpec("negative", .string, default: .string(""), widget: .text(multiline: true)),
            InputSpec("seed", .int, default: .int(0), widget: .seed),
            InputSpec("width", .int, default: .int(1024), widget: .number(min: 256, max: 2048, step: 16)),
            InputSpec("height", .int, default: .int(1024), widget: .number(min: 256, max: 2048, step: 16)),
            // Chroma1-Flash: 16 steps without guidance.
            InputSpec("fast", .bool, default: .bool(true), widget: .toggle),
            // 0 = automatic (16 with fast, else 40).
            InputSpec("steps", .int, default: .int(0), widget: .number(min: 0, max: 100, step: 1), zeroLabel: "auto"),
            // 0 = automatic (none with fast, else 3).
            InputSpec("guidance", .float, default: .double(0), widget: .number(min: 0, max: 20, step: 0.5), zeroLabel: "auto"),
            // A Chroma fine-tune from the library, installed on the server (empty: Chroma1-HD itself).
            InputSpec("model", .string, default: .string(""), widget: .library("model")),
            InputSpec("face_strength", .float, default: .double(0.6), widget: .number(min: 0, max: 1, step: 0.05)),
        ],
        outputs: [OutputSpec("image", .image)])
    public init() {}

    public func execute(_ inputs: NodeInputs, context: ExecutionContext) async throws -> [String: Value] {
        var params: [String: Any] = [
            "prompt": try inputs.string("prompt"), "negative": try inputs.string("negative"),
            "seed": try inputs.int("seed"), "width": try inputs.int("width"), "height": try inputs.int("height"),
            "fast": try inputs.bool("fast"), "steps": try inputs.int("steps"), "guidance": try inputs.float("guidance"),
            "face_strength": try inputs.float("face_strength"),
        ]
        var images: [String: MLXArray] = [:]
        if let face = inputs.optionalObject("face", as: MLXArray.self) { images["face"] = face }
        let model = (try? inputs.string("model")) ?? ""
        params["model"] = model.isEmpty ? "base" : model
        let (files, links) = try CloudLoRA.attach(inputs.optionalObject("loras", as: [CloudLoRA].self) ?? [],
                                                  family: "chroma", to: &params)
        let (url, _) = try await runRemoteJob(task: "chroma", params: params, images: images, files: files,
                                              links: links, inputs: inputs, context: context)
        return ["image": .object(try loadImage(url))]
    }
}

// MARK: audio nodes

/// A song with vocals and lyrics (or an instrumental) from ACE-Step 1.5 XL: its 4B planner and 4B DiT, the bigger
/// sibling of the local Text to Music node (same inputs; up to 10 minutes).
public struct RemoteTextToMusicNode: NodeImplementation {
    public static let schema = NodeSchema(
        type: "RemoteTextToMusic", displayName: "ACE-Step 1.5 XL Music (Cloud GPU)", category: "remote",
        inputs: [
            RemoteNodes.serverInput,
            InputSpec("tags", .string, default: .string(""), widget: .text(multiline: true)),
            InputSpec("lyrics", .string, default: .string("[Instrumental]"), widget: .text(multiline: true)),
            InputSpec("seconds", .float, default: .double(60), widget: .number(min: 10, max: 600, step: 1)),
            InputSpec("seed", .int, default: .int(0), widget: .seed),
            // 0 = the turbo model's 8.
            InputSpec("steps", .int, default: .int(0), widget: .number(min: 0, max: 100, step: 1), zeroLabel: "auto"),
            InputSpec("planner", .bool, default: .bool(true), widget: .toggle),
            // 0 = auto.
            InputSpec("bpm", .int, default: .int(0), widget: .number(min: 0, max: 300, step: 1), zeroLabel: "auto"),
            InputSpec("key", .string, default: .string("auto"), widget: .choice(MusicKeys.all)),
            InputSpec("time_signature", .string, default: .string("auto"), widget: .choice(MusicKeys.timeSignatures)),
            InputSpec("language", .string, default: .string("auto"), widget: .choice(MusicKeys.languages)),
        ],
        outputs: [OutputSpec("audio", .audio)])
    public init() {}

    public func execute(_ inputs: NodeInputs, context: ExecutionContext) async throws -> [String: Value] {
        let params: [String: Any] = [
            "tags": try inputs.string("tags"), "lyrics": try inputs.string("lyrics"),
            "seconds": try inputs.float("seconds"), "seed": try inputs.int("seed"), "steps": try inputs.int("steps"),
            "planner": try inputs.bool("planner"), "bpm": try inputs.int("bpm"), "key": try inputs.string("key"),
            "time_signature": try inputs.string("time_signature"), "language": try inputs.string("language"),
        ]
        let (url, _) = try await runRemoteJob(task: "ace-step-xl", params: params, inputs: inputs, context: context)
        return ["audio": .object(try await loadAudio(url))]
    }
}

/// Sound effects, ambience and instrumental beds from Stable Audio 3 medium: 44.1 kHz stereo, up to about six
/// minutes (the local Sound Effect model stops at 11 s).
public struct RemoteTextToSoundNode: NodeImplementation {
    public static let schema = NodeSchema(
        type: "RemoteTextToSound", displayName: "Stable Audio 3 Sound (Cloud GPU)", category: "remote",
        inputs: [
            RemoteNodes.serverInput,
            InputSpec("prompt", .string, default: .string(""), widget: .text(multiline: true)),
            InputSpec("seconds", .float, default: .double(10), widget: .number(min: 1, max: 380, step: 0.5)),
            InputSpec("seed", .int, default: .int(0), widget: .seed),
            // 0 = the distilled model's 8.
            InputSpec("steps", .int, default: .int(0), widget: .number(min: 0, max: 100, step: 1), zeroLabel: "auto"),
        ],
        outputs: [OutputSpec("audio", .audio)])
    public init() {}

    public func execute(_ inputs: NodeInputs, context: ExecutionContext) async throws -> [String: Value] {
        let params: [String: Any] = [
            "prompt": try inputs.string("prompt"), "seconds": try inputs.float("seconds"),
            "seed": try inputs.int("seed"), "steps": try inputs.int("steps"),
        ]
        let (url, _) = try await runRemoteJob(task: "stable-audio-3", params: params, inputs: inputs, context: context)
        return ["audio": .object(try await loadAudio(url))]
    }
}

/// Speech from Qwen3-TTS (10 languages). Connect a `reference` clip to clone its voice (a few seconds; its
/// transcript in `reference_text` helps); otherwise it speaks with a built-in `voice`, or with `voice` "designed",
/// a new voice made from the `description`. With a built-in voice, the description sets the delivery instead.
public struct RemoteTextToSpeechNode: NodeImplementation {
    /// The longest reference clip sent (more doesn't help a clone; it only slows the upload).
    static let maxReferenceSeconds = 30.0

    public static let schema = NodeSchema(
        type: "RemoteTextToSpeech", displayName: "Qwen3-TTS Speech (Cloud GPU)", category: "remote",
        inputs: [
            InputSpec("reference", .audio, optional: true),
            RemoteNodes.serverInput,
            InputSpec("text", .string, default: .string(""), widget: .text(multiline: true)),
            InputSpec("language", .string, default: .string("Auto"), widget: .choice(RemoteNodes.speechLanguages)),
            InputSpec("voice", .string, default: .string("Ryan"), widget: .choice(RemoteNodes.speechVoices)),
            InputSpec("description", .string, default: .string(""), widget: .text(multiline: true)),
            InputSpec("reference_text", .string, default: .string(""), widget: .text(multiline: true)),
            InputSpec("seed", .int, default: .int(0), widget: .seed),
        ],
        outputs: [OutputSpec("audio", .audio)])
    public init() {}

    public func execute(_ inputs: NodeInputs, context: ExecutionContext) async throws -> [String: Value] {
        let params: [String: Any] = [
            "text": try inputs.string("text"), "language": try inputs.string("language"),
            "voice": try inputs.string("voice"), "description": try inputs.string("description"),
            "reference_text": try inputs.string("reference_text"), "seed": try inputs.int("seed"),
        ]
        var audios: [String: AudioClip] = [:]
        if let reference = inputs.optionalObject("reference", as: AudioClip.self) {
            audios["reference"] = Self.referenceClip(reference)
        }
        let (url, _) = try await runRemoteJob(task: "qwen3-tts", params: params, audios: audios, inputs: inputs,
                                              context: context)
        return ["audio": .object(try await loadAudio(url))]
    }

    /// Mono, at most `maxReferenceSeconds`.
    static func referenceClip(_ clip: AudioClip) -> AudioClip {
        var mono = MediaOps.channels(clip, 1)
        let limit = Int(maxReferenceSeconds * Double(mono.sampleRate))
        if mono.frameCount > limit {
            mono = AudioClip(samples: mono.samples[0..., ..<limit], sampleRate: mono.sampleRate)
        }
        return mono
    }
}

/// Breeze TTS 2 on the GPU server (English and Chinese; non-commercial): clone a clip's voice (with its exact
/// transcript), direct that voice with an instruction, or design a new one from a description.
public struct RemoteBreezeSpeechNode: NodeImplementation {
    public static let schema = NodeSchema(
        type: "RemoteBreezeSpeech", displayName: "Breeze TTS 2 Speech (Cloud GPU, non-commercial)", category: "remote",
        inputs: [
            InputSpec("reference", .audio, optional: true),
            RemoteNodes.serverInput,
            InputSpec("text", .string, default: .string(""), widget: .text(multiline: true)),
            InputSpec("instruction", .string, default: .string(""), widget: .text(multiline: true)),
            InputSpec("reference_text", .string, default: .string(""), widget: .text(multiline: true)),
            InputSpec("cfg_scale", .float, default: .double(0), widget: .number(min: 0, max: 10, step: 0.5),
                      zeroLabel: "auto"),
            InputSpec("seed", .int, default: .int(0), widget: .seed),
        ],
        outputs: [OutputSpec("audio", .audio)])
    public init() {}

    public func execute(_ inputs: NodeInputs, context: ExecutionContext) async throws -> [String: Value] {
        let params: [String: Any] = [
            "text": try inputs.string("text"), "instruction": try inputs.string("instruction"),
            "reference_text": try inputs.string("reference_text"), "cfg_scale": try inputs.float("cfg_scale"),
            "seed": try inputs.int("seed"),
        ]
        var audios: [String: AudioClip] = [:]
        // Mono, whole: the transcript has to match all of it.
        if let reference = inputs.optionalObject("reference", as: AudioClip.self) {
            audios["reference"] = MediaOps.channels(reference, 1)
        }
        let (url, _) = try await runRemoteJob(task: "breeze-tts", params: params, audios: audios, inputs: inputs,
                                              context: context)
        return ["audio": .object(try await loadAudio(url))]
    }
}

/// The inputs both MiniMax H3 nodes share.
private func h3Inputs() -> [InputSpec] {
    [
        RemoteNodes.serverInput,
        InputSpec("prompt", .string, default: .string(""), widget: .text(multiline: true)),
        InputSpec("seed", .int, default: .int(0), widget: .seed),
        InputSpec("seconds", .float, default: .double(5), widget: .number(min: 5, max: 15, step: 0.5)),
        InputSpec("size", .string, default: .string("768p"), widget: .choice(["768p", "544p"])),
        InputSpec("aspect", .string, default: .string("auto"), widget: .choice(["auto", "16:9", "9:16", "1:1"])),
        // Fast: the Turbo LoRA, 8 steps, for iterating. Off (Quality): the full model, 49 steps, about six times the
        // GPU time, for the final render.
        InputSpec("fast", .bool, default: .bool(true), widget: .toggle),
        // Model evaluations; 0 = automatic (8 fast, 49 full).
        InputSpec("steps", .int, default: .int(0), widget: .number(min: 0, max: 100, step: 1), zeroLabel: "auto"),
        // An H3 fine-tune from the library for this node's partition (empty: MiniMax H3 itself). Pruned-layout and
        // ComfyUI int8 files work too; the server swaps the model's layout for jobs that pick one.
        InputSpec("model", .string, default: .string(""), widget: .library("model")),
    ]
}

/// The video and references nodes' inputs: the shared ones with `fastest` right after `fast` (MiniMax H3 Image has none).
private func h3VideoInputs() -> [InputSpec] {
    var specs = h3Inputs()
    // Fastest: NVIDIA's AnyFlow 2.0 instead of the Turbo LoRA, 4 steps (about 0.6× Fast's GPU time); implies Fast.
    let fastest = InputSpec("fastest", .bool, default: .bool(false), widget: .toggle)
    if let i = specs.firstIndex(where: { $0.name == "fast" }) { specs.insert(fastest, at: i + 1) } else { specs.append(fastest) }
    return specs
}

private func h3Params(_ inputs: NodeInputs) throws -> [String: Any] {
    let model = (try? inputs.string("model")) ?? ""
    return ["prompt": try inputs.string("prompt"), "seed": try inputs.int("seed"), "seconds": try inputs.float("seconds"),
            "size": try inputs.string("size"), "aspect": try inputs.string("aspect"), "fast": try inputs.bool("fast"),
            "steps": try inputs.int("steps"), "model": model.isEmpty ? "base" : model]
}

/// The distillation a fast H3 job runs: AnyFlow 2.0 when `fastest` is on (which implies Fast), else the Turbo LoRA.
/// Old saved graphs have no `fastest` input.
private func h3Distill(_ inputs: NodeInputs, into params: inout [String: Any]) {
    if (try? inputs.bool("fastest")) ?? false {
        params["fast"] = true
        params["distill"] = "anyflow2"
    } else {
        params["distill"] = "lightx2v"
    }
}

/// MiniMax H3: a 5–15 s clip with its own sound (dialogue, effects, ambience) from one model, 24 fps at a 768 short
/// edge, from text alone or from a first and/or last frame. An H200 by default. Its community licence excludes the
/// US, EU, UK and Korea without MiniMax's own licence.
public struct RemoteH3VideoNode: NodeImplementation {
    public static let schema = NodeSchema(
        type: "RemoteH3Video", displayName: "MiniMax H3 Video with Sound (Cloud GPU)", category: "remote",
        inputs: [InputSpec("loras", .cloudLoRAs, optional: true), InputSpec("image", .image, optional: true),
                 InputSpec("last_image", .image, optional: true)] + h3VideoInputs(),
        outputs: [OutputSpec("video", .video)])
    public init() {}

    public func execute(_ inputs: NodeInputs, context: ExecutionContext) async throws -> [String: Value] {
        var images: [String: MLXArray] = [:]
        images["image"] = inputs.optionalObject("image", as: MLXArray.self)
        images["last_image"] = inputs.optionalObject("last_image", as: MLXArray.self)
        var params = try h3Params(inputs)
        h3Distill(inputs, into: &params)
        let (files, links) = try CloudLoRA.attach(inputs.optionalObject("loras", as: [CloudLoRA].self) ?? [],
                                                  family: "minimax-h3", to: &params)
        let (url, _) = try await runRemoteJob(task: "h3-video", params: params, images: images, files: files,
                                              links: links, inputs: inputs, context: context)
        return ["video": .object(try await loadVideo(url))]
    }
}

/// MiniMax H3 Image: a picture from text, or a new picture from an instruction and up to four reference pictures the
/// prompt names as <Picture 1>…<Picture 4>. Six fixed steps with guidance baked in, so there is no negative prompt,
/// steps or guidance; it draws on a canvas of at least `canvas_mp` megapixels (best at 4–16) and returns `width` ×
/// `height`. An H200 by default; the same licence territories as MiniMax H3.
public struct RemoteH3ImageNode: NodeImplementation {
    public static let pictures = ["image1", "image2", "image3", "image4"]

    public static let schema = NodeSchema(
        type: "RemoteH3Image", displayName: "MiniMax H3 Image (Cloud GPU)", category: "remote",
        inputs: [InputSpec("loras", .cloudLoRAs, optional: true)] + pictures.map { InputSpec($0, .image, optional: true) } + [
            RemoteNodes.serverInput,
            InputSpec("prompt", .string, default: .string(""), widget: .text(multiline: true)),
            InputSpec("seed", .int, default: .int(0), widget: .seed),
            InputSpec("width", .int, default: .int(1024), widget: .number(min: 256, max: 6272, step: 32)),
            InputSpec("height", .int, default: .int(1024), widget: .number(min: 256, max: 6272, step: 32)),
            // The least area it draws at, in megapixels; a smaller picture is drawn larger and scaled down.
            InputSpec("canvas_mp", .float, default: .double(4), widget: .number(min: 1, max: 16, step: 1)),
        ],
        outputs: [OutputSpec("image", .image)])
    public init() {}

    public func execute(_ inputs: NodeInputs, context: ExecutionContext) async throws -> [String: Value] {
        var images: [String: MLXArray] = [:]
        for name in Self.pictures {
            if let image = inputs.optionalObject(name, as: MLXArray.self) { images[name] = image }
        }
        // The server numbers pictures in order (image1, image2…): close any gaps.
        var ordered: [String: MLXArray] = [:]
        for (i, name) in Self.pictures.filter({ images[$0] != nil }).enumerated() { ordered["image\(i + 1)"] = images[name] }
        var params: [String: Any] = [
            "prompt": try inputs.string("prompt"), "seed": try inputs.int("seed"),
            "width": try inputs.int("width"), "height": try inputs.int("height"),
            "canvas_mp": try inputs.float("canvas_mp"),
        ]
        // H3 Image LoRAs, and the video model's (the server drops their audio-branch layers).
        let (files, links) = try CloudLoRA.attach(inputs.optionalObject("loras", as: [CloudLoRA].self) ?? [],
                                                  family: "minimax-h3-image", to: &params)
        let (url, _) = try await runRemoteJob(task: "h3-image", params: params, images: ordered, files: files,
                                              links: links, inputs: inputs, context: context)
        return ["image": .object(try loadImage(url))]
    }
}

/// Hunyuan3D 2.1: a picture to a textured 3D model (GLB, plus a USDZ for viewing). With a `mesh` connected it keeps
/// that shape and only makes its texture (so `texture` must be on).
public struct RemoteHunyuan3DNode: NodeImplementation {
    public static let schema = NodeSchema(
        type: "RemoteHunyuan3D", displayName: "Hunyuan3D Picture to 3D (Cloud GPU)", category: "remote",
        inputs: [
            InputSpec("image", .image),
            // Hunyuan3D-2mv's extra views (the server reads them as left/back/right).
            InputSpec("left", .image, optional: true),
            InputSpec("back", .image, optional: true),
            InputSpec("right", .image, optional: true),
            InputSpec("mesh", .model3d, optional: true),
            RemoteNodes.serverInput,
            InputSpec("seed", .int, default: .int(0), widget: .seed),
            InputSpec("steps", .int, default: .int(30), widget: .number(min: 1, max: 100, step: 1)),
            InputSpec("guidance", .float, default: .double(5.0), widget: .number(min: 0, max: 15, step: 0.5)),
            InputSpec("resolution", .int, default: .int(256), widget: .number(min: 128, max: 512, step: 32)),
            InputSpec("faces", .int, default: .int(40000), widget: .number(min: 1000, max: 300000, step: 1000)),
            InputSpec("remove_background", .bool, default: .bool(true), widget: .toggle),
            InputSpec("texture", .bool, default: .bool(true), widget: .toggle),
            InputSpec("texture_size", .string, default: .string("2048"), widget: .choice(["2048", "4096"])),
            InputSpec("views", .int, default: .int(6), widget: .number(min: 6, max: 9, step: 1)),
            InputSpec("view_size", .string, default: .string("512"), widget: .choice(["512", "768"])),
        ],
        outputs: [OutputSpec("model", .model3d)])
    public init() {}

    public func execute(_ inputs: NodeInputs, context: ExecutionContext) async throws -> [String: Value] {
        let image: MLXArray = try inputs.object("image")
        var pictures: [String: MLXArray] = ["image": image]
        for name in ["left", "back", "right"] {
            if let extra = inputs.optionalObject(name, as: MLXArray.self) { pictures[name] = extra }
        }
        let mesh = inputs.optionalObject("mesh", as: Model3D.self)
        let params: [String: Any] = [
            "seed": try inputs.int("seed"), "steps": try inputs.int("steps"), "guidance": try inputs.float("guidance"),
            "resolution": try inputs.int("resolution"), "faces": try inputs.int("faces"),
            "remove_background": try inputs.bool("remove_background"), "texture": try inputs.bool("texture"),
            "texture_size": try inputs.string("texture_size"), "views": try inputs.int("views"),
            "view_size": try inputs.string("view_size"),
        ]
        let (url, kind) = try await runRemoteJob(task: "hunyuan3d", params: params, images: pictures,
                                                 meshes: mesh.map { ["mesh": $0.glb] } ?? [:], inputs: inputs,
                                                 context: context)
        guard kind == .model3d else { throw RemoteNodeError.wrongResult(kind.rawValue) }
        let model = try Model3DBundle.unpack(url, into: url.deletingPathExtension())
        try? FileManager.default.removeItem(at: url)
        return ["model": .object(model)]
    }
}

/// MV-Adapter: one picture to several views of the same object at the given azimuths (degrees, comma-separated;
/// 0 = the picture's own side). The result is one strip, the views side by side, each square.
public struct RemoteMVAdapterNode: NodeImplementation {
    public static let schema = NodeSchema(
        type: "RemoteMVAdapter", displayName: "MV-Adapter Views (Cloud GPU)", category: "remote",
        inputs: [
            InputSpec("image", .image),
            RemoteNodes.serverInput,
            InputSpec("seed", .int, default: .int(0), widget: .seed),
            InputSpec("steps", .int, default: .int(50), widget: .number(min: 1, max: 100, step: 1)),
            InputSpec("guidance", .float, default: .double(3.0), widget: .number(min: 0, max: 15, step: 0.5)),
            InputSpec("reference_scale", .float, default: .double(1.0), widget: .number(min: 0, max: 2, step: 0.1)),
            InputSpec("azimuths", .string, default: .string("0,90,180,270"), widget: .text(multiline: false)),
            InputSpec("prompt", .string, default: .string("high quality"), widget: .text(multiline: false)),
            InputSpec("negative", .string, default: .string("watermark, ugly, deformed, noisy, blurry, low contrast"),
                      widget: .text(multiline: false)),
        ],
        outputs: [OutputSpec("image", .image)])
    public init() {}

    public func execute(_ inputs: NodeInputs, context: ExecutionContext) async throws -> [String: Value] {
        let image: MLXArray = try inputs.object("image")
        let params: [String: Any] = [
            "seed": try inputs.int("seed"), "steps": try inputs.int("steps"), "guidance": try inputs.float("guidance"),
            "reference_scale": try inputs.float("reference_scale"), "azimuths": try inputs.string("azimuths"),
            "prompt": try inputs.string("prompt"), "negative": try inputs.string("negative"),
        ]
        let (url, _) = try await runRemoteJob(task: "mv-adapter", params: params, images: ["image": image], inputs: inputs,
                                              context: context)
        return ["image": .object(try loadImage(url))]
    }

    /// Cuts a strip of square views (height = view size, width = n × height) into n images, left to right;
    /// [] when the width isn't a whole multiple of the height.
    public static func splitStrip(_ image: CGImage) -> [CGImage] {
        let size = image.height
        guard size > 0, image.width >= size, image.width % size == 0 else { return [] }
        return (0..<(image.width / size)).compactMap {
            image.cropping(to: CGRect(x: $0 * size, y: 0, width: size, height: size))
        }
    }
}

/// The output size of a SeedVR2 upscale (the same rule as the server): scale 2, 4, or 3840 / long edge for "4k",
/// the long edge clamped, both sides rounded to even numbers; nil when the result is not bigger than the input.
public enum Upscale {
    public static let imageMaxLong = 4096
    public static let videoMaxLong = 3840
    public static let targets = ["2x", "4x", "4k"]
    public static let colors = ["lab", "wavelet", "wavelet_adaptive", "hsv", "adain", "none"]

    public static func targetSize(width: Int, height: Int, target: String, maxLong: Int) -> (width: Int, height: Int)? {
        guard width > 0, height > 0 else { return nil }
        let long = Double(max(width, height))
        var scale: Double
        switch target {
        case "2x": scale = 2
        case "4x": scale = 4
        default: scale = 3840 / long  // "4k"
        }
        if long * scale > Double(maxLong) { scale = Double(maxLong) / long }
        func even(_ v: Double) -> Int { max(2, Int((v / 2).rounded()) * 2) }
        let w = even(Double(width) * scale), h = even(Double(height) * scale)
        guard w * h > width * height, w >= width, h >= height else { return nil }
        return (w, h)
    }
}

private func upscaleInputs() -> [InputSpec] {
    [
        RemoteNodes.serverInput,
        InputSpec("target", .string, default: .string("4k"), widget: .choice(Upscale.targets)),
        InputSpec("fast", .bool, default: .bool(true), widget: .toggle),
        InputSpec("color", .string, default: .string("lab"), widget: .choice(Upscale.colors)),
        InputSpec("seed", .int, default: .int(42), widget: .seed),
    ]
}

private func upscaleParams(_ inputs: NodeInputs) throws -> [String: Any] {
    ["seed": try inputs.int("seed"), "fast": try inputs.bool("fast"), "target": try inputs.string("target"),
     "color": try inputs.string("color")]
}

/// SeedVR2 picture upscaler (3B Fast / 7B Quality): the picture at 2×, 4× or 4K (long edge 3840), up to 4096.
public struct RemoteUpscaleImageNode: NodeImplementation {
    public static let schema = NodeSchema(
        type: "RemoteUpscaleImage", displayName: "SeedVR2 Upscale Picture (Cloud GPU)", category: "remote",
        inputs: [InputSpec("image", .image)] + upscaleInputs(),
        outputs: [OutputSpec("image", .image)])
    public init() {}

    public func execute(_ inputs: NodeInputs, context: ExecutionContext) async throws -> [String: Value] {
        let (url, _) = try await runRemoteJob(task: "upscale-image", params: try upscaleParams(inputs),
                                              images: ["image": try inputs.object("image")], inputs: inputs,
                                              context: context)
        return ["image": .object(try loadImage(url))]
    }
}

/// SeedVR2 video upscaler: the clip (up to 30 s) at 2×, 4× or 4K (long edge 3840); keeps its fps and sound.
public struct RemoteUpscaleVideoNode: NodeImplementation {
    public static let schema = NodeSchema(
        type: "RemoteUpscaleVideo", displayName: "SeedVR2 Upscale Video (Cloud GPU)", category: "remote",
        inputs: [InputSpec("video", .video)] + upscaleInputs(),
        outputs: [OutputSpec("video", .video)])
    public init() {}

    public func execute(_ inputs: NodeInputs, context: ExecutionContext) async throws -> [String: Value] {
        let (url, _) = try await runRemoteJob(task: "upscale-video", params: try upscaleParams(inputs),
                                              videos: ["video": try inputs.object("video")], inputs: inputs,
                                              context: context)
        return ["video": .object(try await loadVideo(url))]
    }
}

/// Changes a 3D model on the server's CPU (no GPU): rotates it, resizes it, moves its pivot, cuts its faces
/// (keeping the texture). Every run re-exports the model, so a GLB without a USDZ gets one.
public struct RemoteMeshOpsNode: NodeImplementation {
    public static let schema = NodeSchema(
        type: "RemoteMeshOps", displayName: "Mesh Tools (Cloud CPU)", category: "remote",
        inputs: [
            InputSpec("model", .model3d),
            RemoteNodes.serverInput,
            InputSpec("rotate_x", .float, default: .double(0), widget: .number(min: -360, max: 360, step: 90)),
            InputSpec("rotate_y", .float, default: .double(0), widget: .number(min: -360, max: 360, step: 90)),
            InputSpec("rotate_z", .float, default: .double(0), widget: .number(min: -360, max: 360, step: 90)),
            // Metres; 0 keeps the size.
            InputSpec("size", .float, default: .double(0), widget: .number(min: 0, max: 1000, step: 0.01)),
            InputSpec("size_axis", .string, default: .string("height"), widget: .choice(["height", "width", "depth", "longest"])),
            InputSpec("pivot", .string, default: .string("keep"), widget: .choice(["keep", "bottom", "center", "ground"])),
            // 0 keeps the faces.
            InputSpec("faces", .int, default: .int(0), widget: .number(min: 0, max: 300000, step: 1000)),
        ],
        outputs: [OutputSpec("model", .model3d)])
    public init() {}

    public func execute(_ inputs: NodeInputs, context: ExecutionContext) async throws -> [String: Value] {
        let model: Model3D = try inputs.object("model")
        let params: [String: Any] = [
            "rotate_x": try inputs.float("rotate_x"), "rotate_y": try inputs.float("rotate_y"),
            "rotate_z": try inputs.float("rotate_z"), "size": try inputs.float("size"),
            "size_axis": try inputs.string("size_axis"), "pivot": try inputs.string("pivot"),
            "faces": try inputs.int("faces"),
        ]
        let (url, kind) = try await runRemoteJob(task: "mesh-ops", params: params, meshes: ["mesh": model.glb],
                                                 inputs: inputs, context: context)
        guard kind == .model3d else { throw RemoteNodeError.wrongResult(kind.rawValue) }
        let result = try Model3DBundle.unpack(url, into: url.deletingPathExtension())
        try? FileManager.default.removeItem(at: url)
        return ["model": .object(result)]
    }
}

/// MiniMax H3 from references: up to four pictures (characters, places, objects), three motion videos (a dance or a
/// camera move to copy, at least 1 s; their sound is left out) and three voice or music clips (2–15 s each), which the
/// prompt names as <Picture 1>…, <Video 1>… and <Audio 1>…; a character can speak in a reference's voice. The clip
/// comes back with its sound.
public struct RemoteH3ReferencesNode: NodeImplementation {
    public static let pictures = ["image1", "image2", "image3", "image4"]
    public static let motions = ["video1", "video2", "video3"]
    public static let voices = ["audio1", "audio2", "audio3"]

    public static let schema = NodeSchema(
        type: "RemoteH3References", displayName: "MiniMax H3 from References (Cloud GPU)", category: "remote",
        inputs: [InputSpec("loras", .cloudLoRAs, optional: true), InputSpec("image1", .image)] + pictures.dropFirst().map { InputSpec($0, .image, optional: true) }
            + motions.map { InputSpec($0, .video, optional: true) } + voices.map { InputSpec($0, .audio, optional: true) }
            + h3VideoInputs(),
        outputs: [OutputSpec("video", .video)])
    public init() {}

    public func execute(_ inputs: NodeInputs, context: ExecutionContext) async throws -> [String: Value] {
        var images: [String: MLXArray] = ["image1": try inputs.object("image1")]
        for name in Self.pictures.dropFirst() { images[name] = inputs.optionalObject(name, as: MLXArray.self) }
        // The server numbers motion videos in order (<Video 1>…): close any gaps, as the pictures' callers do.
        let clips = Self.motions.compactMap { inputs.optionalObject($0, as: VideoClip.self) }
        let videos = Dictionary(uniqueKeysWithValues: clips.enumerated().map { (Self.motions[$0.offset], $0.element) })
        var audios: [String: AudioClip] = [:]
        for name in Self.voices { audios[name] = inputs.optionalObject(name, as: AudioClip.self) }
        var params = try h3Params(inputs)
        h3Distill(inputs, into: &params)
        let (files, links) = try CloudLoRA.attach(inputs.optionalObject("loras", as: [CloudLoRA].self) ?? [],
                                                  family: "minimax-h3-ref", to: &params)
        let (url, _) = try await runRemoteJob(task: "h3-references", params: params, images: images,
                                              audios: audios, videos: videos, files: files, links: links, inputs: inputs,
                                              context: context)
        return ["video": .object(try await loadVideo(url))]
    }
}

/// LTX-2.3: Lightricks' video model with synchronized sound, on the cloud GPU; a start picture makes it image-to-video.
/// `fast` runs the official distilled model (8 steps); a fine-tune keeps its own weights.
public struct RemoteLTX23Node: NodeImplementation {
    public static let schema = NodeSchema(
        type: "RemoteLTX23", displayName: "LTX-2.3 Video (Cloud GPU)", category: "remote",
        inputs: [
            InputSpec("loras", .cloudLoRAs, optional: true),
            InputSpec("image", .image, optional: true),
            RemoteNodes.serverInput,
            InputSpec("prompt", .string, default: .string(""), widget: .text(multiline: true)),
            InputSpec("negative", .string, default: .string(""), widget: .text(multiline: true)),
            InputSpec("seed", .int, default: .int(0), widget: .seed),
            InputSpec("seconds", .float, default: .double(5), widget: .number(min: 1, max: 10, step: 0.5)),
            InputSpec("width", .int, default: .int(768), widget: .number(min: 256, max: 1280, step: 32)),
            InputSpec("height", .int, default: .int(512), widget: .number(min: 256, max: 1280, step: 32)),
            // Fast: the distilled model, 8 steps, for iterating. Off (Quality): the full model, 30 steps with
            // guidance, for the final render.
            InputSpec("fast", .bool, default: .bool(true), widget: .toggle),
            // Model evaluations; 0 = automatic (8 fast, 30 full).
            InputSpec("steps", .int, default: .int(0), widget: .number(min: 0, max: 60, step: 1), zeroLabel: "auto"),
            // Used only when `fast` is off.
            InputSpec("guidance", .float, default: .double(3), widget: .number(min: 1, max: 10, step: 0.5)),
            // An LTX-2.3 fine-tune from the library, installed on the server (empty: the base model).
            InputSpec("model", .string, default: .string(""), widget: .library("model")),
        ],
        outputs: [OutputSpec("video", .video)])
    public init() {}

    public func execute(_ inputs: NodeInputs, context: ExecutionContext) async throws -> [String: Value] {
        var params: [String: Any] = [
            "prompt": try inputs.string("prompt"), "negative": try inputs.string("negative"),
            "seed": try inputs.int("seed"), "seconds": try inputs.float("seconds"),
            "width": try inputs.int("width"), "height": try inputs.int("height"), "fast": try inputs.bool("fast"),
            "steps": try inputs.int("steps"), "guidance": try inputs.float("guidance"),
        ]
        let model = (try? inputs.string("model")) ?? ""
        params["model"] = model.isEmpty ? "base" : model
        let (files, links) = try CloudLoRA.attach(inputs.optionalObject("loras", as: [CloudLoRA].self) ?? [],
                                                  family: "ltx-2.3", to: &params)
        let images: [String: MLXArray] = inputs.optionalObject("image", as: MLXArray.self).map { ["image": $0] } ?? [:]
        let (url, _) = try await runRemoteJob(task: "ltx23-video", params: params, images: images, files: files,
                                              links: links, inputs: inputs, context: context)
        return ["video": .object(try await loadVideo(url))]
    }
}
