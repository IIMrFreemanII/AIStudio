import Foundation

/// A file attached to a message. Its text goes to the model inside the message: a text file's contents, a PDF's
/// text; other files only by name, kind and size.
public struct ChatFile: Codable, Equatable, Sendable, Hashable {
    public var name: String
    public var text: String
    /// The original, kept for previews: its file name in the chat's files folder (nil: a text file, only `text`).
    public var stored: String?
    /// The original's size in bytes (files the model can't read as text).
    public var size: Int?
    public init(name: String, text: String, stored: String? = nil, size: Int? = nil) {
        self.name = name
        self.text = text
        self.stored = stored
        self.size = size
    }

    /// What the model gets for it: the text in a fence, or (nothing readable) a line naming the file.
    public var markdownForModel: String {
        let ext = (name as NSString).pathExtension
        if text.isEmpty, stored != nil {
            let kind = ext.isEmpty ? "file" : ext.uppercased() + " file"
            let bytes = size.map { ", " + ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) } ?? ""
            return "`\(name)` (\(kind)\(bytes)): attached file, contents not readable as text."
        }
        return "`\(name)`:\n```\(ext)\n\(text)\n```"
    }
}

/// What a message replies to: a passage of an earlier message (its role, and its id when it's known), or lines of a
/// project file.
public struct ChatQuote: Codable, Equatable, Sendable, Hashable {
    public static let maxLength = 2000
    public var turnID: UUID?
    public var role: ChatTurn.Role
    public var text: String
    /// Where it came from when it isn't a message ("terminal output"); nil: the turn's role says.
    public var source: String?
    /// A file's lines: its path in the project and the range quoted (1-based, inclusive).
    public var path: String?
    public var startLine: Int?
    public var endLine: Int?
    /// The lines went past `maxLength`: `text` holds the first whole lines only.
    public var truncated: Bool?
    public init(turnID: UUID?, role: ChatTurn.Role, text: String, source: String? = nil) {
        self.turnID = turnID
        self.role = role
        self.source = source
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        self.text = t.count > Self.maxLength ? String(t.prefix(Self.maxLength - 1)) + "…" : t
    }

    /// Lines `startLine…endLine` of the file at `path` (relative to the project). The text is kept whole up to
    /// `maxLength`, then cut after the last whole line (a single longer line is cut at `maxLength`).
    public init(file path: String, startLine: Int, endLine: Int, text: String) {
        self.turnID = nil
        self.role = .user
        self.path = path
        self.startLine = startLine
        self.endLine = max(startLine, endLine)
        var t = text
        if t.hasSuffix("\n") { t.removeLast() }
        if t.count > Self.maxLength {
            let head = t.prefix(Self.maxLength)
            if let nl = head.lastIndex(of: "\n") { t = String(head[..<nl]) } else { t = String(head) }
            self.truncated = true
        }
        self.text = t
    }

    /// "lines 12–18 of Sources/App.swift", "line 12 of …"; nil for a quote of a message.
    public var title: String? {
        guard let path, let startLine else { return nil }
        let end = endLine ?? startLine
        return end > startLine ? "lines \(startLine)–\(end) of \(path)" : "line \(startLine) of \(path)"
    }

    /// The last line `text` holds (less than `endLine` when it was cut).
    public var lastLineShown: Int? {
        guard let startLine else { return nil }
        return startLine + text.reduce(0) { $1 == "\n" ? $0 + 1 : $0 }
    }

    /// As Markdown, for the model: each line behind `> `.
    public var markdown: String {
        text.split(separator: "\n", omittingEmptySubsequences: false).map { "> " + $0 }.joined(separator: "\n")
    }

    /// What the model gets for this quote, in front of the message.
    public var forModel: String {
        guard let path, let startLine else {
            return "Replying to this part of \(role == .user ? "my earlier message" : role == .tool ? "a tool result" : "your reply"):\n" + markdown
        }
        let end = endLine ?? startLine
        let lines = end > startLine ? "lines \(startLine)–\(end)" : "line \(startLine)"
        var head = "Replying to \(lines) of `\(path)`"
        if truncated == true, let shown = lastLineShown {
            head += " (the first \(Self.maxLength) characters, up to line \(shown); read the file for the rest)"
        }
        // The fence is longer than any run of backticks in the text, so the text can't close it.
        var longest = 0, run = 0
        for ch in text { if ch == "`" { run += 1; longest = max(longest, run) } else { run = 0 } }
        let fence = String(repeating: "`", count: max(3, longest + 1))
        let ext = (path as NSString).pathExtension.lowercased()
        return head + ":\n" + fence + ext + "\n" + text + "\n" + fence
    }
}

/// Where a session works when it has its own git worktree.
public struct SessionWorktree: Codable, Equatable, Sendable, Hashable {
    public var repo: String
    public var path: String
    public var branch: String
    public var base: String
    public init(repo: String, path: String, branch: String, base: String) {
        self.repo = repo
        self.path = path
        self.branch = branch
        self.base = base
    }
}

/// A child session's report, posted into the session that started it.
public struct SessionEvent: Codable, Equatable, Sendable, Hashable {
    public var childID: UUID
    public var title: String
    public var status: String
    public var branch: String?
    public var report: String
    public init(childID: UUID, title: String, status: String, branch: String? = nil, report: String) {
        self.childID = childID
        self.title = title
        self.status = status
        self.branch = branch
        self.report = report
    }

    /// What the model gets for the report.
    public var textForModel: String {
        "[Session \u{201C}\(title)\u{201D} \(status == "done" ? "finished" : status)\(branch.map { " on branch \($0)" } ?? ""): \(report)]"
    }
}

/// A finished flow run's result, posted into the chat that started it.
public struct FlowEvent: Codable, Equatable, Sendable, Hashable {
    public var runID: String
    public var name: String
    public var status: String
    /// The script's result JSON, or the error, clipped.
    public var summary: String
    public var agents: Int
    public var failed: Int
    /// Branches of edit agents that changed something.
    public var branches: [String]
    public init(runID: String, name: String, status: String, summary: String, agents: Int, failed: Int, branches: [String] = []) {
        self.runID = runID
        self.name = name
        self.status = status
        self.summary = summary
        self.agents = agents
        self.failed = failed
        self.branches = branches
    }

    /// What the model gets for the result.
    public var textForModel: String {
        "[Flow \u{201C}\(name)\u{201D} \(status) (run \(runID)): \(String(summary.prefix(4000))). Agents: \(agents) (\(failed) failed). Branches with changes: \(branches.isEmpty ? "none" : branches.joined(separator: ", ")).]"
    }
}

/// A photo, video or voice note a character's reply asked for (its n-th media tag), and how making it went.
public struct ChatMedia: Codable, Equatable, Sendable, Identifiable {
    public enum Status: String, Codable, Sendable { case waiting, running, done, failed, skipped }
    // waiting: over the automatic-cost threshold, needs the user's OK. skipped: the user said no.
    public var id: UUID
    /// A `CharacterCore.MediaKind` raw value ("photo", "video", "voice", "talk", "motion").
    public var kind: String
    /// The tag's text.
    public var prompt: String
    public var status: Status
    /// File name in the chat's files folder, when done.
    public var file: String?
    public var estimateUSD: Double?
    public var costUSD: Double?
    public var error: String?
    /// A motion video's clip: the user's attachment it copies the moves of (a file name in the chat's files folder).
    public var source: String?
    /// How a photo or video was made, set when it's done (nil: made before this field, or not a photo or video): what
    /// the "Quality" redo of a Fast one needs. Also on a redo, before it's made.
    public var recipe: Recipe?

    /// The final prompt (a photo's, or a video's motion prompt), the seed, the mode, and a video's start picture.
    public struct Recipe: Codable, Equatable, Sendable {
        public var prompt: String
        public var seed: Int
        /// Fast or Quality (Chroma photos, H3 videos).
        public var fast: Bool
        /// H3's Fastest (AnyFlow 2.0), with `fast`; nil in recipes saved before it (Fast).
        public var fastest: Bool?
        /// A video's start picture: a file name in the chat's files folder.
        public var start: String?
        public init(prompt: String, seed: Int, fast: Bool, fastest: Bool? = nil, start: String? = nil) {
            self.prompt = prompt
            self.seed = seed
            self.fast = fast
            self.fastest = fastest
            self.start = start
        }
    }

    public init(id: UUID = UUID(), kind: String, prompt: String, status: Status = .running, file: String? = nil,
                estimateUSD: Double? = nil, costUSD: Double? = nil, error: String? = nil, source: String? = nil,
                recipe: Recipe? = nil) {
        self.id = id
        self.recipe = recipe
        self.source = source
        self.kind = kind
        self.prompt = prompt
        self.status = status
        self.file = file
        self.estimateUSD = estimateUSD
        self.costUSD = costUSD
        self.error = error
    }
}

/// One message of a saved chat, with what the app shows around it (thinking, stats, errors).
public struct ChatTurn: Codable, Identifiable, Equatable, Sendable {
    public enum Role: String, Codable, Sendable { case user, assistant, tool }

    public var id: UUID
    /// The turn it answers or follows (nil: the first). Edits and retries are siblings with the same parent.
    public var parent: UUID?
    public var role: Role
    public var text: String
    /// The model's thinking (assistant turns of thinking models).
    public var reasoning: String?
    /// How long it thought, in seconds.
    public var thinkingSeconds: Double?
    /// Attached images and videos (`.mp4`, see `isVideo`): file names in the chat's files folder.
    public var images: [String]
    /// Attached text files.
    public var files: [ChatFile]?
    public var toolCalls: [ToolCall]
    public var toolCallID: String?
    /// Tool results: what the call did ("Edit README.md"), how it ended (done, failed, denied), and its diff or
    /// command for the card.
    public var toolTitle: String?
    public var toolStatus: String?
    public var toolDetail: String?
    /// Tool results: recordings (file names in the chat's files folder) the card plays. Never sent to the model, and
    /// not in `attachments` (a video would be uploaded every time). A tool's screenshots are in `images`.
    public var toolFiles: [String]?
    /// The model that wrote it (assistant turns).
    public var model: String?
    public var stats: RequestStats?
    /// The thinking effort the reply was asked for (assistant turns; nil: the model's default).
    public var effort: String?
    /// Why the reply stopped early (a failed request, a cancel). The turn isn't sent back to the model.
    public var error: String?
    /// A local notice (a command's answer): an assistant turn with no text, shown in the chat and never sent to the model.
    public var notice: String?
    /// When a stopped or failed reply ended (its stats, if any, cover only the last request).
    public var ended: Date?
    public var date: Date
    /// Assistant turns: the follow-ups the model suggested (taken out of its text, see `FollowUps`).
    public var followUps: [String]?
    /// User turns: the passage it replies to.
    public var quote: ChatQuote?
    /// User turns: what the model gets besides the text, not shown (the chat's widgets' state).
    public var context: String?
    /// A summary of everything before it (the context was filling up, or the user asked to compact). A user turn; the
    /// model gets only it and what follows. Shown as a divider.
    public var summary: Bool?
    /// A user turn: a child session's report (the model gets it as a bracketed note).
    public var sessionEvent: SessionEvent?
    /// A user turn: a finished flow run's result (the model gets it as a bracketed note).
    public var flowEvent: FlowEvent?
    /// A character chat's assistant turn: the character who wrote it.
    public var speaker: UUID?
    /// A character chat's assistant turn: the photos, videos and voice notes its tags asked for (nil: none).
    public var media: [ChatMedia]?

    public init(id: UUID = UUID(), role: Role, text: String, reasoning: String? = nil, images: [String] = [],
                files: [ChatFile]? = nil, toolCalls: [ToolCall] = [], toolCallID: String? = nil, model: String? = nil,
                date: Date = Date()) {
        self.id = id
        self.role = role
        self.text = text
        self.reasoning = reasoning
        self.images = images
        self.files = files
        self.toolCalls = toolCalls
        self.toolCallID = toolCallID
        self.model = model
        self.date = date
    }

    /// What a summary turn's text follows, for the model.
    public static let summaryPrefix = "Summary of the earlier conversation (older messages were compacted to save context):\n\n"

    /// Whether an attachment is a video (the app saves them as `<sha256>.mp4`).
    public static func isVideo(_ name: String) -> Bool { name.lowercased().hasSuffix(".mp4") }

    /// The text the model gets for a user message: the passage it replies to, the message and its files, then the
    /// hidden context.
    public var textForModel: String {
        var parts: [String] = []
        if let quote { parts.append(quote.forModel) }
        parts.append(textWithFiles)
        if let context, !context.isEmpty { parts.append(context) }
        return parts.filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    /// The text the model gets: the message, then each attached file in a fenced block.
    public var textWithFiles: String {
        guard let files, !files.isEmpty else { return text }
        return ([text] + files.map(\.markdownForModel)).filter { !$0.isEmpty }.joined(separator: "\n\n")
    }
}

/// A saved conversation: which server and model it talks to, and its turns as a tree. Editing a message or asking
/// for another reply adds a sibling; `activeLeaf` picks the branch shown and sent (`turns`).
public struct ChatTranscript: Codable, Identifiable, Equatable, Sendable {
    public var version = 2
    public var id: UUID
    public var title: String
    public var created: Date
    public var updated: Date
    /// The GPU server connection and the model id on it.
    public var serverID: String?
    public var modelID: String?
    public var systemPrompt: String?
    /// "low", "medium" or "high" (nil: the model's default).
    public var reasoningEffort: String?
    /// A coding chat's project folder (nil: a plain chat, no tools).
    public var projectPath: String?
    /// A coding chat's permission mode ("ask", "acceptEdits", "plan", "bypass") and its "Always allow" answers.
    public var permissionMode: String?
    public var allowEdits: Bool?
    public var allowCommands: [String]?
    /// A graph helper chat: its tools edit and run a workflow tab (the one it's docked on, saved by that tab).
    public var graphHelper: Bool?
    /// The Studio agent: its tools use AIStudio itself (movies, workflows, the viewer), and it lives in the floating
    /// Studio Agent panel.
    public var studioAgent: Bool?
    /// A character chat: the characters in it (CharacterCore ids), in cast order. Nil or empty: not a character chat.
    public var characterIDs: [UUID]?
    /// A character chat's scene (a `Scenario` id).
    public var sceneID: String?
    /// A prompt chat: the prompt engine's tools write, draft and judge pictures and clips, one request a message.
    public var promptChat: Bool?
    /// A 3D object's agent chat: the object (`Object3DProject` id) it belongs to; shown in that object's workspace, not in the Sessions list.
    public var object3D: UUID?
    /// A prompt chat's settings: the saved character its drafts draw, the model every draft must use (a
    /// `PromptModel` raw value) and the drafts' aspect. Nil: the agent picks.
    public var promptCharacterID: UUID?
    public var promptModel: String?
    public var promptAspect: String?
    /// A prompt chat's pinned LoRAs: every draft on a model they fit uses them.
    public var promptLoRAs: [PromptLoRAPin]?
    /// A prompt chat's pinned fine-tune (a library id): every draft on the model it runs on uses it.
    public var promptFineTune: String?
    /// A prompt chat's pinned video speed (a MovieCore ClipSpeed raw value: "fastest", "fast", "quality"); nil: the agent picks.
    public var promptVideoSpeed: String?
    /// A prompt chat's record (CharacterCore's `PromptChatState` as JSON): checklist, tries, verdicts, spend.
    public var promptState: JSONValue?
    /// "Always allow" for a graph helper's workflow runs.
    public var allowRuns: Bool?
    /// "Always allow" for web domains (`web_fetch`).
    public var allowDomains: [String]?
    /// "Always allow" for apps the `ui_*` tools look at, and apps they use (`UIApp.ruleKey`).
    public var allowObserveApps: [String]?
    public var allowControlApps: [String]?
    /// Sessions: pinned and archived in the list, when it was last looked at.
    public var pinned: Bool?
    public var archived: Bool?
    public var lastViewed: Date?
    /// The session that started this one (or that it was forked from).
    public var parentID: UUID?
    /// Its own git worktree, if it has one.
    public var worktree: SessionWorktree?
    /// The side panel's tab (coding chats): "files", "changes" or "plans"; nil: Files. Older files saved only whether
    /// Changes was open (`changesOpen`), read as "changes".
    public var sidePanel: String?
    /// The user closed the side panel (it is shown unless they did).
    public var sidePanelClosed: Bool?
    /// The files open in the Files tab (project-relative paths, in tab order) and the one shown.
    public var openFiles: [String]?
    public var activeFile: String?
    /// The page the side panel's Browser tab last showed.
    public var browserURL: String?
    /// Every step shown opened (⌃O): look groups, thinking, each call's full result.
    public var showAllSteps: Bool?
    /// The task it was started with.
    public var brief: String?
    /// 0 or nil for a top-level session, the parent's depth + 1 for children.
    public var depth: Int?
    /// Deferred tools whose parameters the model loaded with `tool_search` (sorted names; nil: none).
    public var loadedTools: [String]?
    /// What the SessionStart hooks printed when the chat began: part of the system message on every reply.
    public var hookContext: String?
    /// Wake-ups the agent asked for (`wake_me`): the chat gets a message with the note when one is due (nil: none).
    public var wakeups: [Wakeup]?
    /// Every turn, in the order they were made.
    public private(set) var nodes: [ChatTurn]
    public var activeLeaf: UUID?
    /// The version last shown after each turn (parent → child; `root` for the first message), so going back to a
    /// version brings back the conversation that followed it.
    public private(set) var choices: [UUID: UUID] = [:]
    static let root = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))

    public init(id: UUID = UUID(), title: String = "New Chat", serverID: String? = nil, modelID: String? = nil,
                turns: [ChatTurn] = [], date: Date = Date()) {
        self.id = id
        self.title = title
        self.created = date
        self.updated = date
        self.serverID = serverID
        self.modelID = modelID
        nodes = []
        for t in turns { append(t) }
    }

    /// When the reply started waiting on tools that are still running: the earliest of the tool turns at the end of
    /// the branch (a model's tool calls get their turns together, when it asks for them). nil when the branch doesn't
    /// end in such a wait (the model is writing, or the reply is over).
    public var runningToolsSince: Date? {
        let tail = turns.reversed().prefix { $0.role == .tool }
        guard tail.contains(where: { $0.toolStatus == "running" }) else { return nil }
        return tail.map(\.date).min()
    }

    // MARK: the tree

    /// The branch shown: from the first turn to the active leaf.
    public var turns: [ChatTurn] {
        guard let leaf = activeLeaf else { return [] }
        let byID = Dictionary(uniqueKeysWithValues: nodes.map { ($0.id, $0) })
        var path: [ChatTurn] = []
        var cur: UUID? = leaf
        while let id = cur, let t = byID[id] {
            path.append(t)
            cur = t.parent
        }
        return path.reversed()
    }

    public func turn(_ id: UUID) -> ChatTurn? { nodes.first { $0.id == id } }

    /// Turns with the same parent as `id` (itself included), oldest first.
    public func siblings(of id: UUID) -> [ChatTurn] {
        guard let t = turn(id) else { return [] }
        return nodes.filter { $0.parent == t.parent && $0.role == t.role }
    }

    /// Adds a turn after the active leaf and makes it the leaf.
    public mutating func append(_ turn: ChatTurn) {
        var t = turn
        t.parent = activeLeaf
        nodes.append(t)
        show(t.id)
    }

    /// Makes `id` the leaf and remembers the path to it.
    mutating func show(_ id: UUID) {
        activeLeaf = id
        let byID = Dictionary(uniqueKeysWithValues: nodes.map { ($0.id, $0) })
        var cur: UUID? = id
        while let c = cur, let t = byID[c] {
            choices[t.parent ?? Self.root] = c
            cur = t.parent
        }
    }

    /// Adds a turn next to `sibling` (same parent): an edited message, another reply. It becomes the leaf.
    public mutating func branch(from sibling: UUID, with turn: ChatTurn) {
        var t = turn
        t.parent = self.turn(sibling)?.parent
        nodes.append(t)
        show(t.id)
    }

    /// Shows the branch through `id`, continuing with the versions last shown after it (else the newest).
    public mutating func select(_ id: UUID) {
        var cur = id
        while true {
            let children = nodes.filter { $0.parent == cur }
            guard !children.isEmpty else { break }
            cur = children.first { $0.id == choices[cur] }?.id ?? children[children.count - 1].id
        }
        show(cur)
    }

    public mutating func update(_ id: UUID, _ change: (inout ChatTurn) -> Void) {
        guard let i = nodes.firstIndex(where: { $0.id == id }) else { return }
        change(&nodes[i])
    }

    /// Removes a turn and everything after it (a reply that never started, say).
    public mutating func remove(_ id: UUID) {
        guard let t = turn(id) else { return }
        var gone: Set<UUID> = [id]
        var changed = true
        while changed {
            changed = false
            for n in nodes where !gone.contains(n.id) && n.parent.map(gone.contains) == true {
                gone.insert(n.id)
                changed = true
            }
        }
        nodes.removeAll { gone.contains($0.id) }
        if let leaf = activeLeaf, gone.contains(leaf) {
            if let p = t.parent { select(p) } else { activeLeaf = nodes.last(where: { $0.parent == nil }).map(\.id) }
            if let leaf = activeLeaf, turn(leaf) == nil { activeLeaf = nil }
        }
    }

    // MARK: sending

    /// What the chat has cost so far (every reply's GPU time, other branches included).
    public var costUSD: Double { nodes.compactMap { $0.stats?.costUSD }.reduce(0, +) }

    /// The shown branch as OpenAI messages, without failed replies. `image(name)` gives an attached image's data URL,
    /// or a video's URL (`upload:<name>`); nil leaves it out.
    /// `system` false leaves the chat's system prompt out (the caller sends its own, with it inside).
    /// `speaker` (a group character chat, as one character sees it): other characters' turns become user messages
    /// of `others(turn)` (left out when nil), and adjacent user messages are joined.
    public func messages(system: Bool = true, image: (String) -> String? = { _ in nil }, speaker: UUID? = nil,
                         others: (ChatTurn) -> String? = { _ in nil }) -> [ChatMessage] {
        var out: [ChatMessage] = []
        if system, let systemPrompt, !systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            out.append(.system(systemPrompt))
        }
        // Everything before the latest summary is in it.
        let shown = turns
        let from = shown.lastIndex { $0.summary == true } ?? shown.startIndex
        // Only the last two tool results with screenshots keep them: older pictures cost a lot of context.
        let withShots = shown[from...].filter { $0.role == .tool && !$0.images.isEmpty }.map(\.id)
        let keepShots = Set(withShots.suffix(2))
        var shots: [ContentPart] = []  // the pictures of the run of tool messages being written
        func flushShots() {
            guard !shots.isEmpty else { return }
            out.append(ChatMessage(role: .user, parts: [.text("The images from the tool results above, in order:")] + shots))
            shots = []
        }
        for t in shown[from...] where t.notice == nil && (t.error == nil || !t.text.isEmpty || t.sessionEvent != nil || t.flowEvent != nil) {
            if t.role != .tool { flushShots() }
            if let e = t.flowEvent {
                out.append(ChatMessage(role: .user, parts: [.text(e.textForModel)]))
                continue
            }
            if let e = t.sessionEvent {
                out.append(ChatMessage(role: .user, parts: [.text(e.textForModel)]))
                continue
            }
            if t.summary == true {
                out.append(ChatMessage(role: .user, parts: [.text(ChatTurn.summaryPrefix + t.text)]))
                continue
            }
            switch t.role {
            case .user:
                var parts: [ContentPart] = t.images.compactMap { name in
                    image(name).map { ChatTurn.isVideo(name) ? .video(url: $0) : .image(url: $0) }
                }
                parts.append(.text(t.textForModel))
                out.append(ChatMessage(role: .user, parts: parts))
            case .assistant:
                if let speaker, let who = t.speaker, who != speaker {
                    if let line = others(t) { out.append(ChatMessage(role: .user, parts: [.text(line)])) }
                    continue
                }
                out.append(ChatMessage(role: .assistant, parts: [.text(t.text)], toolCalls: t.toolCalls))
            case .tool:
                var text = t.text
                if !t.images.isEmpty {
                    if keepShots.contains(t.id) {
                        shots += t.images.compactMap { name in image(name).map { ContentPart.image(url: $0) } }
                    } else {
                        text += " [screenshot omitted]"
                    }
                }
                out.append(ChatMessage(role: .tool, parts: [.text(text)], toolCallID: t.toolCallID))
            }
        }
        flushShots()
        guard speaker != nil else { return out }
        var joined: [ChatMessage] = []
        for m in out {
            if m.role == .user, var last = joined.last, last.role == .user {
                var parts = m.parts
                if case .text(let a)? = last.parts.last, case .text(let b)? = parts.first {
                    last.parts.removeLast()
                    parts.removeFirst()
                    last.parts.append(.text(a + "\n\n" + b))
                }
                last.parts += parts
                joined[joined.count - 1] = last
            } else {
                joined.append(m)
            }
        }
        return joined
    }

    /// A copy of the shown branch up to and including `turnID`, as a new chat: fresh turn ids, the same settings.
    /// Nil when `turnID` isn't on the shown branch.
    public func fork(upTo turnID: UUID, date: Date = Date()) -> ChatTranscript? {
        let shown = turns
        guard let end = shown.firstIndex(where: { $0.id == turnID }) else { return nil }
        let range = Array(shown[...end])
        var copy = ChatTranscript(title: "\(title) (fork)", serverID: serverID, modelID: modelID, date: date)
        copy.systemPrompt = systemPrompt
        copy.reasoningEffort = reasoningEffort
        copy.projectPath = projectPath
        copy.permissionMode = permissionMode
        copy.allowEdits = allowEdits
        copy.allowCommands = allowCommands
        copy.allowDomains = allowDomains
        copy.allowObserveApps = allowObserveApps
        copy.allowControlApps = allowControlApps
        copy.graphHelper = graphHelper
        copy.studioAgent = studioAgent
        copy.characterIDs = characterIDs
        copy.sceneID = sceneID
        copy.promptChat = promptChat
        copy.object3D = object3D
        copy.promptCharacterID = promptCharacterID
        copy.promptModel = promptModel
        copy.promptAspect = promptAspect
        copy.promptLoRAs = promptLoRAs
        copy.promptFineTune = promptFineTune
        copy.promptVideoSpeed = promptVideoSpeed
        copy.promptState = promptState
        copy.allowRuns = allowRuns
        copy.brief = brief
        copy.parentID = id
        copy.depth = depth
        let newIDs = Dictionary(uniqueKeysWithValues: range.map { ($0.id, UUID()) })
        for old in range {
            var t = old
            t.id = newIDs[old.id]!
            if var q = t.quote {
                q.turnID = q.turnID.flatMap { newIDs[$0] }
                t.quote = q
            }
            copy.append(t)
        }
        return copy
    }

    /// The images and videos attached to the shown branch's messages.
    public var attachments: [String] { turns.flatMap(\.images) }

    /// A title from the first user message: its first non-blank line, at most 48 characters.
    public static func title(from text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty } ?? ""
        guard !line.isEmpty else { return "New Chat" }
        return line.count > 48 ? String(line.prefix(47)) + "…" : line
    }

    // MARK: Codable (version 1 files had a flat `turns` list)

    enum CodingKeys: String, CodingKey {
        case version, id, title, created, updated, serverID, modelID, systemPrompt, reasoningEffort, nodes, activeLeaf
        case choices, turns, projectPath, permissionMode, allowEdits, allowCommands, graphHelper, studioAgent, characterIDs, sceneID, allowRuns, allowDomains
        case allowObserveApps, allowControlApps
        case pinned, archived, lastViewed, parentID, worktree, brief, depth, changesOpen, sidePanel, sidePanelClosed, browserURL, showAllSteps
        case openFiles, activeFile, loadedTools, hookContext, wakeups
        case promptChat, promptCharacterID, promptModel, promptAspect, promptLoRAs, promptFineTune, promptVideoSpeed, promptState, object3D
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        created = try c.decode(Date.self, forKey: .created)
        updated = try c.decode(Date.self, forKey: .updated)
        serverID = try c.decodeIfPresent(String.self, forKey: .serverID)
        modelID = try c.decodeIfPresent(String.self, forKey: .modelID)
        systemPrompt = try c.decodeIfPresent(String.self, forKey: .systemPrompt)
        reasoningEffort = try c.decodeIfPresent(String.self, forKey: .reasoningEffort)
        projectPath = try c.decodeIfPresent(String.self, forKey: .projectPath)
        permissionMode = try c.decodeIfPresent(String.self, forKey: .permissionMode)
        allowEdits = try c.decodeIfPresent(Bool.self, forKey: .allowEdits)
        allowCommands = try c.decodeIfPresent([String].self, forKey: .allowCommands)
        graphHelper = try c.decodeIfPresent(Bool.self, forKey: .graphHelper)
        studioAgent = try c.decodeIfPresent(Bool.self, forKey: .studioAgent)
        characterIDs = try c.decodeIfPresent([UUID].self, forKey: .characterIDs)
        sceneID = try c.decodeIfPresent(String.self, forKey: .sceneID)
        promptChat = try c.decodeIfPresent(Bool.self, forKey: .promptChat)
        object3D = try c.decodeIfPresent(UUID.self, forKey: .object3D)
        promptCharacterID = try c.decodeIfPresent(UUID.self, forKey: .promptCharacterID)
        promptModel = try c.decodeIfPresent(String.self, forKey: .promptModel)
        promptAspect = try c.decodeIfPresent(String.self, forKey: .promptAspect)
        promptLoRAs = try c.decodeIfPresent([PromptLoRAPin].self, forKey: .promptLoRAs)
        promptFineTune = try c.decodeIfPresent(String.self, forKey: .promptFineTune)
        promptVideoSpeed = try c.decodeIfPresent(String.self, forKey: .promptVideoSpeed)
        promptState = try c.decodeIfPresent(JSONValue.self, forKey: .promptState)
        allowRuns = try c.decodeIfPresent(Bool.self, forKey: .allowRuns)
        allowDomains = try c.decodeIfPresent([String].self, forKey: .allowDomains)
        allowObserveApps = try c.decodeIfPresent([String].self, forKey: .allowObserveApps)
        allowControlApps = try c.decodeIfPresent([String].self, forKey: .allowControlApps)
        pinned = try c.decodeIfPresent(Bool.self, forKey: .pinned)
        archived = try c.decodeIfPresent(Bool.self, forKey: .archived)
        lastViewed = try c.decodeIfPresent(Date.self, forKey: .lastViewed)
        parentID = try c.decodeIfPresent(UUID.self, forKey: .parentID)
        worktree = try c.decodeIfPresent(SessionWorktree.self, forKey: .worktree)
        sidePanel = try c.decodeIfPresent(String.self, forKey: .sidePanel)
            ?? (try c.decodeIfPresent(Bool.self, forKey: .changesOpen) == true ? "changes" : nil)
        sidePanelClosed = try c.decodeIfPresent(Bool.self, forKey: .sidePanelClosed)
        openFiles = try c.decodeIfPresent([String].self, forKey: .openFiles)
        activeFile = try c.decodeIfPresent(String.self, forKey: .activeFile)
        browserURL = try c.decodeIfPresent(String.self, forKey: .browserURL)
        showAllSteps = try c.decodeIfPresent(Bool.self, forKey: .showAllSteps)
        brief = try c.decodeIfPresent(String.self, forKey: .brief)
        loadedTools = try c.decodeIfPresent([String].self, forKey: .loadedTools)
        hookContext = try c.decodeIfPresent(String.self, forKey: .hookContext)
        wakeups = try c.decodeIfPresent([Wakeup].self, forKey: .wakeups)
        depth = try c.decodeIfPresent(Int.self, forKey: .depth)
        if let nodes = try c.decodeIfPresent([ChatTurn].self, forKey: .nodes) {
            self.nodes = nodes
            activeLeaf = try c.decodeIfPresent(UUID.self, forKey: .activeLeaf)
            choices = try c.decodeIfPresent([UUID: UUID].self, forKey: .choices) ?? [:]
        } else {
            nodes = []
            for t in try c.decodeIfPresent([ChatTurn].self, forKey: .turns) ?? [] { append(t) }
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(2, forKey: .version)
        try c.encode(id, forKey: .id)
        try c.encode(title, forKey: .title)
        try c.encode(created, forKey: .created)
        try c.encode(updated, forKey: .updated)
        try c.encodeIfPresent(serverID, forKey: .serverID)
        try c.encodeIfPresent(modelID, forKey: .modelID)
        try c.encodeIfPresent(systemPrompt, forKey: .systemPrompt)
        try c.encodeIfPresent(reasoningEffort, forKey: .reasoningEffort)
        try c.encodeIfPresent(projectPath, forKey: .projectPath)
        try c.encodeIfPresent(permissionMode, forKey: .permissionMode)
        try c.encodeIfPresent(allowEdits, forKey: .allowEdits)
        try c.encodeIfPresent(allowCommands, forKey: .allowCommands)
        try c.encodeIfPresent(graphHelper, forKey: .graphHelper)
        try c.encodeIfPresent(studioAgent, forKey: .studioAgent)
        try c.encodeIfPresent(characterIDs, forKey: .characterIDs)
        try c.encodeIfPresent(sceneID, forKey: .sceneID)
        try c.encodeIfPresent(promptChat, forKey: .promptChat)
        try c.encodeIfPresent(object3D, forKey: .object3D)
        try c.encodeIfPresent(promptCharacterID, forKey: .promptCharacterID)
        try c.encodeIfPresent(promptModel, forKey: .promptModel)
        try c.encodeIfPresent(promptAspect, forKey: .promptAspect)
        try c.encodeIfPresent(promptLoRAs, forKey: .promptLoRAs)
        try c.encodeIfPresent(promptFineTune, forKey: .promptFineTune)
        try c.encodeIfPresent(promptVideoSpeed, forKey: .promptVideoSpeed)
        try c.encodeIfPresent(promptState, forKey: .promptState)
        try c.encodeIfPresent(allowRuns, forKey: .allowRuns)
        try c.encodeIfPresent(allowDomains, forKey: .allowDomains)
        try c.encodeIfPresent(allowObserveApps, forKey: .allowObserveApps)
        try c.encodeIfPresent(allowControlApps, forKey: .allowControlApps)
        try c.encodeIfPresent(pinned, forKey: .pinned)
        try c.encodeIfPresent(archived, forKey: .archived)
        try c.encodeIfPresent(lastViewed, forKey: .lastViewed)
        try c.encodeIfPresent(parentID, forKey: .parentID)
        try c.encodeIfPresent(worktree, forKey: .worktree)
        try c.encodeIfPresent(sidePanel, forKey: .sidePanel)
        try c.encodeIfPresent(sidePanelClosed, forKey: .sidePanelClosed)
        try c.encodeIfPresent(openFiles, forKey: .openFiles)
        try c.encodeIfPresent(activeFile, forKey: .activeFile)
        try c.encodeIfPresent(browserURL, forKey: .browserURL)
        try c.encodeIfPresent(showAllSteps, forKey: .showAllSteps)
        try c.encodeIfPresent(brief, forKey: .brief)
        try c.encodeIfPresent(loadedTools, forKey: .loadedTools)
        try c.encodeIfPresent(hookContext, forKey: .hookContext)
        try c.encodeIfPresent((wakeups ?? []).isEmpty ? nil : wakeups, forKey: .wakeups)
        try c.encodeIfPresent(depth, forKey: .depth)
        try c.encode(nodes, forKey: .nodes)
        try c.encodeIfPresent(activeLeaf, forKey: .activeLeaf)
        try c.encode(choices, forKey: .choices)
    }
}

/// A library LoRA a prompt chat pins (its header's LoRA menu), with the strength drafts use it at.
public struct PromptLoRAPin: Codable, Equatable, Hashable, Sendable {
    public var id: String
    public var strength: Double

    public init(id: String, strength: Double = 0.8) {
        self.id = id
        self.strength = strength
    }
}


/// A message the agent asked its chat to get later (`wake_me`). Lives in LLMClient because the transcript stores it.
public struct Wakeup: Codable, Equatable, Sendable {
    public var id: UUID
    public var at: Date
    public var note: String

    public init(id: UUID = UUID(), at: Date, note: String) {
        self.id = id
        self.at = at
        self.note = note
    }
}
