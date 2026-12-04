import Foundation
import LLMClient

/// Runs Claude through the `claude` CLI as if it were a chat-completions server.
///
/// The agent loop calls `stream(request)` once per model step and runs the tools itself. A CLI process, though, runs a
/// whole turn: it calls our tools over MCP and goes on by itself. The hub bridges the two:
/// - Each conversation is a `Session` with one long-lived process. A request is matched to a session by the
///   fingerprints of the messages that session has already seen; only the new tail is sent.
/// - When the model ends a message with tool calls, the step's stream ends there (`finish: tool_calls`). The CLI then
///   calls the tools over MCP; those calls wait ("parked") until the loop's next request brings the results as `.tool`
///   messages, and the CLI carries on with the next message, which that request streams.
/// - A conversation the hub doesn't know (a retry, an edit, a branch, a compacted history, the app restarted) starts a
///   new session whose first message carries the earlier turns as a transcript.
final class ClaudeHub: @unchecked Sendable {
    static let shared = ClaudeHub()

    /// Idle sessions end after this long; sessions without tools (helpers' one-shots) as soon as their turn ends.
    var idleTimeout: TimeInterval = 15 * 60
    /// Most processes alive at once (the least recently used idle ones end first).
    var maxSessions = 12

    private let lock = NSLock()
    private var sessions: [String: Session] = [:]
    private var reaper: Task<Void, Never>?

    // MARK: entry points

    func stream(_ request: ChatRequest) -> AsyncThrowingStream<ChatEvent, Error> {
        AsyncThrowingStream { continuation in
            let ticket = UUID()
            continuation.onTermination = { [weak self] reason in
                if case .cancelled = reason { self?.cancel(ticket) }
            }
            do {
                try self.begin(request, ticket: ticket, continuation: continuation)
            } catch {
                continuation.finish(throwing: error)
            }
        }
    }

    func shutdownAll() {
        lock.lock()
        let all = Array(sessions.values)
        sessions.removeAll()
        lock.unlock()
        for s in all {
            s.process?.kill9()
            MCPServer.shared.unregister(key: s.key)
        }
    }

    /// Live sessions (tests).
    var sessionCount: Int { lock.lock(); defer { lock.unlock() }; return sessions.count }

    // MARK: a step

    private func begin(_ request: ChatRequest, ticket: UUID,
                       continuation: AsyncThrowingStream<ChatEvent, Error>.Continuation) throws {
        let launch = ClaudeCode.launch
        guard let binary = launch.binary ?? ClaudeCLI.locate() else { throw ClaudeError.notInstalled }
        guard let token = launch.token(), !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ClaudeError.notSignedIn
        }
        startReaper()
        let all = request.messages
        let system = all.first { $0.role == .system }?.text ?? ""
        let chat = all.filter { $0.role != .system }
        let prints = ClaudeTranscript.fingerprints(chat)
        let specs = request.tools
        let effort = ClaudeCLI.effort(request.reasoningEffort)

        lock.lock()
        let match = bestMatch(prints)
        lock.unlock()

        if let s = match {
            try s.withLock {
                let tail = Array(chat[s.consumed.count...])
                // Model, effort or new tools: the CLI takes those at launch. Restart it on the same session (between
                // turns only; mid-turn the change waits for the next turn).
                if s.state == .idle,
                   s.model != request.model || s.effort != effort || !Set(specs.map(\.name)).isSubset(of: s.toolNames) {
                    s.model = request.model
                    s.effort = effort
                    s.mergeTools(specs)
                    try s.restart(binary: binary, launch: launch, token: token, system: system)
                }
                let resuming = s.state == .awaitingTools
                s.attach(ticket: ticket, continuation: continuation, toolsAllowed: !specs.isEmpty)
                s.consumed = prints
                try s.deliver(tail, resumingTools: resuming)
            }
            return
        }

        // A new session for this conversation: an old CLI fails here, with a clear message, before any request.
        // (Only a version already read: this can run on the main thread. The app reads it at launch.)
        if let problem = ClaudeCode.cachedVersionProblem() { throw problem }
        let s = Session(hub: self, model: request.model, effort: effort, persist: !specs.isEmpty)
        s.mergeTools(specs)
        lock.lock()
        sessions[s.key] = s
        let excess = evictable()
        lock.unlock()
        for old in excess { end(old) }
        do {
            try s.withLock {
                try s.restart(binary: binary, launch: launch, token: token, system: system)
                s.attach(ticket: ticket, continuation: continuation, toolsAllowed: !specs.isEmpty)
                s.consumed = prints
                try s.seed(chat)
            }
        } catch {
            end(s)
            throw error
        }
    }

    /// The session whose seen messages are the longest prefix of these (and leave a tail to send).
    private func bestMatch(_ prints: [String]) -> Session? {
        var best: Session?
        for s in sessions.values {
            guard s.canTake(prints) else { continue }
            if (best?.consumed.count ?? -1) < s.consumed.count { best = s }
        }
        return best
    }

    /// Idle sessions over the limit, least recently used first.
    private func evictable() -> [Session] {
        guard sessions.count > maxSessions else { return [] }
        let idle = sessions.values.filter { $0.isIdle }.sorted { $0.lastUsed < $1.lastUsed }
        return Array(idle.prefix(sessions.count - maxSessions))
    }

    private func cancel(_ ticket: UUID) {
        lock.lock()
        let s = sessions.values.first { $0.ticket == ticket }
        lock.unlock()
        if let s { end(s) }
    }

    /// Ends a session: its process, its MCP route, its parked calls.
    func end(_ s: Session) {
        lock.lock()
        sessions[s.key] = nil
        lock.unlock()
        s.close()
    }

    private func staleSessions() -> [Session] {
        lock.lock(); defer { lock.unlock() }
        let now = Date()
        return sessions.values.filter { $0.isIdle && now.timeIntervalSince($0.lastUsed) > idleTimeout }
    }

    private func startReaper() {
        lock.lock(); defer { lock.unlock() }
        guard reaper == nil else { return }
        reaper = Task.detached { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                guard let self else { return }
                for s in self.staleSessions() { self.end(s) }
            }
        }
    }
}

/// `AISTUDIO_CLAUDE_LOG=<file>`: every line to and from the CLI processes, for debugging (images elided).
enum RawLog {
    private static let path = ProcessInfo.processInfo.environment["AISTUDIO_CLAUDE_LOG"]
    private static let lock = NSLock()
    static func write(_ line: String) {
        guard let path else { return }
        var l = line
        if let r = l.range(of: #""data":"[A-Za-z0-9+/=]{200,}""#, options: .regularExpression) { l.replaceSubrange(r, with: #""data":"…""#) }
        lock.lock(); defer { lock.unlock() }
        guard let data = (l + "\n").data(using: .utf8) else { return }
        if let h = FileHandle(forWritingAtPath: path) { h.seekToEndOfFile(); h.write(data); try? h.close() }
        else { FileManager.default.createFile(atPath: path, contents: data) }
    }
}

private final class ProcessBox: @unchecked Sendable { weak var process: ClaudeProcess? }

/// One conversation and its CLI process.
final class Session: @unchecked Sendable {
    enum State { case idle, streaming, awaitingTools }

    let key = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
    let secret = UUID().uuidString + UUID().uuidString
    /// The CLI's session id (`--session-id`, then `--resume` on restarts).
    let sessionID = UUID().uuidString.lowercased()
    /// Saved to disk (so a restart can resume it); helpers' tool-less one-shots aren't.
    let persist: Bool
    weak var hub: ClaudeHub?

    private let lock = NSRecursiveLock()
    var model: String
    var effort: String?
    private(set) var tools: [ToolSpec] = []
    var toolNames: Set<String> { Set(tools.map(\.name)) }
    var process: ClaudeProcess?
    private var started = false
    /// Fingerprints of the messages the CLI has seen (sent, or streamed back).
    var consumed: [String] = []
    private(set) var state = State.idle
    private(set) var lastUsed = Date()
    private(set) var ticket: UUID?
    private var sink: AsyncThrowingStream<ChatEvent, Error>.Continuation?
    private var buffer: [CLIEvent] = []
    private var decoder = StreamDecoder()
    private var toolsAllowed = true
    private var limitResetsAt: Date?
    /// Turns whose reply already ended at its `message_stop` and whose `result` line hasn't come yet. That line comes
    /// a moment later and must not end the next request, which may already be listening.
    private var resultOwed = false

    // The current model message.
    private var callIndex = 0
    private var messageCalls: [ToolCall] = []
    private var stepStart = Date()
    private var firstToken: Date?

    // Tool calls: those the model made and the CLI hasn't been answered for, results that came before the CLI asked,
    // and CLI calls waiting for a result.
    private struct Pending { let id: String; let name: String; let args: String }
    private var pending: [Pending] = []
    private var ready: [String: MCPResult] = [:]
    private var parked: [(id: String, cont: CheckedContinuation<MCPResult, Never>)] = []
    private var unmatched: [(call: MCPCall, cont: CheckedContinuation<MCPResult, Never>)] = []

    init(hub: ClaudeHub, model: String, effort: String?, persist: Bool) {
        self.hub = hub
        self.model = model
        self.effort = effort
        self.persist = persist
    }

    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock(); defer { lock.unlock() }
        return try body()
    }

    var isIdle: Bool { withLock { state == .idle } }

    /// Whether this session can answer a request with these message fingerprints.
    func canTake(_ prints: [String]) -> Bool {
        withLock {
            guard state != .streaming, process?.isRunning == true, consumed.count < prints.count,
                  Array(prints.prefix(consumed.count)) == consumed else { return false }
            let next = prints[consumed.count]
            // Waiting for tool results: the tail must start with them; idle: with a new user message.
            return state == .awaitingTools ? next.hasPrefix("t:") : next.hasPrefix("u:")
        }
    }

    func mergeTools(_ specs: [ToolSpec]) {
        withLock {
            for s in specs where !tools.contains(where: { $0.name == s.name }) { tools.append(s) }
        }
    }

    /// Our prompts name tools by their short names (run_command), but the CLI offers them as `mcp__aistudio__<name>`:
    /// without this note Claude's first call often went to the short name and came back "No such tool available".
    static func toolNamesNote(_ names: [String]) -> String? {
        guard let first = names.first(where: { $0 == "run_command" }) ?? names.first else { return nil }
        let p = StreamDecoder.toolPrefix
        return "Tool names: these instructions call tools by short names (\(names.prefix(4).joined(separator: ", ")), …). "
            + "In this session each one is named \(p)<short name>, e.g. \(p)\(first): always call tools by that full name."
    }

    // MARK: the process

    /// Starts (or restarts, resuming the same CLI session) the process.
    func restart(binary: URL, launch: ClaudeLaunch, token: String, system: String) throws {
        process?.terminate()
        let fm = FileManager.default
        try fm.createDirectory(at: launch.workDir, withIntermediateDirectories: true)
        let prompts = launch.configDir.appendingPathComponent("prompts", isDirectory: true)
        try fm.createDirectory(at: prompts, withIntermediateDirectories: true)
        let promptFile = prompts.appendingPathComponent("\(key).txt")
        var text = system.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "You are a helpful assistant." : system
        if let note = Self.toolNamesNote(tools.map(\.name)) { text += "\n\n" + note }
        try text.write(to: promptFile, atomically: true, encoding: .utf8)

        var mcp: String?
        if !tools.isEmpty {
            let port = try MCPServer.shared.start()
            MCPServer.shared.register(key: key, secret: secret, tools: tools) { [weak self] call in
                guard let self else { return MCPResult(text: "This conversation has ended.", isError: true) }
                return await self.toolCall(call)
            }
            mcp = ClaudeCLI.mcpConfig(port: port, key: key, secret: secret)
        }
        let args = ClaudeCLI.arguments(model: model, effort: effort, systemPromptFile: promptFile, mcpConfig: mcp,
                                       sessionID: sessionID, resume: started && persist, persist: persist)
        let env = ClaudeCLI.environment(binary: binary, launch: launch, token: token)
        decoder = StreamDecoder()
        let box = ProcessBox()
        let p = try ClaudeProcess(binary: binary, arguments: args, environment: env, cwd: launch.workDir,
                                  onLine: { [weak self] line in self?.receive(line) },
                                  onExit: { [weak self] status in self?.exited(status, process: box.process) })
        box.process = p
        process = p
        started = true
    }

    func close() {
        let (p, waiting, loose): (ClaudeProcess?, [CheckedContinuation<MCPResult, Never>], [CheckedContinuation<MCPResult, Never>]) = withLock {
            let out = (process, parked.map(\.cont), unmatched.map(\.cont))
            process = nil
            parked = []
            unmatched = []
            pending = []
            ready = [:]
            sink?.finish(throwing: CancellationError())
            sink = nil
            ticket = nil
            state = .idle
            resultOwed = false
            return out
        }
        MCPServer.shared.unregister(key: key)
        for c in waiting + loose { c.resume(returning: MCPResult(text: "Stopped.", isError: true)) }
        p?.terminate()
    }

    // MARK: sending

    func attach(ticket: UUID, continuation: AsyncThrowingStream<ChatEvent, Error>.Continuation, toolsAllowed: Bool) {
        self.ticket = ticket
        sink = continuation
        self.toolsAllowed = toolsAllowed
        lastUsed = Date()
        stepStart = Date()
        firstToken = nil
        callIndex = 0
        messageCalls = []
        let wasWaiting = state == .awaitingTools
        state = .streaming
        if !wasWaiting, !buffer.isEmpty { buffer.removeAll() }  // leftovers of an ended turn
    }

    /// A new conversation: one user message with the earlier turns as a transcript, then the newest messages.
    func seed(_ chat: [ChatMessage]) throws {
        let lastAssistant = chat.lastIndex { $0.role == .assistant }
        let after = chat[(lastAssistant.map { $0 + 1 } ?? 0)...]
        var history: [ChatMessage]
        var newest: [ChatMessage]
        if after.allSatisfy({ $0.role == .user }), !after.isEmpty {
            history = Array(chat[..<after.startIndex])
            newest = Array(after)
        } else {
            history = chat
            newest = []
        }
        var text = ClaudeTranscript.seedText(history: history)
        let words = newest.map(\.text).filter { !$0.isEmpty }.joined(separator: "\n\n")
        if !words.isEmpty { text += (text.isEmpty ? "" : "\n\n") + words }
        if newest.isEmpty { text += "\n\nContinue the task from where it left off." }
        process?.send(ClaudeTranscript.userLine(text: text, images: images(in: newest)))
    }

    /// The new messages of a known conversation: tool results for the parked calls, or the user's next message.
    func deliver(_ tail: [ChatMessage], resumingTools: Bool) throws {
        if !resumingTools {
            let text = tail.map(\.text).filter { !$0.isEmpty }.joined(separator: "\n\n")
            process?.send(ClaudeTranscript.userLine(text: text, images: images(in: tail)))
            flush()
            return
        }
        // Tool results, then what came with them: the loop's "images from the tool results" message and anything the
        // user wrote meanwhile (or a note), which go along with the last result.
        var results: [(id: String, result: MCPResult)] = []
        var extra: [String] = []
        var pictures: [MCPImage] = []
        for m in tail {
            switch m.role {
            case .tool:
                results.append((m.toolCallID ?? "", MCPResult(text: m.text)))
            case .user:
                for p in m.parts {
                    switch p {
                    case .text(let t):
                        if t.hasPrefix("The images from the tool results above") || t.hasPrefix("The videos from the tool results above")
                            || t.hasPrefix("The images and videos from the tool results above") { continue }
                        if !t.isEmpty { extra.append(t) }
                    case .image(let url):
                        if let img = Self.mcpImage(url) { pictures.append(img) }
                    case .video:
                        extra.append("(A video was left out: Claude can't watch videos.)")
                    }
                }
            default:
                break
            }
        }
        if !results.isEmpty {
            results[results.count - 1].result.images += pictures
            if !extra.isEmpty {
                results[results.count - 1].result.text += "\n\n" + extra.map { "[The user, while you worked: \($0)]" }.joined(separator: "\n")
            }
        }
        // A call without a result (shouldn't happen) still gets an answer, so the CLI doesn't wait forever.
        let answered = Set(results.map(\.id))
        for p in pending where !answered.contains(p.id) {
            results.append((p.id, MCPResult(text: "No result.", isError: true)))
        }
        var resume: [(CheckedContinuation<MCPResult, Never>, MCPResult)] = []
        for (id, r) in results {
            if let i = parked.firstIndex(where: { $0.id == id }) {
                resume.append((parked.remove(at: i).cont, r))
                pending.removeAll { $0.id == id }
            } else {
                ready[id] = r
            }
        }
        flush()
        for (c, r) in resume { c.resume(returning: r) }
    }

    private func images(in messages: [ChatMessage]) -> [String] {
        messages.flatMap { m in m.parts.compactMap { if case .image(let u) = $0 { return u }; return nil } }
    }

    static func mcpImage(_ url: String) -> MCPImage? {
        guard case .object(let o)? = ClaudeTranscript.imageBlock(url: url), case .object(let src)? = o["source"],
              let data = src["data"]?.string, let mime = src["media_type"]?.string else { return nil }
        return MCPImage(base64: data, mimeType: mime)
    }

    // MARK: MCP calls

    func toolCall(_ call: MCPCall) async -> MCPResult {
        await withCheckedContinuation { (cont: CheckedContinuation<MCPResult, Never>) in
            lock.lock()
            if !toolsAllowed {
                lock.unlock()
                cont.resume(returning: MCPResult(text: "No more tool calls now: answer the user with what you have.", isError: true))
                return
            }
            if let i = pending.firstIndex(where: { $0.name == call.name && $0.args == call.argumentsJSON }) {
                let id = pending[i].id
                if let r = ready.removeValue(forKey: id) {
                    pending.remove(at: i)
                    lock.unlock()
                    cont.resume(returning: r)
                    return
                }
                // Mark it taken so a second identical call matches the next one.
                parked.append((id, cont))
                pending[i] = Pending(id: id, name: "\u{0}taken", args: "")
                lock.unlock()
                return
            }
            // The CLI asked before we read the tool call off its stdout: match it when it shows up.
            unmatched.append((call, cont))
            lock.unlock()
        }
    }

    // MARK: receiving

    private func receive(_ line: String) {
        RawLog.write("<\(key.prefix(6)) " + line)
        lock.lock()
        let events = decoder.decode(line)
        lock.unlock()
        for e in events { handle(e) }
    }

    private func flush() {
        let queued = withLock { () -> [CLIEvent] in let b = buffer; buffer = []; return b }
        for e in queued { handle(e) }
    }

    private func handle(_ e: CLIEvent) {
        lock.lock()
        // No step is listening (the CLI is ahead of the loop): keep it for the next one.
        if sink == nil {
            switch e {
            case .turnEnd, .rateLimit, .initialized, .retrying, .compacted:
                break
            default:
                buffer.append(e)
                lock.unlock()
                return
            }
        }
        var finishWith: Error??   // .some(nil): finish normally
        var emit: [ChatEvent] = []
        var resume: [(CheckedContinuation<MCPResult, Never>, MCPResult)] = []
        var endSession = false
        switch e {
        case .initialized:
            break
        case .content(let t):
            resultOwed = false  // the CLI writes a turn's result before it reads the next message
            if firstToken == nil { firstToken = Date() }
            emit.append(.content(t))
        case .reasoning(let t):
            resultOwed = false
            if firstToken == nil { firstToken = Date() }
            emit.append(.reasoning(t))
        case .toolCall(let id, let name, let arguments):
            let canonical = Self.canonical(arguments)
            emit.append(.toolCall(index: callIndex, id: id, name: name, arguments: arguments))
            callIndex += 1
            messageCalls.append(ToolCall(id: id, name: name, arguments: arguments))
            pending.append(Pending(id: id, name: name, args: canonical))
            // A CLI call that came first.
            if let i = unmatched.firstIndex(where: { $0.call.name == name && $0.call.argumentsJSON == canonical }) {
                let u = unmatched.remove(at: i)
                if let r = ready.removeValue(forKey: id) {
                    pending.removeAll { $0.id == id }
                    resume.append((u.cont, r))
                } else {
                    parked.append((id, u.cont))
                    if let j = pending.lastIndex(where: { $0.id == id }) { pending[j] = Pending(id: id, name: "\u{0}taken", args: "") }
                }
            }
        case .messageEnd(let stop, let promptTokens, let completionTokens):
            if promptTokens != nil || completionTokens != nil {
                emit.append(.usage(promptTokens: promptTokens ?? 0, completionTokens: completionTokens ?? 0))
            }
            let seconds = Date().timeIntervalSince(stepStart)
            let ttft = firstToken.map { $0.timeIntervalSince(stepStart) }
            let gen = seconds - (ttft ?? 0)
            emit.append(.stats(RequestStats(seconds: seconds, ttftMs: ttft.map { $0 * 1000 },
                                            tokPerSec: completionTokens.flatMap { gen > 0.05 ? Double($0) / gen : nil },
                                            promptTokens: promptTokens, completionTokens: completionTokens)))
            if stop == "tool_use", !messageCalls.isEmpty {
                consumed.append("a:" + messageCalls.map(\.id).joined(separator: ","))
                state = .awaitingTools
                emit.append(.finish(reason: "tool_calls"))
            } else {
                consumed.append("a:text")
                state = .idle
                resultOwed = true
                emit.append(.finish(reason: stop == "max_tokens" ? "length" : "stop"))
            }
            finishWith = .some(nil)
        case .retrying(let attempt, _):
            if attempt >= 2, sink != nil {
                emit.append(.status(EngineStatus(state: "loading", phase: "Claude is busy: retrying (\(attempt))")))
            }
        case .rateLimit(let limit):
            if limit.status == "rejected" { limitResetsAt = limit.resetsAt }
            ClaudeCode.report(limit)
        case .compacted:
            break
        case .turnEnd(_, _, _, _) where resultOwed:
            // The late `result` of a reply that already ended: the turn is over, whatever is listening now isn't it.
            resultOwed = false
            lastUsed = Date()
            if !persist, sink == nil { endSession = true }  // a helper's one-shot: done
        case .turnEnd(let isError, let text, let isUsageLimit, let resetsAt):
            if sink != nil {
                if isUsageLimit {
                    finishWith = .some(ClaudeError.usageLimit(resetsAt: resetsAt ?? limitResetsAt))
                } else if isError {
                    finishWith = .some(ClaudeError.cli(text ?? "the turn failed"))
                } else {
                    emit.append(.finish(reason: "stop"))
                    finishWith = .some(nil)
                    consumed.append("a:text")
                }
            }
            state = .idle
            lastUsed = Date()
            if isError || isUsageLimit { endSession = true }
            else if !persist { endSession = true }  // a helper's one-shot: done
        case .apiError(let text, let code):
            let lower = (text + " " + (code ?? "")).lowercased()
            if code == "authentication_failed" || lower.contains("authenticat") || lower.contains("oauth") {
                finishWith = .some(ClaudeError.notSignedIn)
            } else if lower.contains("usage limit") || lower.contains("hit your limit") || code == "rate_limit" {
                finishWith = .some(ClaudeError.usageLimit(resetsAt: limitResetsAt))
            } else if let v = ClaudeCLI.outdatedVersions(in: text) {
                ClaudeCode.recheckVersion()
                finishWith = .some(ClaudeError.outdated(found: v.found, needed: v.needed))
            } else {
                finishWith = .some(ClaudeError.cli(text.isEmpty ? (code ?? "error") : text))
            }
            endSession = true
        }
        let s = sink
        if finishWith != nil {
            sink = nil
            ticket = nil
            lastUsed = Date()
        }
        lock.unlock()

        for c in emit { s?.yield(c) }
        if let f = finishWith {
            if let err = f { s?.finish(throwing: err) } else { s?.finish() }
        }
        for (c, r) in resume { c.resume(returning: r) }
        if endSession { hub?.end(self) }
    }

    private func exited(_ status: Int32, process p: ClaudeProcess?) {
        let (current, tail) = withLock { (p != nil && process === p, p?.stderrTail ?? "") }
        guard current else { return }  // an old process, replaced by a restart
        let err: Error
        let lower = tail.lowercased()
        if lower.contains("auth") || lower.contains("login") || lower.contains("token") {
            err = ClaudeError.notSignedIn
        } else {
            err = ClaudeError.exited(status, String(tail.trimmingCharacters(in: .whitespacesAndNewlines).suffix(300)))
        }
        let s = withLock { () -> AsyncThrowingStream<ChatEvent, Error>.Continuation? in
            let s = sink; sink = nil; process = nil; return s
        }
        s?.finish(throwing: err)
        hub?.end(self)
    }

    /// Tool arguments as the MCP server writes them (compact, sorted keys), so streamed calls match CLI calls.
    static func canonical(_ json: String) -> String {
        guard let data = json.data(using: .utf8),
              let any = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else { return json }
        return MCPServer.compactJSON(MCPServer.jsonValue(any))
    }
}
