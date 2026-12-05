import Darwin
import Foundation
import LLMClient

/// What went wrong talking to an MCP server.
public enum MCPError: LocalizedError, Equatable {
    case timeout(String)
    case server(code: Int, message: String)
    case exited(String)
    case transport(String)

    public var errorDescription: String? {
        switch self {
        case .timeout(let what): return "the MCP server didn't answer \(what) in time"
        case .server(let code, let message): return "the MCP server returned an error (\(code)): \(message)"
        case .exited(let message), .transport(let message): return message
        }
    }
}

public struct MCPToolInfo: Equatable, Sendable {
    public var name: String
    public var description: String
    public var inputSchema: JSONValue
    public init(name: String, description: String, inputSchema: JSONValue) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
    }
}

public struct MCPCallResult: Equatable, Sendable {
    public var text: String
    /// `data:` URLs.
    public var images: [String]
    public var isError: Bool
    public init(text: String, images: [String] = [], isError: Bool = false) {
        self.text = text
        self.images = images
        self.isError = isError
    }
}

extension JSONValue {
    var mObj: [String: JSONValue]? { if case .object(let o) = self { return o }; return nil }
    var mArr: [JSONValue]? { if case .array(let a) = self { return a }; return nil }
    func mGet(_ key: String) -> JSONValue? { mObj?[key] }
    var mInt: Int? { number.map { Int($0) } }
}

/// Resumes a continuation once, from whichever side gets there first.
private final class OnceResume<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var cont: CheckedContinuation<T, Error>?
    init(_ cont: CheckedContinuation<T, Error>) { self.cont = cont }
    @discardableResult func resume(_ r: Result<T, Error>) -> Bool {
        let c = lock.withLock { () -> CheckedContinuation<T, Error>? in defer { cont = nil }; return cont }
        guard let c else { return false }
        c.resume(with: r)
        return true
    }
}

/// Runs `op`; if it takes longer than `seconds`, throws `error` at once (and cancels `op`, which may still unwind later).
func mcpDeadline<T: Sendable>(_ seconds: Double, error: MCPError, _ op: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<T, Error>) in
        let once = OnceResume(cont)
        let work = Task {
            do { once.resume(.success(try await op())) } catch { once.resume(.failure(error)) }
        }
        Task {
            try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
            if once.resume(.failure(error)) { work.cancel() }
        }
    }
}

/// A client for one MCP server (stdio or streamable HTTP).
public actor MCPClient {
    static let protocolVersion = "2025-06-18"

    private enum Event: Sendable {
        case out(Data), err(Data), outEOF, errEOF, exit(Int32), force
    }

    public let config: MCPServerConfig
    let root: URL?
    /// From the server's `initialize` result.
    public private(set) var instructions: String?

    private var nextID = 1
    private var pending: [Int: CheckedContinuation<JSONValue, Error>] = [:]
    private var timers: [Int: Task<Void, Never>] = [:]
    private var staleTools = false
    private var stopped = false

    // stdio
    private var process: Process?
    private var stdin: FileHandle?
    private var events: AsyncStream<Event>.Continuation?
    private var reader: Task<Void, Never>?
    private var outBuffer = Data()
    private var stderrTail = Data()
    private var outEOF = false, errEOF = false
    private var exitStatus: Int32?
    private var exitFailure: String?

    // HTTP
    private var session: URLSession?
    private var sessionID: String?
    private var initialized = false

    public init(config: MCPServerConfig, root: URL?) {
        self.config = config
        self.root = root
    }

    /// Whether the connection can still be used.
    public var isAlive: Bool { !stopped && exitFailure == nil }

    /// The server said its tool list changed since the last `listTools`.
    public func takeStale() -> Bool { defer { staleTools = false }; return staleTools }

    // MARK: lifecycle

    public func start() async throws {
        switch config.transport {
        case .stdio(let command, let args, let env, let cwd): try spawn(command: command, args: args, env: env, cwd: cwd)
        case .http: session = URLSession(configuration: .ephemeral)
        }
        let params: JSONValue = .object([
            "protocolVersion": .string(Self.protocolVersion),
            "capabilities": .object(["roots": .object([:])]),
            "clientInfo": .object(["name": .string("AIStudio"), "version": .string("1")]),
        ])
        let result = try await request("initialize", params, timeout: 20)
        instructions = result.mGet("instructions")?.string
        initialized = true
        try await notify("notifications/initialized")
    }

    public func stop() {
        guard !stopped else { return }
        stopped = true
        failAll(MCPError.transport("the MCP server \(config.name) was stopped"))
        try? stdin?.close()
        stdin = nil
        if let p = process, p.isRunning {
            // `npx`, `uvx` and the like start the real server as a child: end the whole tree, children first.
            for pid in Self.descendants(of: p.processIdentifier).reversed() { kill(pid, SIGTERM) }
            p.terminate()
        }
        events?.finish()
        reader?.cancel()
        session?.invalidateAndCancel()
    }

    // MARK: tools

    public func listTools() async throws -> [MCPToolInfo] {
        staleTools = false
        var out: [MCPToolInfo] = []
        var cursor: String?
        repeat {
            var params: [String: JSONValue] = [:]
            if let cursor { params["cursor"] = .string(cursor) }
            let r = try await request("tools/list", .object(params), timeout: 20)
            for t in r.mGet("tools")?.mArr ?? [] {
                guard let name = t.mGet("name")?.string else { continue }
                out.append(MCPToolInfo(name: name, description: t.mGet("description")?.string ?? "",
                                       inputSchema: t.mGet("inputSchema") ?? .object(["type": .string("object")])))
            }
            cursor = r.mGet("nextCursor")?.string
            if cursor?.isEmpty == true { cursor = nil }
        } while cursor != nil
        return out
    }

    public func call(_ name: String, arguments: JSONValue, timeout: Double) async throws -> MCPCallResult {
        let args: JSONValue = arguments.mObj == nil ? .object([:]) : arguments
        let r = try await request("tools/call", .object(["name": .string(name), "arguments": args]), timeout: timeout)
        var texts: [String] = []
        var images: [String] = []
        for item in r.mGet("content")?.mArr ?? [] {
            switch item.mGet("type")?.string ?? "" {
            case "text": texts.append(item.mGet("text")?.string ?? "")
            case "image":
                images.append("data:\(item.mGet("mimeType")?.string ?? "image/png");base64,\(item.mGet("data")?.string ?? "")")
            case "resource":
                if let t = item.mGet("resource")?.mGet("text")?.string { texts.append(t) } else { texts.append("[resource content]") }
            case let other: texts.append("[\(other) content]")
            }
        }
        if texts.isEmpty, images.isEmpty, let s = r.mGet("structuredContent") {
            let enc = JSONEncoder()
            enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            if let d = try? enc.encode(s) { texts.append(String(decoding: d, as: UTF8.self)) }
        }
        var isError = false
        if case .bool(let b)? = r.mGet("isError") { isError = b }
        return MCPCallResult(text: texts.joined(separator: "\n"), images: images, isError: isError)
    }

    // MARK: JSON-RPC

    private func request(_ method: String, _ params: JSONValue, timeout: Double) async throws -> JSONValue {
        if stopped { throw MCPError.transport("the MCP server \(config.name) was stopped") }
        let id = nextID
        nextID += 1
        let message: JSONValue = .object(["jsonrpc": .string("2.0"), "id": .number(Double(id)),
                                          "method": .string(method), "params": params])
        switch config.transport {
        case .stdio:
            if let f = exitFailure { throw MCPError.exited(f) }
            return try await withCheckedThrowingContinuation { cont in
                pending[id] = cont
                timers[id] = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                    await self?.expire(id, method)
                }
                do { try write(message) } catch { complete(id, .failure(error)) }
            }
        case .http:
            let req = try httpRequest(message)
            return try await mcpDeadline(timeout, error: .timeout(method)) { [self] in
                try await self.httpExchange(req, id: id)
            }
        }
    }

    private func notify(_ method: String) async throws {
        let message: JSONValue = .object(["jsonrpc": .string("2.0"), "method": .string(method)])
        switch config.transport {
        case .stdio: try write(message)
        case .http:
            let req = try httpRequest(message)
            _ = try await mcpDeadline(20, error: .timeout(method)) { [self] in try await self.httpExchange(req, id: nil) }
        }
    }

    private func expire(_ id: Int, _ method: String) {
        guard pending[id] != nil else { return }
        complete(id, .failure(MCPError.timeout(method)))
        try? write(.object(["jsonrpc": .string("2.0"), "method": .string("notifications/cancelled"),
                            "params": .object(["requestId": .number(Double(id)), "reason": .string("timeout")])]))
    }

    private func complete(_ id: Int, _ r: Result<JSONValue, Error>) {
        timers.removeValue(forKey: id)?.cancel()
        pending.removeValue(forKey: id)?.resume(with: r)
    }

    private func failAll(_ error: Error) {
        for id in Array(pending.keys) { complete(id, .failure(error)) }
    }

    /// What the server asked of us: its answer.
    private func reply(to method: String, id: JSONValue) -> JSONValue {
        func ok(_ r: JSONValue) -> JSONValue { .object(["jsonrpc": .string("2.0"), "id": id, "result": r]) }
        switch method {
        case "ping": return ok(.object([:]))
        case "roots/list":
            var roots: [JSONValue] = []
            if let root { roots.append(.object(["uri": .string("file://" + root.path), "name": .string(root.lastPathComponent)])) }
            return ok(.object(["roots": .array(roots)]))
        default:
            return .object(["jsonrpc": .string("2.0"), "id": id,
                            "error": .object(["code": .number(-32601), "message": .string("method not found: \(method)")])])
        }
    }

    private func serverNotification(_ method: String) {
        if method == "notifications/tools/list_changed" { staleTools = true }
    }

    /// A message from the server. Answers its requests and notes its notifications; returns the result (or throws the
    /// error) when it is the response to `waiting`.
    private func receive(_ msg: JSONValue, waiting: Int?) throws -> JSONValue? {
        if let method = msg.mGet("method")?.string {
            if let id = msg.mGet("id"), id != .null {
                send(reply(to: method, id: id))
            } else {
                serverNotification(method)
            }
            return nil
        }
        guard let id = msg.mGet("id")?.mInt else { return nil }
        let outcome: Result<JSONValue, Error>
        if let err = msg.mGet("error") {
            outcome = .failure(MCPError.server(code: err.mGet("code")?.mInt ?? 0, message: err.mGet("message")?.string ?? "unknown error"))
        } else {
            outcome = .success(msg.mGet("result") ?? .null)
        }
        if let waiting {
            guard id == waiting else { return nil }
            return try outcome.get()
        }
        if pending[id] != nil { complete(id, outcome) }
        return nil
    }

    /// Sends a message that expects no answer (our reply to a server request).
    private func send(_ msg: JSONValue) {
        switch config.transport {
        case .stdio: try? write(msg)
        case .http:
            guard let req = try? httpRequest(msg), let session else { return }
            Task { _ = try? await session.data(for: req) }
        }
    }

    // MARK: stdio

    /// Every process below `pid` (children, their children…), parents before their children.
    static func descendants(of pid: pid_t) -> [pid_t] {
        var out: [pid_t] = []
        var queue = [pid]
        while let next = queue.first {
            queue.removeFirst()
            let count = proc_listchildpids(next, nil, 0)
            guard count > 0 else { continue }
            var kids = [pid_t](repeating: 0, count: Int(count) * 2)
            let n = kids.withUnsafeMutableBufferPointer {
                proc_listchildpids(next, $0.baseAddress, Int32($0.count * MemoryLayout<pid_t>.size))
            }
            let found = Array(kids.prefix(max(0, Int(n)))).filter { $0 > 0 }
            out += found
            queue += found
        }
        return out
    }

    private static func quote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    private func spawn(command: String, args: [String], env: [String: String], cwd: String?) throws {
        signal(SIGPIPE, SIG_IGN)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        let line = ([MCPConfig.expand(command)] + args.map { Self.quote(MCPConfig.expand($0)) }).joined(separator: " ")
        p.arguments = ["-c", "exec " + line]
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = ShellRunner.loginPath
        for (k, v) in env { environment[k] = MCPConfig.expand(v) }
        p.environment = environment
        if let cwd, !cwd.isEmpty {
            let dir = MCPConfig.expand(cwd)
            p.currentDirectoryURL = dir.hasPrefix("/") ? URL(fileURLWithPath: dir) : (root ?? URL(fileURLWithPath: NSHomeDirectory())).appendingPathComponent(dir)
        } else {
            p.currentDirectoryURL = root ?? URL(fileURLWithPath: NSHomeDirectory())
        }
        let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = errPipe
        var cont: AsyncStream<Event>.Continuation!
        let stream = AsyncStream<Event> { cont = $0 }
        let c = cont!
        outPipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; c.yield(.outEOF) } else { c.yield(.out(d)) }
        }
        errPipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; c.yield(.errEOF) } else { c.yield(.err(d)) }
        }
        p.terminationHandler = { proc in c.yield(.exit(proc.terminationStatus)) }
        try p.run()
        process = p
        stdin = inPipe.fileHandleForWriting
        events = c
        reader = Task { [weak self] in
            for await e in stream { await self?.handle(e) }
        }
    }

    private func write(_ message: JSONValue) throws {
        guard let stdin, exitFailure == nil, !stopped else { throw MCPError.exited(exitFailure ?? "the MCP server \(config.name) isn't running") }
        var data = try JSONEncoder().encode(message)
        data.append(0x0A)
        try stdin.write(contentsOf: data)
    }

    private func handle(_ e: Event) {
        switch e {
        case .out(let d):
            outBuffer.append(d)
            while let nl = outBuffer.firstIndex(of: 0x0A) {
                let line = outBuffer[outBuffer.startIndex..<nl]
                outBuffer.removeSubrange(outBuffer.startIndex...nl)
                guard !line.isEmpty, let msg = try? JSONDecoder().decode(JSONValue.self, from: Data(line)) else { continue }
                _ = try? receive(msg, waiting: nil)
            }
        case .err(let d):
            stderrTail.append(d)
            if stderrTail.count > 4096 { stderrTail = Data(stderrTail.suffix(4096)) }
        case .outEOF: outEOF = true; maybeFinish(force: false)
        case .errEOF: errEOF = true; maybeFinish(force: false)
        case .exit(let status):
            exitStatus = status
            maybeFinish(force: false)
            if exitFailure == nil, let events {
                // A grandchild may keep the pipes open: don't wait for them for long.
                Task { try? await Task.sleep(nanoseconds: 1_000_000_000); events.yield(.force) }
            }
        case .force: maybeFinish(force: true)
        }
    }

    private func maybeFinish(force: Bool) {
        guard exitFailure == nil, let status = exitStatus, force || (outEOF && errEOF) else { return }
        let tail = String(decoding: stderrTail, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let message = "the MCP server \(config.name) exited (status \(status))" + (tail.isEmpty ? "" : ": " + tail)
        exitFailure = message
        failAll(MCPError.exited(message))
    }

    // MARK: HTTP

    private func httpRequest(_ message: JSONValue) throws -> URLRequest {
        guard case .http(let url, let headers) = config.transport, let u = URL(string: MCPConfig.expand(url)) else {
            throw MCPError.transport("the MCP server \(config.name) has no valid URL")
        }
        var req = URLRequest(url: u)
        req.httpMethod = "POST"
        req.httpBody = try JSONEncoder().encode(message)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        for (k, v) in headers { req.setValue(MCPConfig.expand(v), forHTTPHeaderField: k) }
        if initialized { req.setValue(Self.protocolVersion, forHTTPHeaderField: "MCP-Protocol-Version") }
        if let sessionID { req.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id") }
        return req
    }

    /// POSTs one message. With an `id`, returns its response (JSON, or found in an event stream); without, expects an
    /// empty acknowledgement.
    private func httpExchange(_ req: URLRequest, id: Int?) async throws -> JSONValue {
        guard let session else { throw MCPError.transport("the MCP server \(config.name) isn't connected") }
        let (bytes, response) = try await session.bytes(for: req)
        guard let http = response as? HTTPURLResponse else { throw MCPError.transport("no HTTP response from \(config.name)") }
        if let sid = http.value(forHTTPHeaderField: "Mcp-Session-Id") { sessionID = sid }
        guard (200..<300).contains(http.statusCode) else {
            var body = Data()
            for try await b in bytes { body.append(b); if body.count > 2000 { break } }
            let text = String(decoding: body, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw MCPError.transport("the MCP server \(config.name) answered HTTP \(http.statusCode)" + (text.isEmpty ? "" : ": " + text))
        }
        guard let id else {
            for try await _ in bytes { break }
            return .null
        }
        let type = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        if type.contains("text/event-stream") {
            var line: [UInt8] = []
            var dataLines: [String] = []
            func dispatch() throws -> JSONValue? {
                defer { dataLines = [] }
                guard !dataLines.isEmpty, let msg = try? JSONDecoder().decode(JSONValue.self, from: Data(dataLines.joined(separator: "\n").utf8)) else { return nil }
                return try receive(msg, waiting: id)
            }
            for try await b in bytes {
                if b != 0x0A { line.append(b); continue }
                var s = String(decoding: line, as: UTF8.self)
                line = []
                if s.hasSuffix("\r") { s.removeLast() }
                if s.isEmpty {
                    if let r = try dispatch() { return r }
                } else if s.hasPrefix("data:") {
                    var v = String(s.dropFirst(5))
                    if v.hasPrefix(" ") { v.removeFirst() }
                    dataLines.append(v)
                }
            }
            if let r = try dispatch() { return r }
            throw MCPError.transport("the MCP server \(config.name) ended the stream without answering")
        }
        var body = Data()
        for try await b in bytes { body.append(b) }
        guard let value = try? JSONDecoder().decode(JSONValue.self, from: body) else {
            throw MCPError.transport("the MCP server \(config.name) sent a reply that isn't JSON")
        }
        for msg in value.mArr ?? [value] {
            if let r = try receive(msg, waiting: id) { return r }
        }
        throw MCPError.transport("the MCP server \(config.name) answered without a result")
    }
}
