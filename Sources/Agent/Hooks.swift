import CryptoKit
import Darwin
import Foundation

/// When a hook runs (Claude Code's event names).
public enum HookEvent: String, CaseIterable, Sendable {
    case preToolUse = "PreToolUse"
    case postToolUse = "PostToolUse"
    case userPromptSubmit = "UserPromptSubmit"
    case stop = "Stop"
    case sessionStart = "SessionStart"

    /// Events whose hooks are chosen by the tool's name.
    var usesMatcher: Bool { self == .preToolUse || self == .postToolUse }
}

/// One hook command from a settings file.
public struct HookCommand: Equatable, Sendable {
    public var event: HookEvent
    public var matcher: String
    public var command: String
    public var timeout: Double
    public var source: URL

    public init(event: HookEvent, matcher: String = "", command: String, timeout: Double = 60, source: URL) {
        self.event = event
        self.matcher = matcher
        self.command = command
        self.timeout = timeout
        self.source = source
    }
}

/// What one hook command did.
public struct HookResult: Sendable {
    public var command: HookCommand
    public var exitCode: Int32
    public var stdout: String
    public var stderr: String
    public var timedOut: Bool
    public var seconds: Double

    public init(command: HookCommand, exitCode: Int32, stdout: String = "", stderr: String = "", timedOut: Bool = false,
                seconds: Double = 0) {
        self.command = command
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
        self.timedOut = timedOut
        self.seconds = seconds
    }
}

/// The hooks of one chat, and how to run them.
public struct HookSet: Sendable {
    public var commands: [HookCommand]
    /// The working folder of the commands (the project root, else the home folder).
    public var root: URL?
    /// The chat's id.
    public var sessionID: String
    /// What the hooks asked for during a run (`continue: false`).
    public let state = State()

    public init(commands: [HookCommand], root: URL? = nil, sessionID: String = "") {
        self.commands = commands
        self.root = root
        self.sessionID = sessionID
    }

    /// A hook said the agent's reply should end: the loop takes it after the current step.
    public final class State: @unchecked Sendable {
        private let lock = NSLock()
        private var reason: String?
        public init() {}
        public func requestStop(_ why: String) { lock.withLock { reason = reason ?? why } }
        public func takeStop() -> String? { lock.withLock { defer { reason = nil }; return reason } }
    }

    // MARK: files

    /// ~/Library/Application Support/AIStudio/settings.json: hooks for every agent chat.
    public static var appSettingsFile: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AIStudio/settings.json")
    }

    /// A project's hook files, in the order they are read.
    public static func projectFiles(_ root: URL) -> [URL] {
        [root.appendingPathComponent(".claude/settings.json"),
         root.appendingPathComponent(".claude/settings.local.json"),
         root.appendingPathComponent(".aistudio/settings.json")]
    }

    /// The label a file's errors are listed under.
    public static func label(_ file: URL) -> String { file.deletingLastPathComponent().lastPathComponent + "/" + file.lastPathComponent }

    /// The hooks in one settings file (other keys, other events and non-command hooks are ignored).
    public static func parse(_ file: URL) -> (hooks: [HookCommand], error: String?) {
        guard let data = try? Data(contentsOf: file) else { return ([], nil) }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ([], "not a JSON object")
        }
        guard let hooks = obj["hooks"] else { return ([], nil) }
        guard let byEvent = hooks as? [String: Any] else { return ([], "\"hooks\" is not an object") }
        var out: [HookCommand] = []
        for event in HookEvent.allCases {
            guard let groups = byEvent[event.rawValue] as? [[String: Any]] else { continue }
            for group in groups {
                let matcher = group["matcher"] as? String ?? ""
                for h in group["hooks"] as? [[String: Any]] ?? [] {
                    guard (h["type"] as? String) == "command", let cmd = h["command"] as? String,
                          !cmd.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
                    let t = (h["timeout"] as? NSNumber)?.doubleValue ?? 60
                    out.append(HookCommand(event: event, matcher: matcher, command: cmd, timeout: t > 0 ? t : 60, source: file))
                }
            }
        }
        return (out, nil)
    }

    /// Every hook of the project's files (when `includeProject`) and the app's file, merged; parse errors by file.
    public static func load(root: URL?, app: URL = appSettingsFile, includeProject: Bool) -> (hooks: [HookCommand], errors: [String: String]) {
        var hooks: [HookCommand] = []
        var errors: [String: String] = [:]
        var files: [URL] = []
        if includeProject, let root { files += projectFiles(root) }
        files.append(app)
        for f in files {
            let r = parse(f)
            hooks += r.hooks
            if let e = r.error { errors[label(f)] = e }
        }
        return (hooks, errors)
    }

    // MARK: matching

    /// Our tool names and Claude Code's.
    public static let aliases: [String: String] = [
        "run_command": "Bash", "edit_file": "Edit", "multi_edit": "MultiEdit", "write_file": "Write", "read_file": "Read", "search": "Grep",
        "list_files": "Glob", "web_fetch": "WebFetch", "web_search": "WebSearch", "task": "Task", "todo_write": "TodoWrite",
    ]

    static func matches(_ matcher: String, tool: String) -> Bool {
        let m = matcher.trimmingCharacters(in: .whitespaces)
        if m.isEmpty || m == "*" { return true }
        let names = [tool] + (aliases[tool].map { [$0] } ?? [])
        if let re = try? NSRegularExpression(pattern: "^(?:\(m))$") {
            return names.contains { re.firstMatch(in: $0, range: NSRange($0.startIndex..., in: $0)) != nil }
        }
        return names.contains(m)
    }

    /// The hooks to run for an event (and a tool: its name is tested against the matchers).
    public func matching(_ event: HookEvent, tool: String?) -> [HookCommand] {
        commands.filter { c in
            guard c.event == event else { return false }
            guard event.usesMatcher else { return true }
            return Self.matches(c.matcher, tool: tool ?? "")
        }
    }

    // MARK: running

    static let outputLimit = 20_000

    /// Runs the matching hooks at the same time and returns their results in order.
    public func run(_ event: HookEvent, tool: String? = nil, input: [String: Any]) async -> [HookResult] {
        let hooks = matching(event, tool: tool)
        guard !hooks.isEmpty else { return [] }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let cwd = root ?? home
        var obj = input
        obj["session_id"] = sessionID
        obj["transcript_path"] = ""
        obj["cwd"] = cwd.path
        obj["hook_event_name"] = event.rawValue
        if let tool, event.usesMatcher { obj["tool_name"] = Self.aliases[tool] ?? tool }
        if var ti = obj["tool_input"] as? [String: Any], let p = ti["path"], ti["file_path"] == nil {
            ti["file_path"] = p
            obj["tool_input"] = ti
        }
        let payload = JSONSerialization.isValidJSONObject(obj)
            ? ((try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])) ?? Data("{}".utf8)) : Data("{}".utf8)
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = ShellRunner.loginPath
        if let root {
            env["CLAUDE_PROJECT_DIR"] = root.path
            env["AISTUDIO_PROJECT_DIR"] = root.path
        }
        let environment = env
        let results = await withTaskGroup(of: (Int, HookResult).self) { g in
            for (i, h) in hooks.enumerated() {
                g.addTask {
                    let r = await withCheckedContinuation { (cont: CheckedContinuation<HookResult, Never>) in
                        DispatchQueue.global(qos: .userInitiated).async {
                            cont.resume(returning: Self.runBlocking(h, input: payload, cwd: cwd, env: environment))
                        }
                    }
                    return (i, r)
                }
            }
            var out = [HookResult?](repeating: nil, count: hooks.count)
            for await (i, r) in g { out[i] = r }
            return out.compactMap { $0 }
        }
        let project = root?.lastPathComponent
        for r in results { HookLog.shared.add(r, event: event, project: project) }
        return results
    }

    private final class Collector: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        func read(_ h: FileHandle) {
            while true {
                let chunk = h.availableData
                if chunk.isEmpty { break }
                lock.withLock { if data.count < 200_000 { data.append(chunk) } }
            }
        }
        var text: String {
            let s = String(decoding: lock.withLock { data }, as: UTF8.self)
            return s.count > HookSet.outputLimit ? String(s.prefix(HookSet.outputLimit)) + "\n… [cut]" : s
        }
    }

    static func runBlocking(_ h: HookCommand, input: Data, cwd: URL, env: [String: String]) -> HookResult {
        let start = Date()
        func fail(_ why: String) -> HookResult {
            HookResult(command: h, exitCode: -1, stderr: why, seconds: Date().timeIntervalSince(start))
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = ["-c", h.command]
        p.currentDirectoryURL = cwd
        p.environment = env
        let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = errPipe
        let done = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in done.signal() }
        do { try p.run() } catch { return fail("couldn't start the hook: \(error.localizedDescription)") }
        let writer = inPipe.fileHandleForWriting
        _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
        let readers = DispatchGroup()
        let out = Collector(), err = Collector()
        for (h, c) in [(outPipe.fileHandleForReading, out), (errPipe.fileHandleForReading, err)] {
            readers.enter()
            DispatchQueue.global().async { c.read(h); readers.leave() }
        }
        DispatchQueue.global().async {
            try? writer.write(contentsOf: input)
            try? writer.close()
        }
        var timedOut = false
        if done.wait(timeout: .now() + h.timeout) == .timedOut {
            timedOut = true
            p.terminate()
            if done.wait(timeout: .now() + 2) == .timedOut {
                kill(p.processIdentifier, SIGKILL)
                _ = done.wait(timeout: .now() + 2)
            }
        }
        // Something it started may still hold the pipes: take what came.
        _ = readers.wait(timeout: .now() + 1)
        return HookResult(command: h, exitCode: timedOut ? -1 : p.terminationStatus, stdout: out.text, stderr: err.text,
                          timedOut: timedOut, seconds: Date().timeIntervalSince(start))
    }
}

/// What a set of hook results asks for.
public struct HookDecision: Equatable, Sendable {
    public enum Permission: Int, Sendable { case allow, ask }
    /// The reason when a hook blocks (exit 2, `decision: "block"`, `permissionDecision: "deny"`, `continue: false`).
    public var block: String?
    /// PreToolUse: `allow` skips the permission decision, `ask` always asks the user (a block wins over both).
    public var permission: Permission?
    /// Text for the model (`additionalContext`; plain stdout for UserPromptSubmit and SessionStart).
    public var context: String?
    /// `continue: false`: the agent's reply ends (with this reason).
    public var stopReason: String?

    public init(block: String? = nil, permission: Permission? = nil, context: String? = nil, stopReason: String? = nil) {
        self.block = block
        self.permission = permission
        self.context = context
        self.stopReason = stopReason
    }

    /// Combines several hooks: any block wins over ask, ask over allow; contexts are joined with blank lines.
    public static func combine(_ results: [HookResult], event: HookEvent) -> HookDecision {
        var d = HookDecision()
        var blocks: [String] = []
        var contexts: [String] = []
        func trimmed(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }
        for r in results {
            guard !r.timedOut else { continue }
            if r.exitCode == 2 {
                let why = trimmed(r.stderr)
                blocks.append(why.isEmpty ? "Blocked by a hook." : why)
                continue
            }
            guard r.exitCode == 0 else { continue }
            let out = trimmed(r.stdout)
            guard !out.isEmpty else { continue }
            guard out.hasPrefix("{"), let obj = try? JSONSerialization.jsonObject(with: Data(out.utf8)) as? [String: Any] else {
                if event == .userPromptSubmit || event == .sessionStart { contexts.append(out) }
                continue
            }
            func reason(_ s: String?) -> String { s.map(trimmed).flatMap { $0.isEmpty ? nil : $0 } ?? "Blocked by a hook." }
            if (obj["decision"] as? String) == "block" { blocks.append(reason(obj["reason"] as? String)) }
            if (obj["decision"] as? String) == "approve" { d.permission = d.permission ?? .allow }
            let specific = obj["hookSpecificOutput"] as? [String: Any]
            switch specific?["permissionDecision"] as? String {
            case "deny": blocks.append(reason(specific?["permissionDecisionReason"] as? String))
            case "ask": d.permission = .ask
            case "allow": d.permission = d.permission ?? .allow
            default: break
            }
            if let c = specific?["additionalContext"] as? String, !trimmed(c).isEmpty { contexts.append(trimmed(c)) }
            if (obj["continue"] as? Bool) == false {
                let why = reason((obj["stopReason"] as? String) ?? "Stopped by a hook.")
                d.stopReason = d.stopReason ?? why
                blocks.append(why)
            }
        }
        d.block = blocks.isEmpty ? nil : blocks.joined(separator: "\n")
        d.context = contexts.isEmpty ? nil : contexts.joined(separator: "\n\n")
        return d
    }
}

/// Project hooks run only after the user trusts those exact files (the project's path and the SHA-256 of their bytes).
public struct HookTrust {
    let defaults: UserDefaults
    static let key = "hooksTrustedProjects"

    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    /// The hash of the project's hook files; nil when they hold no hooks.
    private func hash(_ root: URL) -> String? {
        var all = Data()
        var any = false
        for f in HookSet.projectFiles(root) {
            guard let data = try? Data(contentsOf: f) else { continue }
            all.append(data)
            if !HookSet.parse(f).hooks.isEmpty { any = true }
        }
        guard any else { return nil }
        return SHA256.hash(data: all).map { String(format: "%02x", $0) }.joined()
    }

    private func path(_ root: URL) -> String { root.standardizedFileURL.path }

    /// True when the project has no hooks, or the user trusted their current contents.
    public func isTrusted(_ root: URL) -> Bool {
        guard let h = hash(root) else { return true }
        return (defaults.dictionary(forKey: Self.key) as? [String: String])?[path(root)] == h
    }

    public func trust(_ root: URL) {
        guard let h = hash(root) else { return }
        var d = (defaults.dictionary(forKey: Self.key) as? [String: String]) ?? [:]
        d[path(root)] = h
        defaults.set(d, forKey: Self.key)
    }

    public func revoke(_ root: URL) {
        var d = (defaults.dictionary(forKey: Self.key) as? [String: String]) ?? [:]
        d[path(root)] = nil
        defaults.set(d, forKey: Self.key)
    }
}

/// The hooks that ran lately, newest first (the settings list them).
public final class HookLog: @unchecked Sendable {
    public static let shared = HookLog()

    public struct Entry: Identifiable, Sendable {
        public let id = UUID()
        public var date: Date
        public var event: HookEvent
        public var command: String
        public var exitCode: Int32
        public var timedOut: Bool
        public var seconds: Double
        /// The first line of what it wrote to stderr.
        public var stderr: String
        public var project: String?
    }

    private let lock = NSLock()
    private var _entries: [Entry] = []
    private var _counter = 0
    static let limit = 100

    public init() {}

    /// Newest first, at most 100.
    public var entries: [Entry] { lock.withLock { _entries } }
    /// Goes up with every entry: a view polls it to redraw.
    public var counter: Int { lock.withLock { _counter } }
    public var onChange: (@Sendable () -> Void)?

    public func add(_ r: HookResult, event: HookEvent, project: String?) {
        let line = r.stderr.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let e = Entry(date: Date(), event: event, command: r.command.command, exitCode: r.exitCode, timedOut: r.timedOut,
                      seconds: r.seconds, stderr: line, project: project)
        lock.withLock {
            _entries.insert(e, at: 0)
            if _entries.count > Self.limit { _entries.removeLast(_entries.count - Self.limit) }
            _counter += 1
        }
        onChange?()
    }

    public func clear() {
        lock.withLock { _entries = []; _counter += 1 }
        onChange?()
    }
}
