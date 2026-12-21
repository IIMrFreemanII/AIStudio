import AIStudioLibrary
import Agent
import AppKit
import Characters
import ClaudeEngine
import Foundation
import LLMClient
import MGDesign
import MovieCore
import PromptStudio
import UIControl

// What the chat's views show, worked out without a UI (docs/metalgraphics-migration-plan.md, phase 5.4): the
// MetalGraphics chat's bridge reads it, and the SwiftUI chat's views did the same work inline until they go. This file
// imports no SwiftUI; menus are `MGMenuItem`s, plain values with their actions.

/// An item of the chat header after the model (a character, a scene, the branch, a prompt chat's pins), as data:
/// the feature's seam (`ChatsHost.featureHeaderEntries`) and the chat's own items.
package struct ChatHeaderEntry {
    package var id: String
    package var title: String
    package var symbol: String
    package var help: String
    /// Not empty: a menu.
    package var menu: [MGMenuItem]
    /// With no menu: a button; nil: text.
    package var action: (@MainActor () -> Void)?
    package var anchor: String

    package init(id: String, title: String, symbol: String = "", help: String = "", menu: [MGMenuItem] = [],
                 action: (@MainActor () -> Void)? = nil, anchor: String = "") {
        self.id = id
        self.title = title
        self.symbol = symbol
        self.help = help
        self.menu = menu
        self.action = action
        self.anchor = anchor
    }
}

/// A row of the bar above a character chat's composer (`ChatsHost.featureBarEntries`): what waits, and its buttons.
package struct ChatBarEntry {
    package struct Button {
        package var title: String
        package var prominent: Bool
        package var help: String
        package var action: @MainActor () -> Void

        package init(title: String, prominent: Bool = false, help: String = "", action: @escaping @MainActor () -> Void) {
            self.title = title
            self.prominent = prominent
            self.help = help
            self.action = action
        }
    }

    package var id: String
    package var text: String
    package var buttons: [Button]

    package init(id: String, text: String, buttons: [Button]) {
        self.id = id
        self.text = text
        self.buttons = buttons
    }
}

package enum ChatFacts {
    // MARK: Thinking effort

    package static let effortHelp = "How hard the model thinks before answering. On/Off models switch thinking; gpt-oss and Edge0 have levels."

    package static func effortLabel(_ value: String?) -> String {
        guard let v = value else { return "Model's default" }
        switch v {
        case "off": return "Off"
        case "on": return "On"
        case "low": return "Low"
        case "medium": return "Medium"
        case "high": return "High"
        default: return v.prefix(1).uppercased() + v.dropFirst()
        }
    }

    /// The model's levels: its own, today's three for an older server, nil when it can't be controlled.
    @MainActor package static func effortLevels(_ model: ChatsModel, _ doc: ChatDocument) -> [String]? {
        let l = doc.modelKey.flatMap { model.llm.model($0) }?.efforts ?? ["low", "medium", "high"]
        return l.isEmpty ? nil : l
    }

    @MainActor package static func effortMenu(_ levels: [String], doc: ChatDocument) -> [MGMenuItem] {
        var out: [MGMenuItem] = [.header("Thinking effort")]
        for value in [nil] + levels.map({ Optional($0) }) {
            out.append(.button(effortLabel(value), checked: doc.transcript.reasoningEffort == value) { doc.reasoningEffort = value })
        }
        if let cur = doc.transcript.reasoningEffort, !levels.contains(cur) {
            out.append(.button("\(effortLabel(cur)) (not supported by this model)", checked: true, enabled: false) {})
        }
        return out
    }

    // MARK: The model

    /// The engine's state: the reply stream's status lines while it streams, else the server's.
    @MainActor package static func engineStatus(_ model: ChatsModel, _ doc: ChatDocument, _ key: LLMKey) -> LLMStatus? {
        let llm = model.llm
        if let s = llm.status(key), s.isStopping { return s }
        return doc.engine.map { e in
            var st = LLMStatus(state: e.state, phase: e.phase, progress: e.progress)
            st.coldStart = llm.status(key)?.coldStart
            return st
        } ?? llm.status(key)
    }

    /// The engine's words for the header and the menu.
    @MainActor package static func engineText(_ model: ChatsModel, _ doc: ChatDocument) -> EngineText? {
        guard let key = doc.modelKey, !key.isClaude else { return nil }
        let st = engineStatus(model, doc, key)
        let since = doc.isStreaming ? doc.requestStarted : st?.bootSeconds.map { Date().addingTimeInterval(-$0) }
        return EngineText(status: st, model: model.llm.model(key), streaming: doc.isStreaming, since: since, showsCost: false)
    }

    /// The model menu: the models by server, Claude's limits, the GPU's start and stop, Add a Model.
    @MainActor package static func modelMenu(_ model: ChatsModel, _ doc: ChatDocument) -> [MGMenuItem] {
        let llm = model.llm
        let key = doc.modelKey
        let claude = key?.isClaude == true
        var out: [MGMenuItem] = []
        if llm.models.isEmpty { out.append(.header("No models yet")) }
        for s in llm.servers {
            let models = (llm.listings[s.id]?.models ?? []).filter { $0.installed != false }
            guard !models.isEmpty else { continue }
            if llm.servers.count > 1 { out.append(.header(s.name)) }
            for mm in models {
                let k = LLMKey(serverID: s.id, modelID: mm.id)
                let blocked = k.isClaude && doc.isCharacter && CharactersModel.adultOptions
                out.append(.button("\(mm.name)  ·  \(k.isClaude ? "Subscription" : mm.gpuLabel)" + (blocked ? " — SFW only (18+ options on)" : ""),
                                   checked: key == k, enabled: !blocked) { model.setModel(k, for: doc) })
            }
        }
        if claude, let limit = llm.claudeLimit?.notice() {
            out.append(.divider)
            out.append(.header(limit))
        }
        if claude, llm.claudeCLIProblem != nil {
            out.append(.divider)
            out.append(.header("Claude Code is too old: update it (claude update)"))
        }
        if let key, !key.isClaude {
            out.append(.divider)
            let live = engineStatus(model, doc, key)
            if let text = engineText(model, doc) { out.append(.header(text.label(live?.state ?? "cold", cost: true))) }
            if let failure = llm.actionErrors[key] { out.append(.header(failure)) }
            if let busy = llm.busyLabel(key), llm.pending[key] != .starting {
                out.append(.button(busy, icon: "power", enabled: false) {})
            } else if live?.isStopping == true {
                out.append(.button("Shutting the GPU Down…", icon: "power", enabled: false) {})
            } else if live?.isStarting == true {
                out.append(.button("Cancel the Start", icon: "xmark.circle") { Task { await llm.stop(key) } })
            } else if live?.isActive == true {
                out.append(.button("Shut the GPU Down Now", icon: "power") { Task { await llm.stop(key) } })
            } else {
                out.append(.button("Start the Model Now", icon: "play") { Task { await llm.warm(key) } })
            }
        }
        out.append(.divider)
        out.append(.button("Add a Model from a Link…", icon: "link") { model.llmAddRequest = LLMAddRequest() })
        return out
    }

    // MARK: The permission mode

    package static func modeSymbol(_ mode: PermissionMode) -> String {
        switch mode {
        case .bypass: "exclamationmark.shield"
        case .plan: "doc.text.magnifyingglass"
        case .auto: "checkmark.shield"
        default: "lock.shield"
        }
    }

    /// "warning", "accent" or "" (secondary).
    package static func modeTone(_ mode: PermissionMode) -> String {
        mode == .bypass ? "warning" : mode == .ask ? "" : "accent"
    }

    @MainActor package static func modeHelp(_ doc: ChatDocument) -> String {
        let detail: String
        if doc.isGraphHelper {
            switch doc.mode {
            case .ask, .acceptEdits, .auto: detail = "Changes the workflow without asking (one undo step per reply); asks before each run."
            case .plan: detail = "Only looks at the workflow and explains; edits and runs are refused."
            case .bypass: detail = "Changes and runs the workflow without asking."
            }
        } else {
            detail = doc.mode.detail
        }
        return detail + " (⇧⇥ to switch)"
    }

    @MainActor package static func modeMenu(_ doc: ChatDocument) -> [MGMenuItem] {
        var out: [MGMenuItem] = []
        for m in PermissionMode.allCases where m != .auto || doc.isCoding {
            out.append(.button(m.title, checked: doc.mode == m) { doc.mode = m })
        }
        let r = doc.rules
        if r.edits || !r.commandPrefixes.isEmpty || r.runs || !r.domains.isEmpty || !r.observeApps.isEmpty || !r.controlApps.isEmpty {
            let allowed = ((r.edits ? ["edits"] : []) + r.commandPrefixes.map { "“\($0)”" } + (r.runs ? ["runs"] : []) + r.domains
                + r.observeApps.map { "\($0) (look)" } + r.controlApps.map { "\($0) (use)" }).joined(separator: ", ")
            out.append(.divider)
            out.append(.header("Always allowed: " + allowed))
            out.append(.button("Forget Always-Allow Answers") {
                doc.transcript.allowEdits = nil
                doc.transcript.allowCommands = nil
                doc.transcript.allowRuns = nil
                doc.transcript.allowDomains = nil
                doc.transcript.allowObserveApps = nil
                doc.transcript.allowControlApps = nil
            })
        }
        return out
    }

    // MARK: Stats

    package static func statsLine(_ stats: RequestStats, model: String?, effort: String?, compact: Bool) -> String {
        var parts: [String] = []
        if let m = model { parts.append(m) }
        if let t = stats.tokPerSec { parts.append(String(format: "%.0f tok/s", t)) }
        if let c = stats.completionTokens { parts.append("\(c) tokens") }
        if !compact, let ttft = stats.ttftMs { parts.append(String(format: "first token %.1f s", ttft / 1000)) }
        if !compact, let w = stats.waitSeconds, w > 5 { parts.append(String(format: "waited %.0f s", w)) }
        if let c = stats.costUSD, c > 0 { parts.append(String(format: "$%.4f", c)) }
        if let e = effort { parts.append("effort \(effortLabel(e).lowercased())") }
        return parts.joined(separator: " · ")
    }

    package static func statsDetail(_ s: RequestStats) -> String {
        var parts: [String] = []
        if let t = s.tokPerSec { parts.append(String(format: "%.0f tok/s", t)) }
        if let c = s.completionTokens { parts.append("\(c) tokens") }
        if let ttft = s.ttftMs { parts.append(String(format: "first token %.1f s", ttft / 1000)) }
        if let w = s.waitSeconds, w > 1 { parts.append(String(format: "waited %.0f s for the model", w)) }
        parts.append(duration(s.seconds))
        if let c = s.costUSD, c > 0 { parts.append(String(format: "$%.4f", c)) }
        return parts.joined(separator: " · ")
    }

    package static func duration(_ s: Double) -> String {
        s >= 60 ? "\(Int(s) / 60) m \(Int(s) % 60) s" : String(format: "%.1f s", s)
    }

    /// Under a run's last reply: the run's model, steps, tokens, time and cost; each step's figures for the tooltip.
    package static func runStats(_ steps: [ChatTurn], effort: String?) -> (text: String, help: String) {
        let stats = steps.compactMap(\.stats)
        if stats.count == 1, let s = stats.first {
            return (statsLine(s, model: steps.first(where: { $0.stats != nil })?.model, effort: effort, compact: true), statsDetail(s))
        }
        guard !stats.isEmpty else { return ("", "") }
        var parts: [String] = []
        if let m = steps.last(where: { $0.model != nil })?.model { parts.append(m) }
        parts.append("\(stats.count) steps")
        let tokens = stats.compactMap(\.completionTokens).reduce(0, +)
        if tokens > 0 { parts.append("\(tokens) tokens") }
        parts.append(duration(stats.map(\.seconds).reduce(0, +)))
        let cost = stats.compactMap(\.costUSD).reduce(0, +)
        if cost > 0 { parts.append(String(format: "$%.3f", cost)) }
        if let e = effort { parts.append("effort \(effortLabel(e).lowercased())") }
        return (parts.joined(separator: " · "), stats.enumerated().map { "\($0.offset + 1). " + statsDetail($0.element) }.joined(separator: "\n"))
    }

    /// "850", "14.4K", "131K", "1.0M".
    package static func tokens(_ n: Int) -> String {
        if n >= 1_000_000 { return String(format: "%.1fM", Double(n) / 1e6) }
        if n >= 100_000 { return "\(Int((Double(n) / 1000).rounded()))K" }
        if n >= 1_000 { return String(format: "%.1fK", Double(n) / 1000) }
        return "\(n)"
    }

    package static func thinkingDuration(_ s: Double) -> String {
        s < 60 ? "\(max(1, Int(s.rounded()))) s" : "\(Int(s) / 60) min \(Int(s) % 60) s"
    }

    // MARK: A permission

    package static func permissionQuestion(_ request: PermissionRequest) -> String {
        switch request.effect {
        case .read: return "Allow reading outside the project?"
        case .edit: return "Allow this change to \(request.preview.paths.first.map(\.lastPathComponent) ?? "the file")?"
        case .execute: return "Run this command?"
        case .graphEdit: return "Change the workflow?"
        case .run:
            let title = (try? ToolArgs(json: request.call.arguments))?.string("title")
            switch request.call.name {
            case "start_session": return "Start a new session\(title.map { " “\($0)”" } ?? "")?"
            case "hand_off": return "Hand this task off to a new session?"
            default: return "Run the workflow?"
            }
        case .network: return "Read \(request.preview.domain ?? "this web page")?"
        case .orchestrate: return "Run this flow?"
        case .observe: return "Let the agent look at \(request.preview.appName ?? "this app")?"
        case .control: return "Let the agent use the mouse and keyboard in \(request.preview.appName ?? "this app")?"
        case .studio: return "\(request.preview.title)?"
        case .destructive: return "\(request.preview.title)? This can't be undone in the app."
        }
    }

    package static func permissionAlways(_ request: PermissionRequest) -> String? {
        if request.risk != nil { return nil }
        switch request.effect {
        case .edit where request.inProject: return "Allow All Edits in This Chat"
        case .execute:
            guard let cmd = request.preview.command else { return nil }
            let ps = AllowRules.prefixes(of: cmd)
            return ps.isEmpty ? nil : "Always Allow " + ps.map { "“\($0)”" }.joined(separator: ", ")
        case .run: return "Allow Runs in This Chat"
        case .network: return request.preview.domain.map { "Always Allow \($0)" }
        case .observe, .control: return request.preview.appName.map { "Always for \($0)" }
        default: return nil
        }
    }

    // MARK: The agent's status line

    /// When the run began: its first reply (after your last message).
    package static func runStart(_ shown: [ChatTurn]) -> Date? {
        var first: Date?
        for t in shown.reversed() {
            guard t.role == .assistant else { break }
            first = t.date
        }
        return first
    }

    /// What the agent is doing now, and whether that's waiting on you.
    @MainActor package static func activity(_ doc: ChatDocument, shown: [ChatTurn], results: [String: ChatTurn]) -> (String, Bool) {
        if doc.permission != nil { return ("Waiting for your permission", true) }
        if doc.question != nil { return ("Waiting for your answer", true) }
        if doc.plan != nil { return ("Waiting for you to approve the plan", true) }
        for t in shown.reversed() {
            guard t.role == .assistant else { break }
            for c in t.toolCalls.reversed() where results[c.id]?.toolStatus == "running" {
                return (StepSummary.activity(name: c.name, arguments: c.arguments), false)
            }
        }
        if let id = doc.liveTurnID, let t = shown.last, t.id == id {
            if !t.text.isEmpty { return ("Writing", false) }
            if !(t.reasoning ?? "").isEmpty { return ("Thinking", false) }
            if t.toolCalls.isEmpty, let e = doc.engine {
                if let p = e.progress, p < 1, e.state == "loading" { return ("\(e.phase ?? "Loading") \(Int(p * 100))%", false) }
                return (e.phase ?? (e.state == "starting" ? "Waiting for a GPU" : "Starting the model"), false)
            }
        }
        return ("Working", false)
    }

    /// While a reply hasn't started (chats without the status line): what the request waits for, and for how long.
    @MainActor package static func waitingLine(_ doc: ChatDocument, now: Date = Date()) -> String {
        let elapsed = Int(now.timeIntervalSince(doc.requestStarted ?? now))
        let phase = doc.engine.map { e -> String in
            if let p = e.progress, p < 1, e.state == "loading" { return "\(e.phase ?? "Loading") \(Int(p * 100))%" }
            return e.phase ?? (e.state == "starting" ? "Waiting for a GPU" : "Starting the model")
        } ?? "Waiting for the model"
        return elapsed >= 3 ? "\(phase) · \(elapsed / 60):\(String(format: "%02d", elapsed % 60))" : phase
    }

    // MARK: The header's own items

    /// A coding chat's: the folder (or the branch menu and its pull request), the jobs left running, and More.
    @MainActor package static func codingHeader(_ model: ChatsModel, _ doc: ChatDocument) -> [ChatHeaderEntry] {
        guard doc.isCoding else { return [] }
        var out: [ChatHeaderEntry] = []
        if doc.git == nil, let url = doc.projectURL {
            out.append(ChatHeaderEntry(id: "project", title: url.lastPathComponent, symbol: "folder",
                                       help: url.path + " — the agent works in this folder (click to show it in Finder)",
                                       action: { NSWorkspace.shared.activateFileViewerSelecting([url]) }))
        }
        if let git = doc.git {
            let s = git.status
            let ahead = s.upstream != nil ? s.ahead : git.aheadOfBase
            var title = s.branch ?? s.head
            if ahead > 0 { title += " ↑\(ahead)" }
            if s.behind > 0 { title += " ↓\(s.behind)" }
            if !s.files.isEmpty { title += " •\(s.files.count)" }
            var menu: [MGMenuItem] = [
                .button(doc.changesOpen ? "Hide Changes" : "Show Changes", icon: "doc.badge.ellipsis") { model.toggleChanges(doc) },
                .button("Commit…", icon: "checkmark.circle", enabled: !s.files.isEmpty) {
                    doc.changesScope = .uncommitted
                    if !doc.changesOpen { model.toggleChanges(doc) }
                },
                .button("Push", icon: "arrow.up", enabled: s.branch != nil && (s.upstream == nil || s.ahead > 0)) {
                    guard let branch = s.branch else { return }
                    GitFacts.confirmPush(model, branch: branch) { Task { _ = await model.pushBranch(doc) } }
                },
                .divider,
            ]
            if let pr = git.pr {
                menu.append(.button("Open Pull Request #\(pr.number)", icon: "arrow.up.right.square") { model.openPullRequest(doc) })
            } else if git.ghReady && !git.onBase && git.aheadOfBase > 0 {
                menu.append(.button("Create Pull Request…", icon: "arrow.up.right.square") { model.openPRSheet(doc) })
            } else if !git.ghReady && !git.onBase {
                menu.append(.header("Pull requests need gh signed in and an origin remote"))
            }
            if let w = doc.transcript.worktree {
                menu.append(.divider)
                menu.append(.button("Merge into \(w.base)…", icon: "arrow.triangle.merge") { model.mergeWorktree(doc) })
                menu.append(.button("Show Worktree in Finder", icon: "folder") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: w.path)])
                })
                menu.append(.button("Remove Worktree…", icon: "trash") { model.removeWorktree(doc) })
            }
            out.append(ChatHeaderEntry(id: "branch", title: title, symbol: "arrow.triangle.branch",
                                       help: "\(s.branch ?? s.head) · base \(git.base)" + (doc.transcript.worktree != nil ? " · worktree" : ""),
                                       menu: menu, anchor: "header-project"))
            if let pr = git.pr, !(model.sidePanelShown(doc) && doc.sidePanel == .changes) {
                let state = pr.state == "MERGED" ? "Merged" : pr.state == "CLOSED" ? "Closed" : pr.draft ? "Draft"
                    : pr.failed > 0 ? "\(pr.failed) failed" : pr.pending > 0 ? "Checks running" : pr.passed > 0 ? "Checks passed" : "Open"
                out.append(ChatHeaderEntry(id: "pr", title: "#\(pr.number) \(state)", help: pr.title,
                                           action: { if let url = URL(string: pr.url) { NSWorkspace.shared.open(url) } }))
            }
        }
        if !doc.runningJobs.isEmpty {
            var menu: [MGMenuItem] = [.header("Running in the background")]
            for id in doc.runningJobs {
                let command = doc.jobs.job(id)?.command ?? ""
                menu.append(.button("\(id) — \(command.prefix(40))", icon: "stop.circle") { doc.jobs.job(id)?.stop() })
            }
            menu.append(.divider)
            menu.append(.button("Stop All") { doc.jobs.stopAll() })
            out.append(ChatHeaderEntry(id: "jobs", title: "\(doc.runningJobs.count) running", symbol: "terminal",
                                       help: "Commands the agent left running (click one to stop it)", menu: menu))
        }
        let task = doc.transcript.turns.contains { $0.role == .user && $0.sessionEvent == nil && $0.flowEvent == nil && $0.summary != true }
        var more: [MGMenuItem] = [
            .button(doc.isStreaming ? "Move Task to New Session" : "Continue Task in New Session", icon: "arrow.up.forward.square",
                    enabled: task) { model.moveTaskToNewSession(doc) },
        ]
        let saved = FlowStore.list(root: doc.projectURL)
        more.append(.menu("Run Flow", icon: "square.stack.3d.up") {
            if saved.isEmpty { MGMenuItem.header("No saved flows (.aistudio/flows)") }
            for f in saved { MGMenuItem.button(f.name) { model.runSavedFlow(f, in: doc) } }
        })
        if let url = doc.projectURL {
            more.append(.button("Show Project in Finder", icon: "folder") { NSWorkspace.shared.activateFileViewerSelecting([url]) })
        }
        out.append(ChatHeaderEntry(id: "more", title: "More", symbol: "ellipsis.circle",
                                   help: "More: carry the task on in its own session, run a flow, show the project", menu: more))
        return out
    }

    /// A prompt chat's: the character, the model, the fine-tune, the LoRAs, the shape, the video speed, when to ask.
    @MainActor package static func promptHeader(_ model: ChatsModel, _ doc: ChatDocument) -> [ChatHeaderEntry] {
        guard doc.isPrompt else { return [] }
        var out: [ChatHeaderEntry] = []
        let characters = model.host.promptsModel.savedCharacters()
        let character = doc.transcript.promptCharacterID.flatMap { id in characters.first { $0.id == id } }
        var people: [MGMenuItem] = [.button("No Character", checked: character == nil) { doc.transcript.promptCharacterID = nil; model.saveChat(doc) }]
        if !characters.isEmpty { people.append(.divider) }
        for c in characters {
            people.append(.button(c.name, checked: c.id == character?.id) { doc.transcript.promptCharacterID = c.id; model.saveChat(doc) })
        }
        out.append(ChatHeaderEntry(id: "character", title: character?.name ?? "No character", symbol: "person.crop.circle",
                                   help: "A saved character every draft draws, with their face reference and LoRAs", menu: people,
                                   anchor: "prompt-chat-character"))
        let fixed = doc.promptFixedModel
        var models: [MGMenuItem] = [.button("Agent Picks", checked: fixed == nil) { doc.transcript.promptModel = nil; model.saveChat(doc) },
                                    .header("Pictures")]
        for m in PromptModel.allCases where !m.isVideo && PromptPreview.nodeType(m) != nil {
            models.append(.button(m.title, checked: m == fixed) { doc.transcript.promptModel = m.rawValue; model.saveChat(doc) })
        }
        models.append(.header("Video"))
        for m in PromptModel.allCases where m.isVideo {
            models.append(.button(m.title, checked: m == fixed) { doc.transcript.promptModel = m.rawValue; model.saveChat(doc) })
        }
        out.append(ChatHeaderEntry(id: "model", title: fixed?.title ?? "Agent picks the model", symbol: "cube",
                                   help: "The model every draft uses (a video model's first frame may still be drafted on a picture model)",
                                   menu: models, anchor: "prompt-chat-model"))
        let aspect = doc.promptAspect
        var shapes: [MGMenuItem] = [.button("Agent Picks", checked: aspect == nil) { doc.transcript.promptAspect = nil; model.saveChat(doc) }]
        for a in PromptPreview.Aspect.allCases {
            shapes.append(.button(a.title, checked: a == aspect) { doc.transcript.promptAspect = a.rawValue; model.saveChat(doc) })
        }
        out.append(ChatHeaderEntry(id: "aspect", title: aspect?.title ?? "Any shape", symbol: "aspectratio", help: "The shape of every draft",
                                   menu: shapes))
        if fixed == nil || (fixed.map { PromptPreview.fastVideoModels.contains($0) } ?? false) {
            let speed = doc.promptVideoSpeed
            var speeds: [MGMenuItem] = [.button("Agent Picks", checked: speed == nil) { doc.transcript.promptVideoSpeed = nil; model.saveChat(doc) }]
            for s in ClipSpeed.allCases where s != .fastest || fixed == nil || fixed == .minimaxVideo {
                speeds.append(.button(s == .fastest && fixed == nil ? "Fastest (MiniMax H3)" : s.title, checked: s == speed) {
                    doc.transcript.promptVideoSpeed = s.rawValue
                    model.saveChat(doc)
                })
            }
            out.append(ChatHeaderEntry(id: "speed", title: speed.map { "\($0.title) video" } ?? "Any video speed", symbol: "hare",
                                       help: "The speed of every video draft", menu: speeds, anchor: "prompt-chat-speed"))
        }
        let askOver = (AppDefaults.shared.object(forKey: ChatsModel.promptAskOverKey) as? Double) ?? ChatsModel.promptAskOverDefault
        var asks: [MGMenuItem] = []
        for usd in ChatsModel.promptAskOverChoices {
            asks.append(.button(askTitle(usd), checked: usd == askOver) {
                AppDefaults.shared.set(usd, forKey: ChatsModel.promptAskOverKey)
            })
        }
        out.append(ChatHeaderEntry(id: "ask", title: askTitle(askOver), symbol: "dollarsign.circle",
                                   help: "Drafts estimated under this run without a cost card; dearer ones (clips, cold starts) still ask",
                                   menu: asks, anchor: "prompt-chat-ask"))
        if let key = doc.modelKey, let m = model.llm.model(key), m.vision != true {
            out.append(ChatHeaderEntry(id: "blind", title: "Can't see its drafts", symbol: "eye.slash",
                                       help: "This language model has no vision: it can't look at the drafts to judge them. Pick a vision model."))
        }
        return out
    }

    // MARK: The composer

    /// The skills for a "/" draft, or the project files for an "@word" being typed at the end (coding chats).
    @MainActor package static func suggestions(_ model: ChatsModel, _ doc: ChatDocument) -> [ComposerSuggestion] {
        guard let kind = doc.agentKind, doc.question == nil else { return [] }
        if doc.draft.hasPrefix("/") {
            return ComposerSuggestions.slash(doc.draft, skills: model.loadSkills(root: doc.projectURL, agent: kind),
                                             commands: model.commands(for: doc).map { (name: $0.name, detail: $0.detail) })
        }
        if doc.isCoding, let q = ComposerSuggestions.mentionQuery(doc.draft), let index = doc.fileIndex {
            return index.matches(q).map { ComposerSuggestion(file: $0, draft: ComposerSuggestions.accept(mention: $0, in: doc.draft)) }
        }
        return []
    }

    @MainActor package static func placeholder(_ doc: ChatDocument) -> String {
        if doc.question != nil { return "Answer the question above, or type your own answer…" }
        if doc.isGraphHelper { return "Ask the helper to build, change or fix this workflow…" }
        // The 3D object's chat is a narrow column beside the viewer: a prompt that fits it uncut.
        if doc.agentKind == .object { return "Ask about this object…" }
        if doc.isCoding {
            let name = doc.transcript.worktree.map { ($0.repo as NSString).lastPathComponent } ?? doc.projectURL?.lastPathComponent ?? "the project"
            return "Ask the agent to change something in \(name)…  (/ for skills, @ for files)"
        }
        return "Message \(doc.transcript.modelID ?? "the model")…  (⇧↩ for a new line)"
    }

    /// The last message of yours ↑ in an empty field brings back.
    @MainActor package static func lastMessage(_ doc: ChatDocument) -> String? {
        doc.transcript.turns.last(where: {
            $0.role == .user && $0.summary != true && $0.sessionEvent == nil && $0.flowEvent == nil && !$0.text.isEmpty
        })?.text
    }

    /// The cold model's hint under the field, and its tooltip.
    @MainActor package static func coldHint(_ model: ChatsModel, _ doc: ChatDocument) -> (String, String)? {
        guard !doc.isStreaming, let key = doc.modelKey, let st = model.llm.status(key), st.state == "cold" else { return nil }
        let typical = st.coldStart?.typicalSeconds
        let text = "GPU off: your message starts it" + (typical.map { " (usually ~\(ColdStartRecord.duration($0 >= 60 ? ($0 / 60).rounded() * 60 : $0)))" }
                                                       ?? " (a few minutes for big models)")
        return (text, "The model shuts its GPU down a few minutes after the last message, so nothing is billed while idle. "
                + "Start it now from the model menu to have it ready.")
    }

    /// Dictation: whether it listens to this chat now, and why it couldn't start.
    @MainActor package static func dictating(_ doc: ChatDocument) -> Bool { ChatDictation.shared.isOn(doc) }
    @MainActor package static func dictationProblem(_ doc: ChatDocument) -> String? { ChatDictation.shared.problem(in: doc) }
    @MainActor package static func toggleDictation(_ doc: ChatDocument) { ChatDictation.shared.toggle(doc) }
    @MainActor package static func todoListIsCurrent(_ doc: ChatDocument) -> Bool { doc.transcript.todoListIsCurrent }

    /// The viewer's buttons for the file in front: Make 3D on a picture, Open as 3D Object on a GLB (not one from a 3D
    /// object), Upscale to 4K (Fast, Quality) where 4K would make it bigger, Go to Source; and an upscale's status line.
    @MainActor package static func viewerActions(_ model: ChatsModel, _ item: ChatViewerItem)
        -> (status: String, buttons: [(title: String, symbol: String, help: String, anchor: String, action: @MainActor () -> Void)]) {
        guard item.urls.indices.contains(item.index) else { return ("", []) }
        let url = item.urls[item.index]
        let title = item.titles.flatMap { $0.indices.contains(item.index) ? $0[item.index] : nil }
        guard let host = model.host as (any ChatsHost)? else { return ("", []) }
        var out: [(title: String, symbol: String, help: String, anchor: String, action: @MainActor () -> Void)] = []
        let fromObject: Bool = { if case .object3d = item.source { return true }; return false }()
        if PreviewKind.of(url) == .image {
            out.append(("Make 3D", "cube", "Make a 3D model of this picture: a new 3D object with it as the concept (a cost sheet asks first when it's over your Ask-over line)",
                        "viewer-make-3d", { [weak model] in model?.chatViewer = nil; host.makeObject3D(fromPicture: url, title: title) }))
        } else if url.pathExtension.lowercased() == "glb", !fromObject {
            out.append(("Open as 3D Object", "cube.transparent", "Open this model as a new 3D object, to adjust it, pin problems or ask its agent",
                        "viewer-open-3d-object", { [weak model] in model?.chatViewer = nil; host.openModelAsObject3D(url, title: title) }))
        }
        if host.upscaling[url] == nil, host.canUpscale(url) {
            out.append(("Upscale to 4K, Fast", "arrow.up.left.and.arrow.down.right", "Upscale this to 4K with SeedVR2 3B on the cloud GPU; a cost sheet asks first",
                        "viewer-upscale", { host.upscale(url, fast: true, source: item.source) }))
            out.append(("Upscale to 4K, Quality", "arrow.up.left.and.arrow.down.right", "Upscale this to 4K with SeedVR2 7B on the cloud GPU; a cost sheet asks first",
                        "", { host.upscale(url, fast: false, source: item.source) }))
        }
        if let source = item.source {
            out.append(("Go to Source", "arrow.up.forward.square", sourceHelp(source), "viewer-go-to-source",
                        { [weak model] in model?.chatViewer = nil; host.openRecent(source) }))
        }
        return (host.upscaling[url] ?? "", out)
    }

    /// Go to Source's help in the viewer: where the file was made.
    package static func sourceHelp(_ source: WelcomeRecents.Open) -> String {
        switch source {
        case .chat: "Open the chat it was made in"
        case .movie: "Open the movie it was made for"
        case .object3d: "Open the 3D object it was made for"
        case .workflowFile, .workflowOutput: "Open the workflow that made it"
        }
    }

    /// A prompt chat's ask-over setting as its menu says it.
    package static func askTitle(_ usd: Double) -> String {
        usd <= 0 ? "Always ask" : "Ask over \(CostEstimate.format(usd))"
    }

    /// A card as data: its title, symbol, text, whether it failed, and its buttons.
    package struct Card {
        package var title: String
        package var symbol: String
        package var text: String
        package var failed: Bool
        package var buttons: [(title: String, prominent: Bool, action: @MainActor () -> Void)]
    }

    /// A `flow` call once its run exists: the run's name, agents, phase and error, Open, Stop, Resume, Save Flow…,
    /// Remove Worktrees.
    @MainActor package static func flowCard(_ model: ChatsModel, _ doc: ChatDocument, _ call: ToolCall, _ result: ChatTurn?) -> Card? {
        guard doc.toolStatus(result) != "running", let id = doc.flowRunID(for: call, result: result), let run = model.flowController(id) else { return nil }
        let r = run.run
        let done = r.agents.filter { $0.status == .done || $0.status == .cached }.count
        var text = "\(done)/\(r.agents.count) agents"
        if let p = r.currentPhase, r.status == .running { text += " · \(p)" }
        if let e = r.error, r.status == .failed { text += "\n\n" + e }
        var buttons: [(title: String, prominent: Bool, action: @MainActor () -> Void)] = [
            ("Open", false, { [weak model] in model?.openFlowPanel(r.id, in: doc) }),
        ]
        if r.status == .running && !run.readOnly { buttons.append(("Stop", false, { run.stop() })) }
        if r.isFinished {
            buttons.append(("Resume", false, { [weak model] in model?.resumeFlow(r, in: doc) }))
            buttons.append(("Save Flow…", false, { [weak model] in
                guard let model else { return }
                var actions: [AlertAction] = []
                if doc.projectURL != nil { actions.append(AlertAction(label: "In the Project") { model.saveFlow(r, personal: false, chat: doc) }) }
                actions.append(AlertAction(label: "Personal") { model.saveFlow(r, personal: true, chat: doc) })
                actions.append(.cancel())
                model.host.alerts.alert("Save “\(r.meta.name)” as a flow?",
                                        message: "Project flows live in .aistudio/flows and go with the repository; personal ones are for all projects.",
                                        actions: actions)
            }))
            if !r.branches.isEmpty { buttons.append(("Remove Worktrees", false, { [weak model] in model?.removeFlowWorktrees(r, chat: doc) })) }
        }
        let symbol = r.status == .failed ? "xmark.octagon" : r.status == .running ? "arrow.triangle.2.circlepath" : "checkmark.circle"
        return Card(title: r.meta.name, symbol: symbol, text: text, failed: r.status == .failed, buttons: buttons)
    }

    /// A `propose_session` call: the session it proposes, and Start Session and Dismiss (or Open once started).
    @MainActor package static func proposalCard(_ model: ChatsModel, _ doc: ChatDocument, _ call: ToolCall, _ result: ChatTurn?) -> Card? {
        let spec: SessionSpec
        if let p = doc.proposals[call.id] {
            spec = p.spec
        } else {
            guard let a = try? ToolArgs(json: call.arguments), let title = a.string("title"), let prompt = a.string("prompt") else { return nil }
            let context = a.string("context").flatMap(SessionSpec.Context.init(rawValue:)) ?? .fresh
            spec = SessionSpec(title: title, prompt: prompt, context: context, worktree: a.raw["worktree"] == nil ? true : a.bool("worktree"))
        }
        var buttons: [(title: String, prominent: Bool, action: @MainActor () -> Void)] = []
        if let decision = doc.proposalDecisions[call.id] {
            if let id = decision { buttons.append(("Open", false, { [weak model] in model?.openChat(id) })) }
        } else if result != nil {
            buttons.append(("Start Session", true, { [weak model] in
                Task { @MainActor in
                    guard let model else { return }
                    do {
                        let info = try await model.startChild(spec, parent: doc)
                        doc.proposalDecisions[call.id] = .some(info.id)
                    } catch {
                        doc.attachNote = error.localizedDescription
                    }
                }
            }))
            buttons.append(("Dismiss", false, { doc.proposalDecisions[call.id] = .some(nil) }))
        }
        let state = doc.proposalDecisions[call.id].map { $0 == nil ? " · Dismissed" : " · Started" } ?? ""
        return Card(title: "New session: \(spec.title)" + state, symbol: "plus.rectangle.on.rectangle", text: spec.prompt, failed: false, buttons: buttons)
    }

    /// The card for a macOS permission the `ui_*` tools lack: its words, and Open System Settings, Check Again, Close.
    @MainActor package static func uiAccessCard(_ doc: ChatDocument, _ kind: UIAccessKind)
        -> (title: String, lines: [String], buttons: [(title: String, prominent: Bool, anchor: String, action: @MainActor () -> Void)]) {
        let lines = [kind == .accessibility ? "Accessibility lets the agent read and click other apps' windows."
                     : "Screen Recording lets the agent take screenshots and recordings of a window.",
                     "After turning it on, macOS may ask you to quit and reopen AIStudio."]
        return ("Let AIStudio see and use apps", lines, [
            ("Open System Settings", true, "ui-access-open", {
                UIDriver.requestAccess(accessibility: kind == .accessibility, screenRecording: kind == .screenRecording)
                let pane = kind == .accessibility ? "Privacy_Accessibility" : "Privacy_ScreenCapture"
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?" + pane) { NSWorkspace.shared.open(url) }
            }),
            ("Check Again", false, "ui-access-check", {
                let access = UIDriver(filesFolder: FileManager.default.temporaryDirectory).access()
                if kind == .accessibility ? access.accessibility : access.screenRecording { doc.uiAccessNeeded = nil }
            }),
            ("Close", false, "ui-access-close", { doc.uiAccessNeeded = nil }),
        ])
    }
}
