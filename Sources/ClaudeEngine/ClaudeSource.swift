import Foundation
import LLMClient

/// Claude as a model source: the user's Claude subscription, through the installed `claude` CLI run headless. The app
/// shows it as one more "server" whose models are always ready (nothing to start, nothing billed per second).
public enum ClaudeSource {
    /// The `LLMKey.serverID` of Claude models.
    public static let serverID = "claude-subscription"
    public static let serverName = "Claude (subscription)"
    /// `LLMModel.engine` of Claude models.
    public static let engine = "claude"
    /// What the CLI takes for `--model`, best first.
    public static let models: [ClaudeModelInfo] = [
        ClaudeModelInfo(id: "claude-opus-5-5", name: "Claude Opus 5.5"),
        ClaudeModelInfo(id: "claude-sonnet-5-5", name: "Claude Sonnet 5.5"),
        ClaudeModelInfo(id: "claude-haiku-5-5", name: "Claude Haiku 5.5"),
    ]
    /// The model helpers use in a Claude chat (task subagents, the auto reviewer, summaries, commit messages).
    public static let helperModel = "claude-haiku-5-5"
    /// `--effort` levels.
    public static let efforts = ["low", "medium", "high", "xhigh", "max"]
    /// Context window in tokens.
    public static let context = 1_000_000
    /// The `TokenFile` key of the long-lived token from `claude setup-token`.
    public static let tokenKey = "claude"

    public static func isClaude(_ serverID: String) -> Bool { serverID == Self.serverID }
    public static func isClaude(_ key: LLMKey) -> Bool { isClaude(key.serverID) }

    /// The model a helper of this chat uses: Haiku for a Claude chat (one engine per chat), the chat's own otherwise.
    public static func helperModel(for key: LLMKey) -> String { isClaude(key) ? helperModel : key.modelID }

    /// The catalog entry the app lists for each Claude model (always installed, vision, tools, thinking).
    public static func listingModels() -> [LLMModel] {
        models.map { m in
            var l = LLMModel(id: m.id, name: m.name, url: nil, repo: m.id, gpu: "Claude", count: 1, context: context)
            l.vision = true
            l.installed = true
            l.engine = engine
            l.toolParser = engine
            l.reasoningParser = engine
            l.efforts = efforts
            l.status = readyStatus
            return l
        }
    }

    /// Claude models are always ready: no GPU to start.
    public static var readyStatus: LLMStatus { LLMStatus(state: "ready") }
}

public struct ClaudeModelInfo: Sendable, Equatable {
    public let id: String
    public let name: String
}

/// The subscription's usage-limit state, as the CLI reported it with its last reply (`rate_limit_event`).
public struct ClaudeLimit: Sendable, Equatable {
    /// "allowed", "allowed_warning" (close to the limit) or "rejected" (reached).
    public var status: String
    /// When the window resets.
    public var resetsAt: Date?
    /// The window the state is about: "five_hour", "seven_day", "seven_day_opus", "seven_day_sonnet", …
    public var window: String?
    /// How much of the window is used, 0…1.
    public var used: Double?

    public init(status: String, resetsAt: Date? = nil, window: String? = nil, used: Double? = nil) {
        self.status = status
        self.resetsAt = resetsAt
        self.window = window
        self.used = used
    }

    /// The window in words: "5-hour", "weekly", "weekly Opus", …
    public var windowName: String {
        switch window {
        case "five_hour": return "5-hour"
        case "seven_day": return "weekly"
        case "seven_day_opus": return "weekly Opus"
        case "seven_day_sonnet": return "weekly Sonnet"
        case let w?: return w.replacingOccurrences(of: "_", with: " ")
        case nil: return "usage"
        }
    }

    /// The note Claude chats show, or nil when the limit is far (status "allowed").
    /// "Claude's weekly limit is 88% used. It resets Sat 09:00."
    public func notice(now: Date = Date()) -> String? {
        let reset = resetsAt.map { " It resets " + Self.when($0, now: now) + "." } ?? ""
        switch status {
        case "allowed_warning":
            let pct = used.map { " \(Int(($0 * 100).rounded()))%" } ?? " nearly"
            return "Claude's \(windowName) limit is\(pct) used.\(reset)"
        case "rejected":
            return "Claude's \(windowName) limit is reached.\(reset)"
        default:
            return nil
        }
    }

    /// "at 14:00" within a day, "Sat 09:00" further off.
    static func when(_ date: Date, now: Date) -> String {
        let f = DateFormatter()
        if date.timeIntervalSince(now) < 20 * 3600 {
            f.setLocalizedDateFormatFromTemplate("jmm")
            return "at " + f.string(from: date)
        }
        f.setLocalizedDateFormatFromTemplate("EEEjmm")
        return f.string(from: date)
    }
}

public enum ClaudeError: LocalizedError, Equatable {
    /// No `claude` binary was found.
    case notInstalled
    /// No token saved (Settings › Claude), or the CLI refused it.
    case notSignedIn
    /// The installed `claude` is too old for these models (the version found, the one needed).
    case outdated(found: String, needed: String)
    /// The subscription's usage limit was hit; when it resets, if the CLI said.
    case usageLimit(resetsAt: Date?)
    /// The CLI reported an error (its text).
    case cli(String)
    /// The process ended in the middle of a reply (exit status, the end of its stderr).
    case exited(Int32, String)

    public var errorDescription: String? {
        switch self {
        case .notInstalled:
            return "Claude Code isn't installed: install the claude CLI (https://claude.com/claude-code), then try again."
        case .notSignedIn:
            return "Sign in to Claude first: Settings › Claude › Get a Token, then paste it there."
        case .outdated(let found, let needed):
            return "Claude Code \(found) is too old for Claude chats: they need \(needed) or newer. Run “claude update” in Terminal (or reinstall Claude Code), then try again."
        case .usageLimit(let at):
            let when = at.map { " It resets at " + DateFormatter.localizedString(from: $0, dateStyle: .none, timeStyle: .short) + "." } ?? ""
            return "Your Claude usage limit is reached.\(when) Switch this chat to another model, or wait."
        case .cli(let text):
            return "Claude: \(text)"
        case .exited(let code, let tail):
            return "Claude Code stopped (exit \(code))" + (tail.isEmpty ? "." : ": \(tail)")
        }
    }
}

/// How the app launches the CLI, set once at start (`ClaudeCode.configure`).
public struct ClaudeLaunch: Sendable {
    /// The `claude` binary; nil: `ClaudeCLI.locate()`.
    public var binary: URL?
    /// `CLAUDE_CONFIG_DIR`: AIStudio's own folder, so its sessions stay out of the user's `~/.claude`.
    public var configDir: URL
    /// The processes' working folder (empty; tools run in the app, not there).
    public var workDir: URL
    /// The long-lived subscription token (`CLAUDE_CODE_OAUTH_TOKEN`), read when a process starts.
    public var token: @Sendable () -> String?

    public init(binary: URL? = nil, configDir: URL, workDir: URL, token: @escaping @Sendable () -> String?) {
        self.binary = binary
        self.configDir = configDir
        self.workDir = workDir
        self.token = token
    }

    /// `~/Library/Application Support/AIStudio/claude` (and its `work` folder), token from nowhere.
    public static var standard: ClaudeLaunch {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = support.appendingPathComponent("AIStudio/claude", isDirectory: true)
        return ClaudeLaunch(configDir: dir, workDir: dir.appendingPathComponent("work", isDirectory: true), token: { nil })
    }
}

/// The app's entry points.
public enum ClaudeCode {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var _launch = ClaudeLaunch.standard

    public static var launch: ClaudeLaunch {
        lock.lock(); defer { lock.unlock() }
        return _launch
    }

    public static func configure(_ launch: ClaudeLaunch) {
        lock.lock(); _launch = launch; lock.unlock()
    }

    /// One model step, like `OpenAIChatClient.stream`: text, thinking and tool calls of the next assistant message.
    /// The tools run in the caller (the agent loop); their results come back as `.tool` messages in the next request.
    public static func stream(_ request: ChatRequest) -> AsyncThrowingStream<ChatEvent, Error> {
        ClaudeHub.shared.stream(request)
    }

    /// Ends every CLI process (the app is quitting).
    public static func shutdown() { ClaudeHub.shared.shutdownAll() }

    /// CLI processes alive now (smoke tests).
    public static var liveSessions: Int { ClaudeHub.shared.sessionCount }

    /// The binary that would be used, if any.
    public static var cli: URL? { launch.binary ?? ClaudeCLI.locate() }

    /// The oldest `claude` that runs every listed model (Opus 5.5 needs 2.1.280; checked 4 Dec 2026).
    public static let minimumVersion = "2.1.280"
    nonisolated(unsafe) private static var checkedVersion: (binary: String, version: String?)?

    /// The installed CLI's version ("2.1.337"), read once per binary (runs `claude --version`: not on the main thread).
    public static func installedVersion() -> String? {
        guard let binary = cli else { return nil }
        lock.lock()
        if let c = checkedVersion, c.binary == binary.path { lock.unlock(); return c.version }
        let l = _launch
        lock.unlock()
        let v = ClaudeCLI.readVersion(binary, launch: l)
        lock.lock(); checkedVersion = (binary.path, v); lock.unlock()
        NotificationCenter.default.post(name: versionChecked, object: nil)
        return v
    }

    /// Posted (on any thread) whenever the CLI's version has been read.
    public static let versionChecked = Notification.Name("ClaudeCode.versionChecked")

    /// `.outdated` when the installed CLI is older than `minimumVersion` (nil when it's fine or can't be told).
    /// Reads the version if it hasn't been yet: not on the main thread.
    public static func versionProblem() -> ClaudeError? {
        problem(installedVersion())
    }

    /// The same from a version already read, without running anything (nil until `installedVersion` ran).
    public static func cachedVersionProblem() -> ClaudeError? {
        guard let binary = cli else { return nil }
        lock.lock()
        let c = checkedVersion
        lock.unlock()
        guard let c, c.binary == binary.path else { return nil }
        return problem(c.version)
    }

    private static func problem(_ v: String?) -> ClaudeError? {
        guard let v, ClaudeCLI.isOlder(v, than: minimumVersion) else { return nil }
        return .outdated(found: v, needed: minimumVersion)
    }

    /// Tests: as if `binary --version` had printed `version`.
    static func noteVersion(_ version: String?, for binary: URL) {
        lock.lock(); checkedVersion = (binary.path, version); lock.unlock()
    }

    /// Reads the version again next time (the user may have updated the CLI).
    public static func recheckVersion() { lock.lock(); checkedVersion = nil; lock.unlock() }

    nonisolated(unsafe) private static var _limit: ClaudeLimit?
    nonisolated(unsafe) private static var _onLimit: (@Sendable (ClaudeLimit) -> Void)?

    /// The usage-limit state the CLI reported last (nil until a reply came back).
    public static var limit: ClaudeLimit? {
        lock.lock(); defer { lock.unlock() }
        return _limit
    }

    /// Called (on the hub's thread) whenever the CLI reports the usage-limit state, with every reply.
    public static var onLimit: (@Sendable (ClaudeLimit) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _onLimit }
        set { lock.lock(); _onLimit = newValue; lock.unlock() }
    }

    static func report(_ limit: ClaudeLimit) {
        lock.lock()
        _limit = limit
        let handler = _onLimit
        lock.unlock()
        handler?(limit)
    }
}
