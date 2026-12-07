import AIStudioProtocol
import CryptoKit
import Foundation

/// An installed model on a GPU server (`GET v1/llm/models`).
public struct LLMModel: Codable, Identifiable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var url: String?
    public var repo: String
    public var gpu: String
    public var count: Int
    public var context: Int
    public var nativeContext: Int?
    public var vision: Bool?
    public var weightBytes: Int?
    public var toolParser: String?
    public var reasoningParser: String?
    public var engineArgs: [String]?
    public var installed: Bool?
    public var status: LLMStatus?
    /// "vllm", "llamacpp" (GGUF) or "edge0" (an Edge0 strata pack, on Edge0's own engine).
    public var engine: String?
    /// "huggingface" or "civitai".
    public var source: String?
    /// How vLLM reads the weights: "auto" (its loader), "processed" (fast start: a copy saved after vLLM's processing,
    /// made by the first start) or "runai" (Run:ai's streamer, for object storage).
    public var loadFormat: String?
    /// Starts from a GPU memory snapshot (experimental; vLLM on one GPU).
    public var snapshot: Bool?
    /// Multi-token-prediction layers the checkpoint ships (config and tensors); 0 or nil: none.
    public var mtpLayers: Int?
    /// Drafts tokens with those layers (speculative decoding; nil means on when the model has them).
    public var mtp: Bool?
    /// Thinking levels the model takes ("low"/"medium"/"high", or "off"/"on"); [] can't be controlled; nil: older server.
    public var efforts: [String]?

    /// Served by vLLM (fast loaders and GPU snapshots are vLLM's).
    public var isVLLM: Bool { engine == nil || engine == "vllm" }
    /// Has MTP layers it can draft with, under a switch (vLLM, and llama.cpp for "MTP" GGUF files; Edge0's engine
    /// always drafts).
    public var hasMTP: Bool { (mtpLayers ?? 0) > 0 && engine != "edge0" }
    public var gpuLabel: String { gpu == "Mac" ? "This Mac" : count > 1 ? "\(count)× \(gpu)" : gpu }

}

extension LLMModel {
    /// A model listed by the app itself (Claude), not by a server.
    public init(id: String, name: String, url: String? = nil, repo: String, gpu: String, count: Int, context: Int) {
        self.init(id: id, name: name, url: url, repo: repo, gpu: gpu, count: count, context: context, nativeContext: nil)
    }
}

/// A model's engine: cold (no GPU), starting (waiting for one), loading, ready or failed, and what it has cost since
/// it started.
public struct LLMStatus: Codable, Equatable, Sendable {
    public var id: String?
    public var state: String
    public var phase: String?
    public var progress: Double?
    public var error: String?
    public var gpu: String?
    public var count: Int?
    public var uptime: Double?
    public var usdPerSecond: Double?
    public var costUSD: Double?
    public var idleSeconds: Double?
    public var leaseSeconds: Double?
    /// Set on a keepalive the server ignored (past the lease: no chat for a long time).
    public var ignored: Bool?
    /// Seconds since the start was asked for, while starting or loading.
    public var bootSeconds: Double?
    /// The model's last cold start and how long one usually takes.
    public var coldStart: ColdStartSummary?
    /// Tokens the running engine's KV cache holds, and how many full-context requests fit at once.
    public var kvTokens: Int?
    public var maxConcurrency: Double?

    public init(state: String, phase: String? = nil, progress: Double? = nil) {
        self.state = state
        self.phase = phase
        self.progress = progress
    }

    public var isActive: Bool { ["starting", "loading", "ready"].contains(state) }
    /// Asked to start but not ready yet (waiting for a GPU, or loading): Stop cancels the start.
    public var isStarting: Bool { state == "starting" || state == "loading" }
    /// Stop was pressed and the GPU is shutting down (it finishes the replies in progress first, ~15–25 s).
    public var isStopping: Bool { state == "stopping" }
}

/// How long a model takes to start: the last start (split into phases) and the typical one.
public struct ColdStartSummary: Codable, Equatable, Sendable {
    public var last: ColdStartRecord
    public var typicalSeconds: Double
    public var count: Int

    public init(last: ColdStartRecord, typicalSeconds: Double, count: Int) {
        self.last = last
        self.typicalSeconds = typicalSeconds
        self.count = count
    }
}

/// One start: when it was asked for, how long it took, the GPU wait, and each phase.
public struct ColdStartRecord: Codable, Equatable, Sendable {
    public struct Phase: Codable, Equatable, Sendable {
        public var name: String
        public var seconds: Double
        public init(name: String, seconds: Double) { self.name = name; self.seconds = seconds }
    }

    public var at: Double?
    public var seconds: Double
    public var waitSeconds: Double?
    /// "cold", or "snapshot" (restored from a GPU memory snapshot).
    public var how: String?
    public var phases: [Phase]
    public var gpu: String?
    public var count: Int?
    public var loadFormat: String?
    public var snapshot: Bool?

    public init(seconds: Double, phases: [Phase], how: String? = "cold") {
        self.seconds = seconds
        self.phases = phases
        self.how = how
    }

    /// "3 min 12 s", "48 s".
    public static func duration(_ s: Double) -> String {
        let t = Int(s.rounded())
        if t < 60 { return "\(t) s" }
        return t % 60 == 0 ? "\(t / 60) min" : "\(t / 60) min \(t % 60) s"
    }

    /// "Waiting for a GPU 20 s · Loading weights 2 min 10 s · …"
    public var breakdown: String {
        phases.filter { $0.seconds >= 0.5 }.map { "\($0.name) \(Self.duration($0.seconds))" }.joined(separator: " · ")
    }
}

/// An install in progress.
public struct LLMInstallState: Codable, Equatable, Sendable {
    public var id: String?
    public var state: String
    public var name: String?
    public var bytes: Int?
    public var total: Int?
    public var error: String?
}

public struct LLMListing: Codable, Equatable, Sendable {
    public var models: [LLMModel]
    public var installs: [String: LLMInstallState]
    /// The machine the server runs on (the local server reports it; nil from other servers).
    public var host: LLMHost?

    public init(models: [LLMModel], installs: [String: LLMInstallState], host: LLMHost? = nil) {
        self.models = models
        self.installs = installs
        self.host = host
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        models = try c.decode([LLMModel].self, forKey: .models)
        installs = try c.decode([String: LLMInstallState].self, forKey: .installs)
        host = try? c.decodeIfPresent(LLMHost.self, forKey: .host)
    }
}

/// The machine a local server runs on.
public struct LLMHost: Codable, Sendable, Equatable {
    public var name: String
    public var memoryGB: Double
    public var gpuGB: Double
    public init(name: String, memoryGB: Double, gpuGB: Double) {
        self.name = name; self.memoryGB = memoryGB; self.gpuGB = gpuGB
    }
}

extension LLMListing {
    public init(models: [LLMModel]) { self.init(models: models, installs: [:]) }
}

/// One way to run a model: a GPU kind and count, what it costs, and the longest context that fits.
public struct GPUOption: Codable, Equatable, Hashable, Sendable {
    public var gpu: String
    public var count: Int
    public var fits: Bool
    public var usdPerHour: Double
    public var maxContext: Int
    /// Tokens this option's KV cache holds (not capped at the model's window).
    public var kvTokens: Int?
    public var weightsPerGPUGB: Double?
    public var kvPerTokenKB: Double?
    public var note: String?

    public var label: String { gpu == "Mac" ? "This Mac" : count > 1 ? "\(count)× \(gpu)" : gpu }
}

/// What a link points at, and how the server would run it (`POST v1/llm/inspect`).
public struct LLMInspection: Codable, Equatable, Sendable {
    public struct Facts: Codable, Equatable, Sendable {
        public var repo: String
        public var revision: String?
        public var architecture: String
        public var modelType: String
        public var weightBytes: Int
        public var nativeContext: Int
        public var vision: Bool
        public var experts: Int?
        public var quant: [String: JSONValue]?
        public var params: Int?
        public var gated: Bool?
        public var notes: [String]?
        public var engine: String?
        public var source: String?
        public var mmproj: String?
        /// A GGUF repo's quantizations (`quant`, `bytes`), smallest-good first.
        public var ggufOptions: [GGUFOption]?
    }

    public struct GGUFOption: Codable, Equatable, Hashable, Sendable {
        /// The choice's name, sent back to pick it: "Q4_K_M", or "Q4_K_M MTP" when a repo has several kinds of files.
        public var quant: String
        public var bytes: Int
    }

    public struct Profile: Codable, Equatable, Sendable {
        public var toolParser: String?
        public var reasoningParser: String?
        public var engineArgs: [String]?
    }

    public struct Plan: Codable, Equatable, Sendable {
        public var context: Int
        public var recommended: GPUOption?
        public var options: [GPUOption]
    }

    public var facts: Facts
    public var profile: Profile
    public var plan: Plan
    public var suggestedId: String
    public var name: String
}

/// An installed model's GPU options (`GET v1/llm/models/{id}/plan`).
public struct LLMPlan: Codable, Equatable, Sendable {
    public struct Current: Codable, Equatable, Sendable {
        public var gpu: String
        public var count: Int
        public var context: Int
    }

    public var context: Int
    /// The model's window, capped at 1,048,576.
    public var nativeContext: Int?
    public var recommended: GPUOption?
    public var options: [GPUOption]
    public var current: Current
}

/// `POST v1/llm/install`.
public struct LLMInstallRequest: Encodable, Sendable {
    public var url: String
    public var id: String?
    public var name: String?
    public var gpu: String?
    public var count: Int?
    public var context: Int?
    public var toolParser: String?
    public var reasoningParser: String?
    /// A GGUF repo's quantization ("Q4_K_M"…).
    public var quant: String?
    /// The user's Hugging Face token, for gated models (sent over TLS, used once, never stored by the server).
    public var hfToken: String?
    /// The user's Civitai API key, for Civitai links that need a login.
    public var civitaiToken: String?

    public init(url: String, id: String? = nil, name: String? = nil, gpu: String? = nil, count: Int? = nil,
                context: Int? = nil, quant: String? = nil, hfToken: String? = nil, civitaiToken: String? = nil) {
        self.quant = quant
        self.civitaiToken = civitaiToken
        self.url = url
        self.id = id
        self.name = name
        self.gpu = gpu
        self.count = count
        self.context = context
        self.hfToken = hfToken
    }
}

/// `GET v1/llm/models/{id}/gguf/plan`: what "Make Mac Copy" would do on the server.
package struct GGUFCopyPlan: Codable, Sendable, Equatable {
    package var possible: Bool
    package var reason: String?
    package var note: String?
    package var sourceBytes: Int64?
    package var estimatedBytes: Int64?
    package var cpuBytes: Int64?
    package var minutes: Double?
    package var usd: Double?
    package var quant: String?
    /// The model already is a GGUF: its own files are downloaded, nothing is converted.
    package var asIs: Bool?
}

package struct GGUFCopyFile: Codable, Sendable, Equatable {
    package var name: String
    package var size: Int64
    package init(name: String, size: Int64) { self.name = name; self.size = size }
}

/// A conversion's state: `none|starting|running|done|failed|cancelled`.
package struct GGUFCopyState: Codable, Sendable, Equatable {
    package var state: String
    package var phase: String?
    package var progress: Double?
    package var error: String?
    package var files: [GGUFCopyFile]?
    package var usd: Double?
    package var asIs: Bool?
    package var cancelling: Bool?

    package init(state: String, phase: String? = nil, progress: Double? = nil, error: String? = nil,
                 files: [GGUFCopyFile]? = nil, usd: Double? = nil, asIs: Bool? = nil, cancelling: Bool? = nil) {
        self.state = state; self.phase = phase; self.progress = progress; self.error = error
        self.files = files; self.usd = usd; self.asIs = asIs; self.cancelling = cancelling
    }
}

/// The GPU server's LLM routes (`v1/llm/…`): installs, warmth and status. Chats go through ``OpenAIChatClient``.
public struct LLMServerClient: Sendable {
    public let http: HTTPService
    /// What chats do when their model waits too long for a GPU (nil: they wait).
    public var gpuWait: GPUWaitPolicy?
    /// Another backend's chat stream in place of the server's (Claude through its CLI).
    public var customChat: (@Sendable (ChatRequest) -> AsyncThrowingStream<ChatEvent, Error>)?

    public init(http: HTTPService) { self.http = http }
    public init(baseURL: URL, token: String) { http = HTTPService(baseURL: baseURL, token: token) }

    public var chat: OpenAIChatClient {
        var c = OpenAIChatClient(http: http)
        c.gpuWait = gpuWait
        c.custom = customChat
        return c
    }

    /// Uploads a chat's video unless the server has it (resumable) and returns the URL a message uses for it:
    /// `upload:<name>`. The server stores files by content, `<sha256>.<ext>`: the composer saves attachments under
    /// such names already; any other file (a `ui_record` recording) is hashed for its name.
    public func uploadMedia(_ file: URL,
                            progress: (@Sendable (_ sent: Int64, _ total: Int64, _ start: Int64) -> Void)? = nil)
        async throws -> String {
        let bytes = (try file.resourceValues(forKeys: [.fileSizeKey])).fileSize ?? 0
        let name = try Self.contentName(file)
        try SpendGuard.check(http.baseURL)
        _ = try await http.upload(name: name, file: file, bytes: bytes, progress: progress)
        return "upload:" + name
    }

    /// `<sha256>.<ext>` for a file: its own name when it already has that form, else the hash of its bytes.
    static func contentName(_ file: URL) throws -> String {
        let own = file.lastPathComponent
        if own.range(of: #"^[0-9a-f]{64}(\.[a-z0-9]{1,8})?$"#, options: .regularExpression) != nil { return own }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        let hex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        let ext = file.pathExtension.lowercased()
        return ext.isEmpty ? hex : "\(hex).\(ext)"
    }

    public func inspect(url: String, hfToken: String? = nil, civitaiToken: String? = nil, context: Int? = nil,
                        quant: String? = nil) async throws -> LLMInspection {
        var body: [String: JSONValue] = ["url": .string(url)]
        if let hfToken, !hfToken.isEmpty { body["hfToken"] = .string(hfToken) }
        if let civitaiToken, !civitaiToken.isEmpty { body["civitaiToken"] = .string(civitaiToken) }
        if let context { body["context"] = .number(Double(context)) }
        if let quant { body["quant"] = .string(quant) }
        return try await send("v1/llm/inspect", method: "POST", body: body)
    }

    public func install(_ request: LLMInstallRequest) async throws -> LLMInstallState {
        try await send("v1/llm/install", method: "POST", body: request)
    }

    public func models() async throws -> LLMListing { try await send("v1/llm/models", method: "GET", body: nil as String?) }

    public func update(_ id: String, _ changes: [String: JSONValue]) async throws -> LLMModel {
        try await send("v1/llm/models/\(id)", method: "PATCH", body: changes)
    }

    /// An installed model's GPU options again, and its current choice (to change them).
    /// With `context`, the server re-plans for that many tokens (`recommended` is the cheapest option that fits).
    public func plan(_ id: String, context: Int? = nil) async throws -> LLMPlan {
        let query = context.map { "?context=\($0)" } ?? ""
        return try await send("v1/llm/models/\(id)/plan\(query)", method: "GET", body: nil as String?)
    }

    public func remove(_ id: String) async throws {
        try SpendGuard.check(http.baseURL)
        let (data, response) = try await http.session.data(for: http.request("v1/llm/models/\(id)", method: "DELETE"))
        try Self.check(response, data)
    }

    public func warm(_ id: String) async throws -> LLMStatus { try await send("v1/llm/models/\(id)/warm", method: "POST", body: nil as String?) }
    public func keepalive(_ id: String) async throws -> LLMStatus {
        try await send("v1/llm/models/\(id)/keepalive", method: "POST", body: nil as String?)
    }
    public func stop(_ id: String) async throws -> LLMStatus { try await send("v1/llm/models/\(id)/stop", method: "POST", body: nil as String?) }
    public func status(_ id: String) async throws -> LLMStatus { try await send("v1/llm/models/\(id)/status", method: "GET", body: nil as String?) }

    // MARK: Mac copy (GGUF)

    package func ggufPlan(_ id: String) async throws -> GGUFCopyPlan {
        try await send("v1/llm/models/\(id)/gguf/plan", method: "GET", body: nil as String?)
    }

    package func ggufStart(_ id: String, force: Bool = false) async throws -> GGUFCopyState {
        let body: [String: JSONValue] = force ? ["force": .bool(true)] : [:]
        return try await send("v1/llm/models/\(id)/gguf", method: "POST", body: body)
    }

    package func ggufState(_ id: String) async throws -> GGUFCopyState {
        try await send("v1/llm/models/\(id)/gguf", method: "GET", body: nil as String?)
    }

    /// Cancels a running conversion, else deletes the finished copy.
    package func ggufCancel(_ id: String) async throws -> GGUFCopyState {
        try await send("v1/llm/models/\(id)/gguf", method: "DELETE", body: nil as String?)
    }

    /// The request for one file of the copy (full URL, bearer token); the download adds `Range`.
    package func ggufFileRequest(_ id: String, name: String) -> URLRequest {
        var segment = CharacterSet.urlPathAllowed
        segment.remove(charactersIn: "/")
        func enc(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: segment) ?? s }
        var r = http.request("v1/llm/models", method: "GET")
        if let url = r.url, var c = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            c.percentEncodedPath += "/\(enc(id))/gguf/files/\(enc(name))"
            r.url = c.url ?? url
        }
        return r
    }

    static func check(_ response: URLResponse, _ data: Data) throws {
        guard let status = (response as? HTTPURLResponse)?.statusCode, !(200..<300).contains(status) else { return }
        let text = OpenAIChatClient.errorText(data)
        if status == 404, text == "Not Found" {  // the route itself is missing: a server from before M24
            throw LLMError.http(404, "This GPU server has no LLM support yet: redeploy it (docs/remote-server.md)")
        }
        throw LLMError.http(status, text)
    }

    private func send<B: Encodable, T: Decodable>(_ path: String, method: String, body: B?) async throws -> T {
        try SpendGuard.check(http.baseURL)
        // A query string can't ride in `appendingPathComponent` (it would be escaped), so it is split off and put back.
        let parts = path.split(separator: "?", maxSplits: 1).map(String.init)
        var r = http.request(parts[0], method: method)
        if parts.count > 1, let url = r.url, var c = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            c.percentEncodedQuery = parts[1]
            r.url = c.url ?? url
        }
        if let body {
            r.httpBody = try JSONEncoder().encode(body)
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await http.session.data(for: r)
        try Self.check(response, data)
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw LLMError.badReply("\(path): \(error)")
        }
    }
}
