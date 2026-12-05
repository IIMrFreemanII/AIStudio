import AIStudioLibrary
import AIStudioProtocol
import Agent
import AppKit
import ClaudeEngine
import CodeEditing
import Foundation
import GraphRuntime
import LLMClient
import NodesRemote
import PromptStudio
import UIControl
import Observation
import MovieCore

/// An open chat tab: the saved transcript plus what only exists while it's open (the draft, the reply streaming in).
/// A coding chat's right-hand panel.
package enum SidePanel: String, CaseIterable, Identifiable {
    case files, changes, plans, web, terminal, flow

    package var id: String { rawValue }
    package var title: String {
        switch self {
        case .files: "Files"
        case .changes: "Changes"
        case .plans: "Plans"
        case .web: "Browser"
        case .terminal: "Terminal"
        case .flow: "Flow"
        }
    }
    package var symbol: String {
        switch self {
        case .files: "folder"
        case .changes: "plusminus"
        case .plans: "list.bullet.clipboard"
        case .web: "globe"
        case .terminal: "terminal"
        case .flow: "point.3.connected.trianglepath.dotted"
        }
    }
    /// The menu shortcut that shows it (none for a flow's run).
    package var shortcut: String? {
        switch self {
        case .files: "⇧⌘E"
        case .changes: "⇧⌘D"
        case .plans: "⇧⌘P"
        case .web: "⇧⌘B"
        case .terminal: "⌃`"
        case .flow: nil
        }
    }
}

@MainActor @Observable
package final class ChatDocument: Identifiable {
    package let id: UUID
    package var transcript: ChatTranscript
    package var draft = ""
    /// A message typed while a reply streamed: sent when that reply ends well, else put back in the draft.
    package var queued: String?
    /// The assistant turn being written, while a reply streams.
    package var liveTurnID: UUID?
    /// The engine's state reported during the request (cold start phases).
    package var engine: EngineStatus?
    /// What each character media being made is doing ("picture: Starting GPU 0:42"), by `ChatMedia` id; not saved.
    package var mediaPhase: [UUID: String] = [:]
    /// When the request in progress started.
    package var requestStarted: Date?
    /// Attachments for the message being written.
    package var pending: [PendingAttachment] = []
    /// Videos being made smaller before they're added to `pending`, and why the last one couldn't be.
    package var preparingVideos = 0
    package var attachNote: String?
    /// The user message being edited in place.
    package var editingTurnID: UUID?
    /// One of the chats the user opened lately, kept loaded and listed in the Window menu. Only the most recent few
    /// stay so (`AppModel.recentChatLimit`); a session that is still working when it drops out stays loaded, hidden.
    package var isRecent = true
    /// Called after a permission, question or plan card is answered (the dock badge).
    @ObservationIgnored package var onPendingChange: (@MainActor () -> Void)?
    @ObservationIgnored package var task: Task<Void, Never>?

    // MARK: coding chats

    /// The `ask_user` questions waiting for the user's answer (their card), and the answer channel.
    package var question: PendingQuestion?
    @ObservationIgnored package var questionAnswer: CheckedContinuation<[UserAnswer]?, Never>?
    /// The passage the message being written replies to.
    package var replyTo: ChatQuote?
    /// Widgets' last reported state (JSON), by tool call id, and what was last sent to the model.
    package var widgetStates: [String: String] = [:]
    @ObservationIgnored package var sentWidgetStates: [String: String] = [:]
    /// A turn to scroll to and flash (a quote's original).
    package var highlightTurnID: UUID?

    /// A tool call waiting for the user's answer, and the question's answer channel.
    package var permission: PermissionRequest?
    @ObservationIgnored package var permissionAnswer: CheckedContinuation<PermissionAnswer, Never>?
    /// The running agent reply's shared state, where mode and effort changes reach it (nil: no reply running).
    @ObservationIgnored package var agentContext: ToolContext?
    /// Live output of running commands, by call id.
    package var toolOutputs: [String: String] = [:]
    /// Auto mode's verdicts on this reply's calls (call id → allowed, why), for the shield on their rows.
    package var reviews: [String: (allowed: Bool, reason: String)] = [:]
    /// The to-do list of the run in progress (nil: the transcript's last `todo_write` is the list).
    package var liveTodos: [ToolContext.Todo]?
    /// The agent's to-do list: the run's while it works, else derived from the transcript.
    package var todos: [ToolContext.Todo] {
        get { liveTodos ?? transcript.todoList }
        set { liveTodos = newValue }
    }
    package var todosCollapsed = false
    /// The in-progress step and when it last changed.
    package var todoStepStarted: (content: String, at: Date)?
    /// Background commands (dev servers…) the agent started, and the ids of those still running.
    @ObservationIgnored package lazy var jobs = BackgroundJobs()
    @ObservationIgnored package var jobsObserved = false
    /// Drives other apps for the `ui_*` tools. Lives with the chat so element ids survive from one reply to the next;
    /// made on the first reply that needs it (its recordings go in the chat's files folder).
    @ObservationIgnored package var uiDriver: UIDriver?
    /// Subfolder instruction files this chat's agent has been given (with a read_file result).
    @ObservationIgnored package let instructionTracker = InstructionTracker()
    /// The app being recorded (the "controlling" panel stays up until the recording stops or the reply ends).
    @ObservationIgnored package var uiRecordingApp: String?
    /// A prompt chat's draft waiting on its cost card (above the composer); Run or Cancel answers it.
    package var costGate: CostGate?
    /// A docked prompt chat's node (its workflow is `workflowID`): Use in Node writes a try into it. Not saved.
    package var promptTarget: PromptBuilderTarget?
    /// A prompt chat's record while a reply runs (its tools write it; saved to `transcript.promptState`).
    package var promptRecord: PromptEngineRecord?
    /// A macOS permission the `ui_*` tools lacked: the chat shows a setup card for it.
    package var uiAccessNeeded: UIAccessKind?
    /// Files the agent read or wrote in this chat (path → modification date then), carried from one reply to the next
    /// so an edit doesn't need a fresh read every turn. In memory only: after a restart the agent reads once more.
    @ObservationIgnored package var readStamps: [String: Date] = [:]
    package var runningJobs: [String] = []
    /// The chat's terminals (the side panel's Terminal tab), in memory only: a shell can't be saved. A chat with
    /// terminals stays loaded; they end when the chat or the app closes.
    package var terminals: [TerminalSession] = []
    package var activeTerminalID: UUID?
    /// Bumped to put the cursor back in the composer (⌃` from the terminal).
    package var composerFocusRequest = 0
    package var activeTerminal: TerminalSession? {
        terminals.first { $0.id == activeTerminalID } ?? terminals.last
    }
    /// Where the files the agent changed are saved, for "Rewind to Here".
    @ObservationIgnored package var checkpointStore: CheckpointStore?
    /// The plan `exit_plan` waits for approval of (its card), and the answer channel.
    package var plan: PendingPlan?
    @ObservationIgnored package var planAnswer: CheckedContinuation<PlanAnswer, Never>?
    /// The conversation is being summarized.
    package var compacting = false
    /// The system prompt and tool definitions of the last run, estimated in tokens: the context meter's base before
    /// the server has counted a reply (`ChatTranscript.contextUse`).
    package var contextOverhead: Int?
    /// The message a rewind goes back to before (its card), and the files that would be restored.
    package var rewindTarget: UUID?
    package var rewindFiles: [URL]?

    // MARK: sessions

    /// Session reports that arrived while a reply was streaming; delivered when it ends.
    package var pendingEvents: [SessionEvent] = []
    /// How many times a session report made this chat continue by itself since the user last wrote.
    package var autoContinues = 0
    /// `propose_session` cards by call id, and what was decided (the started session's id; nil: dismissed).
    package var proposals: [String: SessionProposal] = [:]
    package var proposalDecisions: [String: UUID?] = [:]

    // MARK: flows

    /// Flow results that arrived while a reply was streaming; delivered when it ends.
    package var pendingFlowEvents: [FlowEvent] = []
    /// The run a `flow` tool call started, by call id (in memory; the tool's result text names the run too).
    package var flowRunByCall: [String: String] = [:]
    /// The run open in the side panel's Flow pane (nil: none, and the rail has no Flow item). Whether it's on screen
    /// is `sidePanel == .flow`: switching to another pane keeps the run, to come back to.
    package var flowPanelRunID: String?
    /// The pane shown before a run's Flow pane took over: where Close Run goes back to.
    package var tabBeforeFlow: SidePanel?

    // MARK: git

    /// The chat's repository at a glance (nil: not a repository, or not looked at yet).
    package var git: GitState?
    package var gitRefreshing = false
    @ObservationIgnored package var gitRefreshAgain = false
    package var gitError: String?
    package var changesScope: ChangesScope = .uncommitted
    /// The path of the file whose diff is shown.
    package var selectedChange: String?
    /// Diff text by "\(scope)|\(path)"; cleared on every refresh.
    package var diffCache: [String: String] = [:]
    package var commitDraft = ""
    /// Changed files left out of the next commit (unticked in Changes); every other file goes in.
    package var commitExcluded: Set<String> = []
    package var drafting = false
    package var prSheet: PRDraft?
    /// The side panel's tab, kept while the panel is closed (Files until another is picked).
    package var sideTab: SidePanel {
        get {
            let tab = transcript.sidePanel.flatMap(SidePanel.init(rawValue:)) ?? .files
            return tab == .flow && flowPanelRunID == nil ? .files : tab  // the run isn't kept with the chat
        }
        set { transcript.sidePanel = newValue.rawValue }
    }
    /// The right-hand panel of a coding chat: shown (on its tab) unless the user closed it; nil: closed. Saved with
    /// the chat.
    package var sidePanel: SidePanel? {
        get { transcript.sidePanelClosed == true ? nil : sideTab }
        set {
            if let newValue { sideTab = newValue; transcript.sidePanelClosed = nil } else { transcript.sidePanelClosed = true }
        }
    }
    /// The panel shows Changes. Setting false closes the panel only when it shows Changes.
    package var changesOpen: Bool {
        get { sidePanel == .changes }
        set { if newValue { sidePanel = .changes } else if sidePanel == .changes { sidePanel = nil } }
    }

    /// The Browser tab's page (made when the tab is first shown; the address is saved as `transcript.browserURL`).
    package var webPage: ChatWebPage?

    // MARK: files (the side panel's Files tab)

    /// The project's files (nil: not listed yet), while a listing runs, and a listing asked for meanwhile.
    package var fileTree: FileTree?
    /// The same files for finding paths in replies (links to them).
    package var fileIndex: ProjectFileIndex?
    package var filesRefreshing = false
    @ObservationIgnored package var filesRefreshAgain = false
    package var expandedFolders: Set<String> = []
    /// What's opened in the transcript (in memory): a run's folded work (`run:<first reply>`), a long message
    /// (`msg:<id>`), a step's text in a run (`prose:<id>`), a thinking block (`think:<id>`). Kept here, not in the
    /// views, so lazily rebuilt rows don't forget it.
    package var openRuns: Set<String> = []
    /// Tool cards opened or closed by hand, by call ID (absent: the card's default).
    package var toolOpen: [String: Bool] = [:]

    /// Opens or closes an item of `openRuns`.
    package func toggleOpen(_ key: String) {
        if openRuns.contains(key) { openRuns.remove(key) } else { openRuns.insert(key) }
    }
    package var fileFilter = ""
    /// The files open under the tree (tabs, saved with the chat) and their editors.
    package let openFiles = OpenFiles()
    /// The editor takes the chat column (Expand).
    package var editorExpanded = false
    /// The Files pane's width before Widen (nil: not widened).
    package var filesWideRestore: Double?
    /// The tabs restored from the transcript are checked against the tree once, after its first listing.
    package var restoredTabsChecked = false
    /// Bumped when the agent may have changed files: an open preview reads its file again.
    package var filesRevision = 0
    /// The plan selected in the Plans tab (its call id; nil: the newest).
    package var selectedPlan: String?

    /// The Memory pane is open for this chat (`/memory`).
    package var memoryPaneOpen = false
    /// The Scheduled Prompts sheet is open for this chat (`/schedule`).
    package var schedulePaneOpen = false

    package var isCoding: Bool { transcript.projectPath != nil }
    /// Which kind of agent chat this is, for the skills it can use (nil: not a skill-using chat).
    package var agentKind: AgentKind? {
        if isCoding { return .coding }
        if isStudio { return .studio }
        if isObject3D { return .object }
        if isPrompt { return .prompt }
        return nil
    }
    /// A graph helper: its tools work on a workflow tab (`workflowID`, else the active one).
    package var isGraphHelper: Bool { transcript.graphHelper == true }
    /// Uses tools (and so permission modes).
    package var isAgent: Bool { isCoding || isGraphHelper || isStudio || isPrompt }
    /// The Studio agent (it drives AIStudio from the floating panel).
    package var isStudio: Bool { transcript.studioAgent == true }
    /// A prompt chat: the prompt engine's tools, one request a message (see `promptReply`).
    package var isPrompt: Bool { transcript.promptChat == true }
    /// A 3D object's agent chat (see `object3DReply`); lives in the object's workspace, not in the Sessions list.
    package var isObject3D: Bool { transcript.object3D != nil }
    /// A chat with one or more characters (see `characterReply`).
    package var isCharacter: Bool { transcript.characterIDs?.isEmpty == false }
    /// The workflow tab a docked helper belongs to.
    package var workflowID: UUID?
    /// The graph before and after the helper's last reply that changed it (for its Undo button).
    package var lastHelperEdit: (before: Graph, after: Graph, changes: [String])?
    package var projectURL: URL? { transcript.projectPath.map { URL(fileURLWithPath: $0) } }
    package var mode: PermissionMode {
        get { transcript.permissionMode.flatMap(PermissionMode.init(rawValue:)) ?? .ask }
        set {
            transcript.permissionMode = newValue.rawValue
            // A reply running: its next calls go by the new mode, and a call waiting on its card is decided again.
            guard let ctx = agentContext, ctx.mode != newValue else { return }
            ctx.userChangedMode(newValue)
            if let r = permission {
                let d = PermissionEngine.decide(effect: r.effect, inProject: r.inProject, command: r.preview.command,
                                                domain: r.preview.domain, app: r.preview.app, mode: newValue, rules: rules)
                if d != .ask { answer(.recheck) }
            }
        }
    }
    /// The thinking effort; a running reply takes it from its next request on.
    package var reasoningEffort: String? {
        get { transcript.reasoningEffort }
        set {
            transcript.reasoningEffort = newValue
            agentContext?.reasoningEffort = newValue
        }
    }
    package var rules: AllowRules {
        AllowRules(edits: transcript.allowEdits ?? false, commandPrefixes: transcript.allowCommands ?? [],
                   runs: transcript.allowRuns ?? false, domains: transcript.allowDomains ?? [],
                   observeApps: transcript.allowObserveApps ?? [], controlApps: transcript.allowControlApps ?? [])
    }

    /// Answers the pending permission question.
    package func answer(_ a: PermissionAnswer) {
        let c = permissionAnswer
        permissionAnswer = nil
        permission = nil
        c?.resume(returning: a)
        onPendingChange?()
    }

    /// Answers the open `ask_user` questions (nil: skipped) and lets the reply go on.
    package func answerQuestion(_ answers: [UserAnswer]?) {
        let c = questionAnswer
        questionAnswer = nil
        question = nil
        c?.resume(returning: answers)
        onPendingChange?()
    }

    /// Answers the pending plan and lets the reply go on.
    package func answerPlan(_ a: PlanAnswer) {
        let c = planAnswer
        planAnswer = nil
        plan = nil
        c?.resume(returning: a)
        onPendingChange?()
    }

    package init(transcript: ChatTranscript) {
        id = transcript.id
        self.transcript = transcript
        if let files = transcript.openFiles, !files.isEmpty {
            openFiles.list = FileTabList(tabs: files, active: transcript.activeFile.flatMap { files.contains($0) ? $0 : nil } ?? files.first)
        } else {
            restoredTabsChecked = true
        }
    }

    package var title: String { transcript.title }
    package var isStreaming: Bool { liveTurnID != nil }

    /// A tool call's status from its result turn. "running" only while the reply runs: a call the reply was stopped
    /// before (no result yet) or left running is "failed", not a spinner ("Asking…") that never ends.
    package func toolStatus(_ result: ChatTurn?) -> String {
        let s = result?.toolStatus ?? "running"
        return s == "running" && !isStreaming ? "failed" : s
    }

    /// The call whose card waits on the user: an approval, a question or a plan.
    package var waitingCallID: String? { permission?.call.id ?? question?.callID ?? plan?.callID }
    package var modelKey: LLMKey? {
        guard let s = transcript.serverID, let m = transcript.modelID else { return nil }
        return LLMKey(serverID: s, modelID: m)
    }
}

/// `ask_user` questions shown as a card until the user answers.
package struct PendingQuestion: Equatable {
    package var callID: String
    package var questions: [UserQuestion]

    package init(callID: String, questions: [UserQuestion]) { self.callID = callID; self.questions = questions }
}

/// An `exit_plan` plan shown as a card until the user answers.
package struct PendingPlan: Equatable {
    package var callID: String
    package var plan: String
}

/// An image or video (a file in the chat's folder) or a text file waiting to be sent.
package enum PendingAttachment: Hashable {
    case image(String)
    case file(ChatFile)

    package var name: String {
        switch self {
        case .image(let n): return n
        case .file(let f): return f.name
        }
    }
}

/// A chat in the Chats panel (read from its file's header fields).
package struct ChatSummary: Identifiable, Hashable {
    package var id: UUID
    package var title: String
    package var updated: Date
    package var modelID: String?
    package var coding = false
    package var helper = false
    package var studio = false
    package var character = false
    package var prompt = false
    /// A 3D object's agent chat (hidden from the Sessions list and the welcome page).
    package var object3D = false
    package var status: SessionStatus = .idle
    package var pinned = false
    package var archived = false
    package var parentID: UUID?
    package var branch: String?
    package var projectName: String?
    /// The project folder (a worktree session's repository), for "new session in this project".
    package var projectPath: String?
    package var todoDone: Int?
    package var todoTotal: Int?
    /// A character chat's first character (its portrait stands for the chat on the welcome page).
    package var characterID: UUID?
    /// The pictures and videos made in it (only filled by `list(made: true)`, for the welcome page).
    package var made: [ChatMadeFile] = []
}

/// Saved chats in the library's `chats/` folder: `<id>.json` (the transcript) and `<id>/` (attachments).
package struct ChatStore {
    package let root: URL

    package func url(_ id: UUID) -> URL { root.appendingPathComponent("\(id.uuidString).json") }
    package func filesFolder(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }
    package func exists(_ id: UUID) -> Bool { FileManager.default.fileExists(atPath: url(id).path) }

    package static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    package static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    package func load(_ id: UUID) -> ChatTranscript? {
        guard let data = try? Data(contentsOf: url(id)) else { return nil }
        return try? Self.decoder.decode(ChatTranscript.self, from: data)
    }

    package func save(_ t: ChatTranscript) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Self.encoder.encode(t).write(to: url(t.id), options: .atomic)
    }

    /// `made`: also each chat's pictures and videos (the welcome page's recent generations).
    package func list(made: Bool = false) -> [ChatSummary] {
        let files = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }.compactMap { u -> ChatSummary? in
            guard let data = try? Data(contentsOf: u), let t = try? Self.decoder.decode(ChatTranscript.self, from: data)
            else { return nil }
            let progress = t.todoProgress
            return ChatSummary(id: t.id, title: t.title, updated: t.updated, modelID: t.modelID, coding: t.projectPath != nil,
                               helper: t.graphHelper == true, studio: t.studioAgent == true, character: t.characterIDs?.isEmpty == false,
                               prompt: t.promptChat == true, object3D: t.object3D != nil, status: t.savedStatus, pinned: t.pinned == true,
                               archived: t.archived == true, parentID: t.parentID, branch: t.worktree?.branch,
                               projectName: (t.worktree?.repo ?? t.projectPath).map { ($0 as NSString).lastPathComponent },
                               projectPath: t.worktree?.repo ?? t.projectPath,
                               todoDone: progress?.done, todoTotal: progress?.total, characterID: t.characterIDs?.first,
                               made: made ? t.madeFiles : [])
        }.sorted { $0.updated > $1.updated }
    }

    /// To the Trash (deleted outright in automated runs).
    package func delete(_ id: UUID, useTrash: Bool) {
        for u in [url(id), filesFolder(id)] where FileManager.default.fileExists(atPath: u.path) {
            if useTrash { try? FileManager.default.trashItem(at: u, resultingItemURL: nil) }
            else { try? FileManager.default.removeItem(at: u) }
        }
    }
}

/// A model on a GPU server.
/// A model action the user started that the server hasn't finished.
package enum LLMAction: Equatable {
    case starting, stopping, cancelling, removing
}

/// The LLMs on the GPU servers: their listings and engine states, installs, and keeping a chat's model warm.
///
/// Warmth: sessions that are working or waiting keep their model warm, but a reply waiting on its tools only for about
/// one cold start (`AppModel.keepWarmToolCap`). While a chat tab is in front, the app is active and the user did something in the last 10 minutes, its
/// model gets a keepalive every minute (the server shuts the GPU down a few minutes after the last one). Its status
/// is polled every 10 s while it isn't cold, for the chat header.
@MainActor @Observable
package final class LLMCatalog {
    package var listings: [String: LLMListing] = [:]
    package var errors: [String: String] = [:]
    package var statuses: [LLMKey: LLMStatus] = [:] {
        didSet {
            // "$x so far" never goes down within one warm period: the server's figure can step back (Stop sets the end
            // time, a snapshot restore its own start), and the money was spent anyway.
            for (key, s) in statuses {
                switch s.state {
                case "ready", "stopping", "loading":
                    if let c = s.costUSD, c > (peakCost[key] ?? 0) { peakCost[key] = c }
                default:
                    if peakCost[key] != nil { peakCost[key] = nil }
                }
            }
        }
    }
    /// The highest "so far" cost seen in the model's current warm period.
    @ObservationIgnored private var peakCost: [LLMKey: Double] = [:]

    // GPU fallback (LLMGPUFallback.swift): each model's presets to try when its GPU doesn't come within 2 min, saved
    // by "serverID|modelID"; the model's own settings while a start runs on another preset, and what the chip says.
    package var gpuFallbacks: [String: [GPUPreset]] = GPUFallback.decode(UserDefaults.standard.string(forKey: "gpuFallbacks")) {
        didSet { if !ChatsModel.isAutomatedRun { UserDefaults.standard.set(GPUFallback.encode(gpuFallbacks), forKey: "gpuFallbacks") } }
    }
    package var gpuNotes: [LLMKey: String] = [:]
    @ObservationIgnored package var fallbackRuns: [LLMKey: (original: LLMModel, tried: Set<GPUPreset>)] = [:]
    @ObservationIgnored package var switchTasks: [LLMKey: Task<String?, Never>] = [:]
    @ObservationIgnored package var lastSwitch: [LLMKey: Date] = [:]
    package var refreshing: Set<String> = []
    /// "Make Mac Copy…": a model on a GPU server converted to GGUF, downloaded and installed on This Mac.
    @ObservationIgnored package lazy var macCopies = MacCopies(catalog: self)
    /// Set by the app: shows a cost sheet for the offer (nil: the offer just runs).
    @ObservationIgnored package var presentMacCopyOffer: (@MainActor (MacCopyOffer) -> Void)?
    /// What the user asked a model's server to do and it hasn't finished: one at a time per model. Menus show it
    /// greyed out ("Starting…"), and polls don't overwrite the status while it runs.
    package var pending: [LLMKey: LLMAction] = [:]
    /// The last action that failed, per model, shown under its row and in the chat's model menu until the next one.
    package var actionErrors: [LLMKey: String] = [:]
    /// Bumped by every action: a poll asked before it answers about the old state, so its answer is dropped.
    @ObservationIgnored private var epoch: [LLMKey: Int] = [:]
    @ObservationIgnored package let connections: ConnectionStore
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var ticks = 0
    @ObservationIgnored private var monitor: Any?
    @ObservationIgnored package var lastActivity = Date()
    /// What should be kept warm now (set by the app model: the chat in front).
    @ObservationIgnored package var focus: () -> LLMKey? = { nil }
    /// The models of sessions that are working or waiting: kept warm whether or not the user is around.
    @ObservationIgnored package var working: () -> Set<LLMKey> = { [] }

    /// The Claude subscription's usage-limit state from the CLI's last reply (Claude chats warn when it is close).
    package var claudeLimit: ClaudeLimit? = ClaudeCode.limit
    /// Why Claude chats can't run on the installed CLI (too old), if so.
    package var claudeCLIProblem: String?
    @ObservationIgnored private var versionObserver: NSObjectProtocol?

    package init(connections: ConnectionStore) {
        self.connections = connections
        listings[ClaudeSource.serverID] = LLMListing(models: ClaudeSource.listingModels())
        ClaudeCode.onLimit = { [weak self] limit in
            Task { @MainActor in if self?.claudeLimit != limit { self?.claudeLimit = limit } }
        }
        versionObserver = NotificationCenter.default.addObserver(forName: ClaudeCode.versionChecked, object: nil,
                                                                 queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.claudeVersionChecked() }
        }
        checkClaudeCLI()
    }

    package func client(_ serverID: String) -> LLMServerClient? {
        if ClaudeSource.isClaude(serverID) { return Self.claudeAvailable ? claudeClient() : nil }
        if LocalMacSource.isLocal(serverID) {
            guard let url = LocalServer.shared.baseURL, let token = LocalServer.shared.token else { return nil }
            return LLMServerClient(baseURL: url, token: token)
        }
        guard let c = connections.connection(serverID), c.kind == .gpu, let url = c.url else { return nil }
        var client = LLMServerClient(baseURL: url, token: ConnectionToken.read(serverID) ?? "")
        client.gpuWait = gpuWaitPolicy(serverID)
        return client
    }

    package var servers: [ServerConnection] {
        connections.gpuServers + (LocalServer.shared.available ? [.thisMac] : []) + (Self.claudeAvailable ? [.claude] : [])
    }

    /// Installed models, server by server.
    package var models: [(server: ServerConnection, model: LLMModel)] {
        servers.flatMap { s in (listings[s.id]?.models ?? []).filter { $0.installed != false }.map { (s, $0) } }
    }

    package func model(_ key: LLMKey) -> LLMModel? {
        listings[key.serverID]?.models.first { $0.id == key.modelID }
    }

    package func status(_ key: LLMKey) -> LLMStatus? {
        if ClaudeSource.isClaude(key) { return ClaudeSource.readyStatus }
        var known = statuses[key] ?? model(key)?.status
        // Start pressed, the server hasn't answered yet: show it starting (the chip spins, the menu offers Cancel).
        if pending[key] == .starting, known?.isActive != true {
            var st = LLMStatus(state: "starting", phase: "Asking the server for a GPU")
            st.coldStart = known?.coldStart
            known = st
        }
        // Cancel pressed: spinning "Cancelling the start" until the server confirms (not Cold before it has).
        if pending[key] == .cancelling { known = LLMStatus(state: "starting", phase: "Cancelling the start") }
        guard var s = known else { return nil }
        if let peak = peakCost[key], s.costUSD.map({ $0 < peak }) ?? false { s.costUSD = peak }
        return s
    }

    package func refresh(_ serverID: String) async {
        if ClaudeSource.isClaude(serverID) {
            Self.recheckClaude()
            checkClaudeCLI(again: true)
            listings[serverID] = LLMListing(models: ClaudeSource.listingModels())
            errors[serverID] = nil
            return
        }
        if LocalMacSource.isLocal(serverID) {
            refreshing.insert(serverID)
            defer { refreshing.remove(serverID) }
            do { _ = try await LocalServer.shared.ensureRunning() } catch {
                errors[serverID] = error.localizedDescription
                return
            }
        }
        guard let client = client(serverID) else { return }
        refreshing.insert(serverID)
        defer { refreshing.remove(serverID) }
        let asked = epoch
        do {
            let l = try await client.models()
            listings[serverID] = l
            errors[serverID] = nil
            for m in l.models {
                let key = LLMKey(serverID: serverID, modelID: m.id)
                if let s = m.status { applyPolled(s, for: key, epoch: asked[key] ?? 0) }
            }
        } catch {
            errors[serverID] = error.localizedDescription
        }
    }

    package func refreshAll() async {
        for s in servers {
            // Smoke runs end with exit(), which would leave a server started here behind: they start it themselves.
            if LocalMacSource.isLocal(s.id), ServerConnection.isAutomatedRun, LocalServer.shared.state == .stopped { continue }
            await refresh(s.id)
        }
    }

    package func refreshStatus(_ key: LLMKey) async {
        guard !ClaudeSource.isClaude(key) else { return }
        guard let client = client(key.serverID) else { return }
        let asked = askEpoch(key)
        guard let s = try? await client.status(key.modelID) else { return }
        applyPolled(s, for: key, epoch: asked)
    }

    /// The number a poll notes before asking (see `applyPolled`).
    package func askEpoch(_ key: LLMKey) -> Int { epoch[key] ?? 0 }

    /// A poll's answer (listing, status, keepalive): kept unless an action started since it was asked, or is running.
    package func applyPolled(_ s: LLMStatus, for key: LLMKey, epoch asked: Int) {
        guard pending[key] == nil, (epoch[key] ?? 0) == asked else { return }
        statuses[key] = s
    }

    /// What the menus say while an action runs.
    package func busyLabel(_ key: LLMKey) -> String? {
        switch pending[key] {
        case .starting: "Starting…"
        case .stopping: "Shutting Down…"
        case .cancelling: "Cancelling the Start…"
        case .removing: "Removing…"
        case nil: nil
        }
    }

    /// Marks an action as running; returns its number, for `finish`.
    private func begin(_ action: LLMAction, _ key: LLMKey) -> Int {
        let n = (epoch[key] ?? 0) + 1
        epoch[key] = n
        pending[key] = action
        actionErrors[key] = nil
        return n
    }

    /// Ends an action, unless another took over meanwhile (a Stop while the Start's request was out).
    private func finish(_ n: Int, _ key: LLMKey) {
        if epoch[key] == n { pending[key] = nil }
    }

    private func failed(_ key: LLMKey, _ what: String, _ error: Error) {
        actionErrors[key] = "\(what): \(error.localizedDescription)"
        errors[key.serverID] = error.localizedDescription
    }

    package func warm(_ key: LLMKey) async {
        guard !ClaudeSource.isClaude(key) else { return }
        guard pending[key] == nil, let client = client(key.serverID) else { return }
        let n = begin(.starting, key)
        defer { finish(n, key) }
        do {
            let s = try await client.warm(key.modelID)
            if epoch[key] == n {
                statuses[key] = s
            } else if s.isActive, pending[key] == .cancelling {
                // Cancelled while this request was out, and the server got the Stop first: stop the start it began.
                _ = try? await client.stop(key.modelID)
            }
        } catch {
            if epoch[key] == n { failed(key, "Couldn't start", error) }
        }
    }

    /// Stop: "stopping" at once (the GPU takes ~15–25 s to go), then the server's word every 2 s until it's gone.
    /// Allowed while a Start's request is out (it cancels that start); otherwise one action at a time.
    package func stop(_ key: LLMKey) async {
        guard !ClaudeSource.isClaude(key) else { return }
        guard pending[key] == nil || pending[key] == .starting, let client = client(key.serverID) else { return }
        let before = statuses[key] ?? model(key)?.status  // the server's word, not the pending Start's stand-in
        let cancelling = before?.isStarting == true || pending[key] == .starting
        let n = begin(cancelling && before?.state != "loading" ? .cancelling : .stopping, key)
        defer { finish(n, key) }
        if var s = before, s.isActive {
            // Still waiting for a GPU: the server cancels that at once. Loading or ready: the container shuts down.
            s.state = s.state == "starting" ? "cold" : "stopping"
            s.phase = s.isStopping ? "Shutting down the GPU" : nil
            s.progress = nil
            statuses[key] = s
        }
        let s: LLMStatus
        do {
            s = try await client.stop(key.modelID)
        } catch {
            if let before { statuses[key] = before }  // the request failed: nothing is stopping
            failed(key, "Couldn't shut the GPU down", error)
            return
        }
        statuses[key] = s
        // The action's own polls (a timer poll can't end it early): until the server stops saying stopping.
        for _ in 0..<45 where statuses[key]?.isStopping == true {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if let s = try? await client.status(key.modelID) { statuses[key] = s }
        }
    }

    package func remove(_ key: LLMKey) async {
        guard !ClaudeSource.isClaude(key) else { return }
        guard pending[key] == nil, let client = client(key.serverID) else { return }
        let n = begin(.removing, key)
        do {
            try await client.remove(key.modelID)
            statuses[key] = nil
        } catch {
            failed(key, "Couldn't remove it", error)
        }
        finish(n, key)
        await refresh(key.serverID)
    }

    /// Forgets a server's models (it was removed from the list).
    package func forget(server id: String) {
        listings[id] = nil
        errors[id] = nil
        for key in Set(statuses.keys).union(pending.keys).union(actionErrors.keys) where key.serverID == id {
            statuses[key] = nil
            pending[key] = nil
            actionErrors[key] = nil
            epoch[key] = (epoch[key] ?? 0) + 1
        }
    }

    // MARK: warmth

    /// Starts the keepalive / status timer and the activity monitor (once).
    package func start() {
        guard timer == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .scrollWheel]) { [weak self] e in
            self?.lastActivity = Date()
            return e
        }
        timer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.tick() }
        }
    }

    package func tick() async {
        ticks += 1
        // Installs in progress: refresh their server's listing.
        for (sid, l) in listings where !l.installs.isEmpty && !ClaudeSource.isClaude(sid) { await refresh(sid) }
        let focused = focus()
        let busy = working()
        for key in busy.union(focused.map { [$0] } ?? []) where !ClaudeSource.isClaude(key) {
            let st = status(key)
            // One that's off is checked every 30 s too: it may have been started from another chat, a session or
            // the Servers list, and its chip and menu would otherwise say Cold while it loads.
            if st?.isActive == true || st?.isStopping == true || st == nil || ticks % 3 == 0 { await refreshStatus(key) }
            let current = status(key)
            // Keepalive once a minute: for the chat in front while the user is around, for working sessions always.
            let wanted = busy.contains(key) || (key == focused && NSApp.isActive && Date().timeIntervalSince(lastActivity) < 600)
            if ticks % 6 == 0, current?.isActive == true, wanted, pending[key] == nil, let client = client(key.serverID) {
                let asked = epoch[key] ?? 0
                if let s = try? await client.keepalive(key.modelID) { applyPolled(s, for: key, epoch: asked) }
            }
        }
    }
}

/// Which macOS permission the setup card asks for.
package enum UIAccessKind: Equatable {
    case accessibility, screenRecording
}
