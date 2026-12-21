import Foundation
import LLMClient

/// A tool call's arguments (the model's JSON), with typed getters.
public struct ToolArgs: @unchecked Sendable {
    public let raw: [String: Any]

    public init(json: String) throws {
        let trimmed = json.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { raw = [:]; return }
        guard let obj = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8)) as? [String: Any] else {
            throw ToolError("the arguments aren't a JSON object: \(trimmed.prefix(200))")
        }
        raw = obj
    }

    public init(_ raw: [String: Any]) { self.raw = raw }

    public func string(_ key: String) -> String? { raw[key] as? String }
    public func int(_ key: String) -> Int? { (raw[key] as? Int) ?? (raw[key] as? Double).map(Int.init) ?? (raw[key] as? String).flatMap(Int.init) }
    public func bool(_ key: String) -> Bool { Self.flag(raw[key]) ?? false }

    /// A yes/no argument however the model wrote it: true, "true", "True" (Python's spelling, which some models'
    /// tool-call formats send as text: Edge0's engine sent "background": "True"), 1 / "1", "yes"; nil when absent
    /// or not a yes/no.
    public static func flag(_ v: Any?) -> Bool? {
        if let b = v as? Bool { return b }
        guard let s = (v as? String)?.trimmingCharacters(in: .whitespaces).lowercased() else { return nil }
        if ["true", "1", "yes"].contains(s) { return true }
        if ["false", "0", "no"].contains(s) { return false }
        return nil
    }

    public func required(_ key: String) throws -> String {
        guard let s = string(key) else { throw ToolError("missing \"\(key)\"") }
        return s
    }
}

public struct ToolError: LocalizedError, Equatable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// What a call will do, shown on its card and in a permission request.
public struct ToolPreview: Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case read, diff, command, todo, graph, run }
    public var kind: Kind
    /// "Read Sources/App.swift", "Edit README.md", "Run swift build".
    public var title: String
    /// A unified diff, a command, or nothing.
    public var detail: String?
    public var added = 0
    public var removed = 0
    /// Every path the call touches, resolved (for the in-project check).
    public var paths: [URL] = []
    public var command: String?
    /// The host a `.network` call reads from (for the permission rules and "Always allow").
    public var domain: String?
    /// The app an `.observe` or `.control` call acts on (`UIApp.ruleKey`, for the rules) and its name (for the card).
    public var app: String?
    public var appName: String?
    /// Decides the call's permission in place of the tool's own effect (a task tool that starts an edit agent).
    public var effect: ToolEffect?
    /// A reason this call must be asked even where it would be allowed.
    public var alwaysAsk: String?

    public init(kind: Kind, title: String, detail: String? = nil, paths: [URL] = [], command: String? = nil) {
        self.kind = kind
        self.title = title
        self.detail = detail
        self.paths = paths
        self.command = command
    }
}

/// A tool's result: the text the model gets, whether it failed, and images for it to look at.
public struct ToolOutput: Equatable, Sendable {
    public var text: String
    public var isError: Bool
    /// `data:` URLs (JPEG), sent to a vision model after the tool results.
    public var images: [String]
    /// What the card shows once the call is done, in place of the preview's detail (an answered question's summary).
    public var detail: String?
    /// Videos for a model that takes them (URLs the server accepts, e.g. `upload:<name>`), sent with the images.
    public var videos: [String] = []
    /// Local files the card shows (a recording's MP4).
    public var attachments: [URL] = []
    public init(_ text: String, isError: Bool = false, images: [String] = [], detail: String? = nil,
                videos: [String] = [], attachments: [URL] = []) {
        self.text = text
        self.isError = isError
        self.images = images
        self.detail = detail
        self.videos = videos
        self.attachments = attachments
    }
}

/// What tools share during a run: the project folder, which files were read (and when), the to-do list.
public final class ToolContext: @unchecked Sendable {
    public let root: URL
    private let lock = NSLock()
    private var stamps: [String: Date] = [:]
    private var _todos: [Todo] = []
    /// Streams a running command's output to its card: (call id, chunk).
    public var onOutput: (@Sendable (String, String) -> Void)?
    /// Asks the user the questions of an `ask_user` call (call id, questions) and waits: one answer per question, or
    /// nil when they skipped them (or nobody can answer: no UI).
    public var askUser: (@Sendable (String, [UserQuestion]) async -> [UserAnswer]?)?
    /// Shows an `exit_plan` plan for approval (call id, plan markdown) and waits for the answer (nil: no UI).
    public var approvePlan: (@Sendable (String, String) async -> PlanAnswer)?
    /// Opens a page in the chat's Browser tab (call id, address, take a screenshot) and waits for it to load (nil: no
    /// browser here).
    public var openPage: (@Sendable (String, URL, Bool) async -> PageView)?
    /// Reads one of the user's terminals in this chat (which: a number or part of a title, nil: the shown one; how many
    /// lines): its name, folder and last lines; nil when none is open.
    public var readTerminal: (@Sendable (String?, Int) async -> String?)?
    /// Saves files before the agent changes them, so the user can rewind (nil: no checkpoints).
    public var checkpoints: CheckpointStore?
    /// The user message the current reply answers: what checkpoints are filed under.
    public var turnID: UUID?
    /// Commands left running in the background (`run_command` with `background`); outlive one reply.
    public var jobs: BackgroundJobs?
    /// Starts and talks to other sessions (nil: this chat can't).
    public var sessions: (any SessionHost)?
    /// Starts flows (multi-agent scripts) for this chat (nil: this chat can't).
    public var flows: (any FlowHost)?
    /// What the flow tool's approval card shows; the app sets it.
    public var flowLimits: (concurrency: Int, maxAgents: Int) = (4, 30)
    /// Subfolder AGENTS.md / CLAUDE.md files already given to the model; `read_file` adds new ones (nil: never).
    public var instructions: InstructionTracker?
    /// Where long tool results are saved whole (nil: `ToolOutputSpill.defaultFolder`).
    public var spillFolder: URL?
    public var outputFolder: URL { spillFolder ?? ToolOutputSpill.defaultFolder }
    /// Folders outside the project that may be read without asking (the skills' folders).
    public var readRoots: [URL] = []
    /// Sees and drives other apps for the `ui_*` tools (nil: not on this Mac, or not in this chat).
    public var ui: (any UIDriving)?
    /// Drives MetalGraphics apps through their automation instead of `ui`: this app itself (where `ownPID` is then
    /// allowed) and another that serves an automation session (nil: accessibility only, and this app refused).
    public var automation: (any UIAutomationRouting)?
    /// This process, which the `ui_*` tools refuse to drive (tests set another).
    /// Commands run inside this sandbox (nil: unrestricted).
    public var sandbox: CommandSandbox?
    public var ownPID: Int32 = ProcessInfo.processInfo.processIdentifier
    /// The model sees images (the loop sets it from its config): `ui_*` actions then return a screenshot.
    public var vision = false
    /// Uploads a local video for a model that takes video and returns the URL to send (nil: the model doesn't).
    public var uploadVideo: (@Sendable (URL) async throws -> String)?
    /// Files a wake-up (`wake_me`): the chat gets a message at that time (nil: this chat can't be woken).
    public var scheduleWake: (@Sendable (Wakeup) -> Void)?
    private var _hooks: HookSet?
    /// The chat's hooks (nil: none run).
    public var hooks: HookSet? {
        get { lock.withLock { _hooks } }
        set { lock.withLock { _hooks = newValue } }
    }
    private var _callID = ""
    private var _deferred: Set<String> = []
    private var _loaded: Set<String> = []
    /// Names of the tools sent as stubs in this run (the loop sets it from its config).
    public var deferred: Set<String> {
        get { lock.withLock { _deferred } }
        set { lock.withLock { _deferred = newValue } }
    }
    /// Deferred tools whose parameters the model has loaded in this chat.
    public var loadedTools: Set<String> {
        get { lock.withLock { _loaded } }
        set { lock.withLock { _loaded = newValue } }
    }
    public func markLoaded(_ names: [String]) { lock.withLock { _loaded.formUnion(names) } }
    /// Forgets what was loaded (the schemas left with the old messages).
    public func resetLoadedTools() { lock.withLock { _loaded = [] } }
    private var _mode = PermissionMode.ask
    /// The call being run. Calls run at the same time (`task`) each see their own, through `ToolCallScope`.
    public var callID: String {
        get { ToolCallScope.id ?? lock.withLock { _callID } }
        set { lock.withLock { _callID = newValue } }
    }
    private var _effort: String?
    private var _modeNote: PermissionMode?
    /// Takes the messages the user sent while the reply runs (nil: they wait for the reply to end). The loop calls it
    /// before each step after the first and gives the model what it returns.
    public var userMessages: (@Sendable () async -> [String])?
    /// The permission mode now: the loop starts it from its config, and `exit_plan` changes it.
    public var mode: PermissionMode {
        get { lock.withLock { _mode } }
        set { lock.withLock { _mode = newValue } }
    }
    /// The thinking effort of the next request: the loop starts it from its config, the user may change it mid-reply.
    public var reasoningEffort: String? {
        get { lock.withLock { _effort } }
        set { lock.withLock { _effort = newValue } }
    }
    /// The user switched the mode while a reply runs: later calls are decided by it, and the next request tells the
    /// model (whose system prompt describes the old mode). Tools that change the mode (`exit_plan`) set `mode`.
    public func userChangedMode(_ m: PermissionMode) {
        lock.withLock { _mode = m; _modeNote = m }
    }
    /// The mode the user switched to since the last request, once.
    func takeModeNote() -> PermissionMode? {
        lock.withLock { defer { _modeNote = nil }; return _modeNote }
    }

    public struct Todo: Codable, Equatable, Sendable {
        public var content: String
        public var status: String  // pending, in_progress, completed
        /// What's being done while the step is in progress, e.g. "Running the tests" (nil in old lists).
        public var activeForm: String?

        public init(content: String, status: String, activeForm: String? = nil) {
            self.content = content
            self.status = status
            self.activeForm = activeForm
        }
    }

    /// Seeds the list (the one the chat already shows) before a run.
    public func seedTodos(_ t: [Todo]) { setTodos(t) }

    public init(root: URL) { self.root = root.standardizedFileURL.resolvingSymlinksInPath() }

    public var todos: [Todo] { lock.withLock { _todos } }
    func setTodos(_ t: [Todo]) { lock.withLock { _todos = t } }

    /// A path from the model, relative to the project or absolute.
    public func resolve(_ path: String) -> URL {
        let expanded = (path as NSString).expandingTildeInPath
        let url = expanded.hasPrefix("/") ? URL(fileURLWithPath: expanded) : root.appendingPathComponent(expanded)
        return url.standardizedFileURL.resolvingSymlinksInPath()
    }

    public func inProject(_ url: URL) -> Bool { Self.contains(root, url) }

    /// Reads of `url` are free: it's in the project or in one of `readRoots`.
    public func canRead(_ url: URL) -> Bool { inProject(url) || readRoots.contains { Self.contains($0, url) } || Self.contains(outputFolder, url) }

    static func contains(_ folder: URL, _ url: URL) -> Bool {
        let f = canonicalPath(folder), p = canonicalPath(url)
        let r = f.hasSuffix("/") ? f : f + "/"
        return p == f || p.hasPrefix(r)
    }

    /// Both sides of a comparison in one form: symlinks resolved, and `/private/tmp`, `/private/var`, `/private/etc`
    /// written as `/tmp`… (resolvingSymlinksInPath drops `/private` only for paths that exist, so a new file's path
    /// would otherwise keep it while its folder's loses it).
    static func canonicalPath(_ url: URL) -> String {
        var p = url.standardizedFileURL.resolvingSymlinksInPath().path
        for top in ["/tmp", "/var", "/etc"] where p == "/private" + top || p.hasPrefix("/private" + top + "/") {
            p.removeFirst("/private".count)
        }
        return p
    }

    /// The path as shown: relative to the project when inside it.
    public func display(_ url: URL) -> String {
        inProject(url) ? String(url.path.dropFirst(root.path.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/")) : url.path
    }

    func markRead(_ url: URL) { lock.withLock { stamps[url.path] = Self.modified(url) } }

    /// The files read or written so far (path → modification date at the time), to carry into the chat's next run.
    public var reads: [String: Date] { lock.withLock { stamps } }

    /// Reads from the chat's earlier runs, so the model needn't read a file again before every edit. A file that
    /// changed on disk since still needs a fresh read (`checkFresh`).
    public func seedReads(_ r: [String: Date]) { lock.withLock { stamps.merge(r) { now, _ in now } } }

    /// Edits need a fresh read: the file was read in this chat and hasn't changed on disk since. With `unreadOK`, a
    /// file never read in this chat may be edited (edit_file and multi_edit: their exact old_string match shows the
    /// model knows the text it replaces; models often edit straight from search results), but a stale read still fails.
    func checkFresh(_ url: URL, unreadOK: Bool = false) throws {
        let stamp = lock.withLock { stamps[url.path] }
        guard let stamp else {
            if unreadOK { return }
            throw ToolError("read \(display(url)) first (read_file), then edit it")
        }
        if let now = Self.modified(url), now > stamp {
            throw ToolError("\(display(url)) changed on disk since it was read: read it again before editing")
        }
    }

    static func modified(_ url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }
}

/// The id of the tool call a task runs, for calls run at the same time (see `ToolContext.callID`).
public enum ToolCallScope {
    @TaskLocal public static var id: String?
}

/// The user's answer to an `exit_plan` plan.
public enum PlanAnswer: Equatable, Sendable {
    /// Go ahead, in this mode (`.acceptEdits` or `.ask`).
    case approve(PermissionMode)
    /// Not yet: keep planning, with the user's note (if any).
    case keepPlanning(String?)
}

public protocol AgentTool: Sendable {
    var name: String { get }
    var description: String { get }
    var parameters: JSONValue { get }
    var effect: ToolEffect { get }
    func preview(_ args: ToolArgs, _ ctx: ToolContext) throws -> ToolPreview
    func run(_ args: ToolArgs, _ ctx: ToolContext) async throws -> ToolOutput
}

extension AgentTool {
    public var spec: ToolSpec { ToolSpec(name: name, description: description, parameters: parameters) }
}

func schema(_ props: [String: (String, String)], required: [String], extra: [String: JSONValue] = [:]) -> JSONValue {
    var p: [String: JSONValue] = [:]
    for (k, (type, desc)) in props { p[k] = .object(["type": .string(type), "description": .string(desc)]) }
    for (k, v) in extra { p[k] = v }
    return .object(["type": .string("object"), "properties": .object(p), "required": .array(required.map(JSONValue.string))])
}

/// Long output for the model: the head and the tail, with how much was left out.
func clip(_ s: String, max: Int = 30_000) -> String {
    guard s.count > max else { return s }
    let half = max / 2
    return String(s.prefix(half)) + "\n… [\(s.count - max) characters left out] …\n" + String(s.suffix(half))
}

// MARK: the coding tools

public struct ReadFileTool: AgentTool {
    public init() {}
    public let name = "read_file"
    public let description = "Read a text file: returns numbered lines (up to 2000; use offset and limit for more). Read a file before editing it. An image file (PNG, JPEG, GIF, WebP, HEIC, TIFF, BMP) comes back as the picture itself, for models that see images."
    public var parameters: JSONValue {
        schema(["path": ("string", "File path, relative to the project or absolute"),
                "offset": ("integer", "First line to read (1-based)"), "limit": ("integer", "How many lines")],
               required: ["path"])
    }
    public let effect = ToolEffect.read

    public func preview(_ args: ToolArgs, _ ctx: ToolContext) throws -> ToolPreview {
        let url = ctx.resolve(try args.required("path"))
        return ToolPreview(kind: .read, title: "Read \(ctx.display(url))", paths: [url])
    }

    public func run(_ args: ToolArgs, _ ctx: ToolContext) async throws -> ToolOutput {
        let url = ctx.resolve(try args.required("path"))
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
            throw ToolError("\(ctx.display(url)) doesn't exist")
        }
        if isDir.boolValue {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: url.path))?.sorted() ?? []
            return ToolOutput("\(ctx.display(url)) is a folder:\n" + names.prefix(500).joined(separator: "\n"))
        }
        if ImageFiles.isImage(url) {
            guard let (picture, w, h) = ImageFiles.load(url) else { throw ToolError("\(ctx.display(url)) isn't an image this Mac can open") }
            let text = "\(ctx.display(url)): \(url.pathExtension.uppercased()) image, \(w)×\(h) pixels."
            return ToolOutput(text, images: [picture])  // the loop tells a model without vision it was left out
        }
        let data = try Data(contentsOf: url)
        if data.count > 20_000_000 { throw ToolError("\(ctx.display(url)) is \(data.count / 1_000_000) MB: too big to read") }
        guard let text = String(data: data, encoding: .utf8) else { throw ToolError("\(ctx.display(url)) isn't a text file") }
        ctx.markRead(url)
        let lines = text.components(separatedBy: "\n")
        let start = max(1, args.int("offset") ?? 1)
        let count = min(max(1, args.int("limit") ?? 2000), 2000)
        guard start <= max(1, lines.count) else { return ToolOutput("(the file has \(lines.count) lines)") }
        let end = min(lines.count, start - 1 + count)
        var out = ""
        for i in (start - 1)..<end {
            var line = lines[i]
            if line.count > 2000 { line = String(line.prefix(2000)) + "…" }
            out += String(format: "%6d\t", i + 1) + line + "\n"
        }
        if end < lines.count { out += "… (\(lines.count - end) more lines; use offset \(end + 1))\n" }
        if out.isEmpty { out = "(empty file)" }
        if let tracker = ctx.instructions, ctx.inProject(url) {
            let files = tracker.take(for: url, root: ctx.root)
            if !files.isEmpty { out += "\n" + InstructionFiles.promptSection(files) }
        }
        return ToolOutput(out)
    }
}

public struct ListFilesTool: AgentTool {
    public init() {}
    public let name = "list_files"
    public let description = "List the project's files, optionally matching a glob such as \"**/*.swift\" or \"Sources/*\" (git-tracked and untracked files, without ignored ones)."
    public var parameters: JSONValue {
        schema(["pattern": ("string", "Glob to match, e.g. **/*.py"), "path": ("string", "Folder to list (default: the project)")],
               required: [])
    }
    public let effect = ToolEffect.read

    public func preview(_ args: ToolArgs, _ ctx: ToolContext) throws -> ToolPreview {
        let url = ctx.resolve(args.string("path") ?? ".")
        return ToolPreview(kind: .read, title: "List \(args.string("pattern") ?? ctx.display(url).ifEmpty("files"))", paths: [url])
    }

    public func run(_ args: ToolArgs, _ ctx: ToolContext) async throws -> ToolOutput {
        let dir = ctx.resolve(args.string("path") ?? ".")
        var files = await Self.files(in: dir)
        if let pattern = args.string("pattern"), !pattern.isEmpty {
            files = files.filter { Glob.match(pattern, $0) }
        }
        files.sort()
        let shown = files.prefix(500).joined(separator: "\n")
        return ToolOutput(files.isEmpty ? "(no files match)" : shown + (files.count > 500 ? "\n… \(files.count - 500) more" : ""))
    }

    static func files(in dir: URL) async -> [String] { await ProjectFiles.list(in: dir) }
}

/// A project's files, as the agent's `list_files` and the coding chat's file explorer see them.
public enum ProjectFiles {
    /// Paths relative to `dir`: git's view when it's a repository (tracked and untracked, without ignored files),
    /// else a walk skipping hidden, build and dependency folders (at most 20 000 files).
    public static func list(in dir: URL) async -> [String] {
        let git = await ShellRunner().run("git -c core.quotepath=off ls-files --cached --others --exclude-standard 2>/dev/null", cwd: dir, timeout: 20)
        if git.status == 0, !git.output.isEmpty {
            return git.output.split(separator: "\n").map(String.init)
        }
        let skip: Set<String> = [".git", ".build", "node_modules", "build", "DerivedData", ".venv", "__pycache__", ".next"]
        var out: [String] = []
        guard let e = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.isDirectoryKey],
                                                     options: [.skipsHiddenFiles]) else { return [] }
        for case let url as URL in e {
            if skip.contains(url.lastPathComponent) { e.skipDescendants(); continue }
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true { continue }
            out.append(String(url.standardizedFileURL.path.dropFirst(dir.standardizedFileURL.path.count + 1)))
            if out.count > 20_000 { break }
        }
        return out
    }
}

public struct SearchTool: AgentTool {
    public init() {}
    public let name = "search"
    public let description = "Search file contents with a regular expression (ripgrep syntax). Returns path:line:text lines; context adds nearby lines, output files/count lists files or counts, limit/offset page through many results."
    /// Tests: skip ripgrep and use the plain scan.
    nonisolated(unsafe) static var forceFallback = false
    public var parameters: JSONValue {
        schema(["pattern": ("string", "Regular expression"), "path": ("string", "Folder or file (default: the project)"),
                "glob": ("string", "Only files matching this glob, e.g. *.swift"),
                "ignore_case": ("boolean", "Case-insensitive"),
                "context": ("integer", "Lines of context before and after each match (0-10)"),
                "output": ("string", "lines (default), files (one path per file with a match) or count (path:count per file)"),
                "limit": ("integer", "How many result lines to return (default 300, at most 2000)"),
                "offset": ("integer", "Skip this many result lines first (paging)")], required: ["pattern"])
    }
    public let effect = ToolEffect.read

    public func preview(_ args: ToolArgs, _ ctx: ToolContext) throws -> ToolPreview {
        let url = ctx.resolve(args.string("path") ?? ".")
        return ToolPreview(kind: .read, title: "Search \(try args.required("pattern"))", paths: [url])
    }

    public func run(_ args: ToolArgs, _ ctx: ToolContext) async throws -> ToolOutput {
        let pattern = try args.required("pattern")
        let target = ctx.resolve(args.string("path") ?? ".")
        let context = min(10, max(0, args.int("context") ?? 0))
        let mode = (args.string("output") ?? "lines").lowercased()
        let limit = min(2000, max(1, args.int("limit") ?? 300))
        let offset = max(0, args.int("offset") ?? 0)
        var lines: [String]
        var rg: ShellRunner.Result?
        if !Self.forceFallback { rg = await ShellRunner().run("command -v rg", cwd: ctx.root, timeout: 5) }
        if let rg, rg.status == 0 {
            var cmd = "rg --with-filename --no-heading --color never --max-columns 300 --sort path -e \(shellQuote(pattern))"
            switch mode {
            case "files": cmd += " -l"
            case "count": cmd += " -c"
            default:
                cmd += " --line-number"
                if context > 0 { cmd += " -C \(context)" }
            }
            if args.bool("ignore_case") { cmd += " -i" }
            if let g = args.string("glob") { cmd += " -g \(shellQuote(g))" }
            cmd += " -- \(shellQuote(target.path))"
            let r = await ShellRunner().run(cmd, cwd: ctx.root, timeout: 60)
            if r.status > 1 { throw ToolError(r.output.trimmingCharacters(in: .whitespacesAndNewlines)) }
            let prefix = ctx.root.path + "/"
            lines = r.output.split(separator: "\n", omittingEmptySubsequences: true).map { line -> String in
                line.hasPrefix(prefix) ? String(line.dropFirst(prefix.count)) : String(line)
            }
        } else {
            lines = try await Self.scan(pattern, target: target, ctx: ctx, glob: args.string("glob"),
                                  ignoreCase: args.bool("ignore_case"), context: context, mode: mode)
        }
        if lines.isEmpty { return ToolOutput("(no matches)") }
        if offset >= lines.count { return ToolOutput("(no more results: there are \(lines.count))") }
        let page = lines.dropFirst(offset).prefix(limit)
        let remaining = lines.count - offset - page.count
        var out = page.joined(separator: "\n")
        if remaining > 0 { out += "\n… \(remaining) more results: call search again with offset \(offset + limit)" }
        return ToolOutput(out)
    }

    /// No ripgrep: a plain scan with the same output forms.
    static func scan(_ pattern: String, target: URL, ctx: ToolContext, glob: String?, ignoreCase: Bool,
                     context: Int, mode: String) async throws -> [String] {
        let re = try NSRegularExpression(pattern: pattern, options: ignoreCase ? [.caseInsensitive] : [])
        var isDir: ObjCBool = false
        FileManager.default.fileExists(atPath: target.path, isDirectory: &isDir)
        var urls: [URL]
        if isDir.boolValue {
            var files = await ListFilesTool.files(in: target)
            if let g = glob { files = files.filter { Glob.match(g, $0) } }
            urls = files.sorted().map { target.appendingPathComponent($0) }
        } else {
            urls = [target]
        }
        var out: [String] = []
        var wroteGroup = false
        for url in urls {
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            let all = text.components(separatedBy: "\n")
            let hits = all.indices.filter { re.firstMatch(in: all[$0], range: NSRange(all[$0].startIndex..., in: all[$0])) != nil }
            if hits.isEmpty { continue }
            let name = ctx.display(url)
            switch mode {
            case "files": out.append(name)
            case "count": out.append("\(name):\(hits.count)")
            default:
                let hitSet = Set(hits)
                var shown: [Int] = []
                var seen = Set<Int>()
                for h in hits {
                    for k in max(0, h - context)...min(all.count - 1, h + context) where seen.insert(k).inserted { shown.append(k) }
                }
                shown.sort()
                if wroteGroup, context > 0 { out.append("--") }
                wroteGroup = true
                var prev: Int?
                for k in shown {
                    if context > 0, let p = prev, k != p + 1 { out.append("--") }
                    out.append("\(name)\(hitSet.contains(k) ? ":" : "-")\(k + 1)\(hitSet.contains(k) ? ":" : "-")\(all[k].prefix(300))")
                    prev = k
                }
            }
        }
        return out
    }
}

public struct EditFileTool: AgentTool {
    public init() {}
    public let name = "edit_file"
    public let description = "Replace exact text in a file. old_string must match the file exactly (whitespace included) and only once, unless replace_all is true. Read the file first unless you have seen its exact text (search results show it)."
    public var parameters: JSONValue {
        schema(["path": ("string", "File path"), "old_string": ("string", "The exact text to replace"),
                "new_string": ("string", "The text to put instead"),
                "replace_all": ("boolean", "Replace every occurrence")], required: ["path", "old_string", "new_string"])
    }
    public let effect = ToolEffect.edit

    func apply(_ args: ToolArgs, _ ctx: ToolContext) throws -> (URL, String, String) {
        let url = ctx.resolve(try args.required("path"))
        let old = try args.required("old_string"), new = try args.required("new_string")
        guard old != new else { throw ToolError("old_string and new_string are the same") }
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { throw ToolError("can't read \(ctx.display(url))") }
        let count = text.components(separatedBy: old).count - 1
        if old.isEmpty || count == 0 { throw ToolError("old_string isn't in \(ctx.display(url)) (it must match exactly)") }
        if count > 1, !args.bool("replace_all") {
            throw ToolError("old_string is in \(ctx.display(url)) \(count) times: add context to make it unique, or set replace_all")
        }
        let updated = args.bool("replace_all") ? text.replacingOccurrences(of: old, with: new)
            : text.replacingCharacters(in: text.range(of: old)!, with: new)
        return (url, text, updated)
    }

    public func preview(_ args: ToolArgs, _ ctx: ToolContext) throws -> ToolPreview {
        let url = ctx.resolve(try args.required("path"))
        // Checked before the user is asked: an edit that can't apply would only fail after they allowed it.
        try ctx.checkFresh(url, unreadOK: true)
        let r = try apply(args, ctx)
        var p = ToolPreview(kind: .diff, title: "Edit \(ctx.display(url))", paths: [url])
        p.detail = UnifiedDiff.text(r.1, r.2)
        (p.added, p.removed) = UnifiedDiff.counts(r.1, r.2)
        return p
    }

    public func run(_ args: ToolArgs, _ ctx: ToolContext) async throws -> ToolOutput {
        let url = ctx.resolve(try args.required("path"))
        try ctx.checkFresh(url, unreadOK: true)
        let (_, before, after) = try apply(args, ctx)
        if let cp = ctx.checkpoints, let turn = ctx.turnID { try await cp.save(url, turn: turn) }
        try after.write(to: url, atomically: true, encoding: .utf8)
        ctx.markRead(url)
        let (a, r) = UnifiedDiff.counts(before, after)
        return ToolOutput("Edited \(ctx.display(url)) (+\(a) −\(r)).")
    }
}

public struct WriteFileTool: AgentTool {
    public init() {}
    public let name = "write_file"
    public let description = "Create a file, or replace a whole file with new content (read an existing file first). Prefer edit_file for changes to existing files."
    public var parameters: JSONValue {
        schema(["path": ("string", "File path"), "content": ("string", "The file's full content")], required: ["path", "content"])
    }
    public let effect = ToolEffect.edit

    public func preview(_ args: ToolArgs, _ ctx: ToolContext) throws -> ToolPreview {
        let url = ctx.resolve(try args.required("path"))
        let new = try args.required("content")
        let old = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        let exists = FileManager.default.fileExists(atPath: url.path)
        if exists { try ctx.checkFresh(url) }  // before the user is asked, as for edit_file
        var p = ToolPreview(kind: .diff, title: "\(exists ? "Write" : "Create") \(ctx.display(url))", paths: [url])
        p.detail = UnifiedDiff.text(old, new)
        (p.added, p.removed) = UnifiedDiff.counts(old, new)
        return p
    }

    public func run(_ args: ToolArgs, _ ctx: ToolContext) async throws -> ToolOutput {
        let url = ctx.resolve(try args.required("path"))
        let content = try args.required("content")
        let exists = FileManager.default.fileExists(atPath: url.path)
        if exists { try ctx.checkFresh(url) }
        if let cp = ctx.checkpoints, let turn = ctx.turnID { try await cp.save(url, turn: turn) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try content.write(to: url, atomically: true, encoding: .utf8)
        ctx.markRead(url)
        return ToolOutput("\(exists ? "Wrote" : "Created") \(ctx.display(url)) (\(content.components(separatedBy: "\n").count) lines).")
    }
}

public struct RunCommandTool: AgentTool {
    public init() {}
    public let name = "run_command"
    public let description = "Run a shell command (zsh) in the project folder and return its output and exit status. No interactive programs. Default timeout 120 s, at most 600. With background true it keeps running (a dev server, a watcher) and returns at once with a job id."
    public var parameters: JSONValue {
        schema(["command": ("string", "The command"), "timeout": ("integer", "Seconds before it is stopped"),
                "background": ("boolean", "Leave it running (a dev server, a watcher) and return at once with a job id. Read its output with command_output, end it with stop_command."),
                "sandbox": ("boolean", "Default true: the command can write only in the project, temp and cache folders. false runs it unrestricted, and the user is always asked.")],
               required: ["command"])
    }
    public let effect = ToolEffect.execute

    public func preview(_ args: ToolArgs, _ ctx: ToolContext) throws -> ToolPreview {
        let cmd = try args.required("command")
        let first = cmd.split(separator: "\n").first.map(String.init) ?? cmd
        let unsandboxed = Self.unsandboxed(args, ctx)
        var p = ToolPreview(kind: .command, title: (args.bool("background") ? "Run in background: " : "Run ") + first
                            + (unsandboxed ? " (no sandbox)" : ""),
                            detail: cmd, paths: [ctx.root], command: cmd)
        if unsandboxed { p.alwaysAsk = "Runs outside the sandbox: it can change files anywhere on this Mac." }
        return p
    }

    /// The call asks to leave the sandbox the context has set up.
    static func unsandboxed(_ args: ToolArgs, _ ctx: ToolContext) -> Bool {
        ctx.sandbox != nil && ToolArgs.flag(args.raw["sandbox"]) == false
    }

    public func run(_ args: ToolArgs, _ ctx: ToolContext) async throws -> ToolOutput {
        var cmd = try args.required("command")
        let sandbox = Self.unsandboxed(args, ctx) ? nil : ctx.sandbox
        // swift and xcodebuild start their own sandbox, which can't start inside this one: add their flag for it.
        var ranAs: String?
        if sandbox != nil {
            let adjusted = CommandSandbox.withoutInnerSandbox(cmd)
            if adjusted != cmd { ranAs = adjusted; cmd = adjusted }
        }
        if args.bool("background") { return try await runInBackground(cmd, ctx, sandbox) }
        let timeout = TimeInterval(min(600, max(1, args.int("timeout") ?? 120)))
        let id = ctx.callID
        let sink = ctx.onOutput
        let r = await ShellRunner(sandbox: sandbox).run(cmd, cwd: ctx.root, timeout: timeout) { chunk in sink?(id, chunk) }
        var head = "exit status \(r.status)"
        if let ranAs { head = "ran as: \(ranAs) (inside the sandbox)\n" + head }
        if r.timedOut { head = "stopped after \(Int(timeout)) s (timeout)" }
        if r.cancelled { head = "stopped (cancelled)" }
        var body = r.output.isEmpty ? "(no output)" : r.output
        if sandbox != nil, r.status != 0 {
            if CommandSandbox.looksNested(r.output) { body += "\n" + CommandSandbox.nestedHint }
            else if CommandSandbox.looksDenied(r.output) { body += "\n" + CommandSandbox.deniedHint }
        }
        return ToolOutput("\(head)\n\(body)", isError: r.status != 0 || r.timedOut)
    }

    private func runInBackground(_ cmd: String, _ ctx: ToolContext, _ sandbox: CommandSandbox?) async throws -> ToolOutput {
        guard let jobs = ctx.jobs else {
            return ToolOutput("Background commands aren't available here: run it without background.", isError: true)
        }
        let job = try jobs.start(cmd, cwd: ctx.root, sandbox: sandbox)
        for _ in 0..<30 where job.isRunning {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        let output = job.readNew()
        let status = job.status
        var text = "Started \(job.id) in the background."
        if let status { text += " It already ended with exit status \(status)." }
        text += "\n" + (output.isEmpty ? "(no output yet)" : output)
        text += "\nRead more with command_output (id \"\(job.id)\"); end it with stop_command."
        return ToolOutput(text, isError: (status ?? 0) != 0)
    }
}

public struct TodoWriteTool: AgentTool {
    public init() {}
    public let name = "todo_write"
    public let description = "Keep a to-do list for multi-step work: send the whole list each time, with each item's status (pending, in_progress, completed). Each item has content (imperative: \"Run the tests\") and activeForm (what's happening while it's in progress: \"Running the tests\"). Keep exactly one item in_progress while working, and mark items completed as soon as they're done."
    public var parameters: JSONValue {
        .object(["type": .string("object"), "required": .array([.string("todos")]), "properties": .object([
            "todos": .object(["type": .string("array"), "items": .object([
                "type": .string("object"), "required": .array([.string("content"), .string("status")]),
                "properties": .object([
                    "content": .object(["type": .string("string"), "description": .string("The step, imperative")]),
                    "activeForm": .object(["type": .string("string"),
                                           "description": .string("The step while it's in progress, e.g. \"Running the tests\"")]),
                    "status": .object(["type": .string("string"), "enum": .array([.string("pending"), .string("in_progress"), .string("completed")])]),
                ]),
            ])]),
        ])])
    }
    public let effect = ToolEffect.read

    public func preview(_ args: ToolArgs, _ ctx: ToolContext) throws -> ToolPreview {
        ToolPreview(kind: .todo, title: "Update the to-do list", detail: Self.list(args).map { "\($0.status == "completed" ? "☑" : $0.status == "in_progress" ? "▶" : "☐") \($0.content)" }.joined(separator: "\n"))
    }

    /// The list in a call's arguments.
    public static func list(_ args: ToolArgs) -> [ToolContext.Todo] {
        (args.raw["todos"] as? [[String: Any]] ?? []).compactMap { d in
            guard let c = d["content"] as? String else { return nil }
            let active = (d["activeForm"] as? String).flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
            return ToolContext.Todo(content: c, status: d["status"] as? String ?? "pending", activeForm: active)
        }
    }

    /// The list in a `todo_write` call's JSON arguments (empty when they don't parse).
    public static func list(json: String) -> [ToolContext.Todo] {
        (try? ToolArgs(json: json)).map(list) ?? []
    }

    public func run(_ args: ToolArgs, _ ctx: ToolContext) async throws -> ToolOutput {
        let todos = Self.list(args)
        ctx.setTodos(todos)
        let done = todos.filter { $0.status == "completed" }.count
        return ToolOutput("To-do list updated: \(done) of \(todos.count) done.")
    }
}

/// The coding agent's tools.
public enum CodingTools {
    public static let all: [any AgentTool] = [ReadFileTool(), ListFilesTool(), SearchTool(), EditFileTool(),
                                              MultiEditTool(), WriteFileTool(), RunCommandTool(), DiagnosticsTool(), CommandOutputTool(), WaitForOutputTool(), WakeMeTool(),
                                              StopCommandTool(), TodoWriteTool()]
}

// MARK: helpers

func shellQuote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

extension String {
    func ifEmpty(_ other: String) -> String { isEmpty ? other : self }
}

/// Globs for file lists: `*` within a folder, `**` across folders, `?`, `[…]`. A pattern without a slash matches
/// the file name anywhere.
enum Glob {
    static func match(_ pattern: String, _ path: String) -> Bool {
        if !pattern.contains("/") {
            return fnmatch(pattern, (path as NSString).lastPathComponent, 0) == 0
        }
        var p = pattern
        if p.hasPrefix("./") { p.removeFirst(2) }
        if fnmatch(p, path, FNM_PATHNAME) == 0 { return true }
        // `**/` matches zero or more folders.
        if p.contains("**") {
            let collapsed = p.replacingOccurrences(of: "**/", with: "")
            if fnmatch(collapsed, path, FNM_PATHNAME) == 0 { return true }
            return fnmatch(p.replacingOccurrences(of: "**", with: "*"), path, 0) == 0
        }
        return false
    }
}
