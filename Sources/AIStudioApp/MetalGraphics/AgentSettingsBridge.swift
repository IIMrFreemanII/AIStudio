import Agent
import AIStudioLibrary
import AppKit
import ChatKit
import Foundation
import MetalGraphicsLib
import MGChat
import NodesRemote
import Observation

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// Keeps `AgentSettingsModel` (Settings ▸ Coding Agent) in step with the coding agent's settings, on main, and applies
/// the tab's edits back (docs/metalgraphics-migration-plan.md, phase 5.11). The truth stays where it was: `AppDefaults`
/// for what the SwiftUI tab kept in `@AppStorage`, `ChatsModel` for memory, MCP, hooks, skills and the schedules,
/// `ToolCallLog` and `HookLog` for what ran. While the tab is open, the MCP servers' status and the hooks' runs are read
/// once a second.
@MainActor
package final class AgentSettingsBridge {
    package static var current: AgentSettingsBridge?

    private weak var app: AppModel?
    let store: AgentSettingsStore
    private var settings: AgentSettingsModel { self.store.model }
    private var watcher: ModelWatcher?
    private var tabWatcher: ModelWatcher?
    /// The Settings window is open (its tree, or SwiftUI's host, says so), on whichever tab.
    private var settingsOpen = false
    private var memoryWatcher: ModelWatcher?
    private var defaultsObserver: (any NSObjectProtocol)?
    private var mirroring = false
    private var pending = false
    private var poll: Timer?
    private var hookCounter = -1
    private var mcpStatus: [String: MCPHub.Status] = [:]
    /// The tool-call log, read when Tool Use opens.
    private var records: [ToolCallRecord] = []
    private var errorsByTool: [String: [String]] = [:]
    /// The Studio memory being edited: its entries and its text as typed.
    private var memoryEntries: [MemoryEntry] = []
    private var memoryDescription = ""
    private var memoryBody = ""
    private var reported: [String: String] = [:]
    private var writingMemory = false
    /// The tab is on screen.
    package private(set) var open = false

    package init(model: AppModel, store: AgentSettingsStore = .shared) {
        self.app = model
        self.store = store
        store.setActions { [weak self] action in self?.perform(action) }
        store.memoryActions.setActions { [weak self] action in self?.memoryAction(action) }
        store.memory.chat = "studio"
        let watcher = ModelWatcher { [weak self] in self?.apply() }
        store.model.__observers(named: "*").add(watcher, token: 0)
        self.watcher = watcher
        let memoryWatcher = ModelWatcher { [weak self] in self?.memoryChanged() }
        store.memory.__observers(named: "*").add(memoryWatcher, token: 0)
        self.memoryWatcher = memoryWatcher
        self.defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: AppDefaults.shared, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.scheduleMirror() } }
        self.mirrorChats()
        self.mirrorDefaults()
        self.mirrorChatSettings()
        // The tab is on screen while the Settings window is open on it.
        let window = SettingsWindowStore.shared
        window.setActions { [weak self] action in
            self?.settingsOpen = action == .opened
            self?.followTab()
        }
        let tabWatcher = ModelWatcher { [weak self] in self?.followTab() }
        window.model.__observers(named: "*").add(tabWatcher, token: 0)
        self.tabWatcher = tabWatcher
    }

    /// Opens or closes the tab as the Settings window and its tab bar show it.
    private func followTab() {
        let shown = self.settingsOpen && SettingsWindowStore.shared.model.tab == SettingsTab.agent.rawValue
        if shown && !self.open { self.windowOpened() } else if !shown && self.open { self.windowClosed() }
    }

    private var chats: ChatsModel? { self.app?.chatsModel }

    /// The bridge, made the first time the Settings window or automation needs it.
    @discardableResult
    package static func ensure(model: AppModel) -> AgentSettingsBridge {
        if let current = Self.current { return current }
        let bridge = AgentSettingsBridge(model: model)
        Self.current = bridge
        return bridge
    }

    private func write(_ body: () -> Void) {
        self.mirroring = true
        body()
        self.mirroring = false
    }

    private func scheduleMirror() {
        guard !self.pending else { return }
        self.pending = true
        DispatchQueue.main.async {
            self.pending = false
            self.mirrorDefaults()
        }
    }

    // MARK: The tab on screen

    /// The tab appeared: what may have changed while it was away, and the once-a-second reads.
    package func windowOpened() {
        self.open = true
        self.mirrorChatSettings()
        self.mirrorProject()
        self.refreshStatus()
        Task { await self.countToolCalls() }
        self.poll?.invalidate()
        self.poll = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshStatus() }
        }
    }

    package func windowClosed() {
        self.open = false
        self.poll?.invalidate()
        self.poll = nil
    }

    // MARK: Into the model

    /// What `@AppStorage` held in the SwiftUI tab.
    private func mirrorDefaults() {
        let d = AppDefaults.shared
        self.write {
            put(self.settings, \.autoModeRules, d.string(forKey: "autoModeRules") ?? "")
            put(self.settings, \.branchPrefix, d.string(forKey: "worktreeBranchPrefix") ?? "aistudio/")
            put(self.settings, \.gitCoAuthor, d.object(forKey: "gitCoAuthor") as? Bool ?? true)
            put(self.settings, \.codeGraph, d.object(forKey: "codeGraph") as? Bool ?? true)
            put(self.settings, \.sandboxCommands, d.object(forKey: CommandSandbox.defaultsKey) as? Bool ?? true)
            put(self.settings, \.flowConcurrency, d.object(forKey: "flowConcurrency") as? Int ?? 0)
            put(self.settings, \.flowMaxAgents, d.object(forKey: "flowMaxAgents") as? Int ?? 30)
            put(self.settings, \.notifySessions, d.object(forKey: "notifySessions") as? Bool ?? true)
        }
    }

    /// What `ChatsModel` holds as settings (read when the tab opens: the SwiftUI tab kept its own copies too, and in an
    /// automated run the model doesn't save them).
    private func mirrorChatSettings() {
        guard let chats else { return }
        let graphify = ProjectGraphs.findBinary() ?? ""
        let skills = SkillStore.load(root: nil)
        let off = chats.disabledSkills
        self.write {
            put(self.settings, \.searchKeySaved, chats.searchAPIKey != nil)
            put(self.settings, \.memoryOn, chats.memoryEnabled)
            put(self.settings, \.mcpEnabled, chats.mcpEnabled)
            put(self.settings, \.hooksEnabled, chats.hooksEnabled)
            put(self.settings, \.graphifyPath, graphify)
            put(self.settings, \.canInstallGraphify, CodeGraphInstall.uvPath != nil)
            put(self.settings, \.skills, skills.map { s in
                AgentSettingsRow(id: s.name, title: s.name + Self.agentsCaption(s), detail: s.description, on: !off.contains(s.name))
            })
        }
    }

    /// The schedules and the chat in front (whose project's MCP servers and hooks show), again on their next change.
    private func mirrorChats() {
        guard let chats else { return }
        let (schedules, front) = withObservationTracking {
            (chats.schedules, chats.activeChat?.projectURL)
        } onChange: { [weak self] in
            Task { @MainActor in self?.mirrorChats() }
        }
        _ = front
        self.write {
            put(self.settings, \.schedules, schedules.map { s in
                let title = chats.scheduleChatTitle(s.chatID)
                let head = title.map { $0.isEmpty ? "" : $0 + " · " } ?? ""
                let tail = title == nil ? " · chat deleted" : s.enabled ? " · " + ChatSheetsBridge.next(s.nextRun) : " · off"
                return AgentSettingsRow(id: s.id.uuidString, title: s.prompt.replacingOccurrences(of: "\n", with: " "),
                                        detail: head + s.repeatText + tail, tone: title == nil ? "warning" : "",
                                        on: s.enabled, disabled: title == nil)
            })
        }
        self.mirrorProject()
    }

    /// The front coding chat's project, if any.
    private var projectRoot: URL? {
        guard let doc = self.chats?.activeChat, doc.isCoding else { return nil }
        return doc.projectURL
    }

    /// The MCP servers and hooks, the app's and the front project's, with the servers' status.
    private func mirrorProject() {
        guard let chats else { return }
        let off = chats.mcpDisabled
        let app = MCPConfig.load(MCPConfig.appFile, scope: .app)
        let root = self.projectRoot
        let project = root.map { MCPConfig.load(MCPConfig.projectFile($0), scope: .project) }
        let trusted = root.map { chats.mcpTrust.isTrusted($0) } ?? true
        func row(_ s: MCPServerConfig, trusted: Bool) -> AgentSettingsRow {
            let scope = s.scope == .app ? "App" : "Project"
            let (text, tone): (String, String) = {
                if !trusted { return ("Not trusted", "warning") }
                switch self.mcpStatus[s.key] {
                case .connected(let n)?: return ("Connected · \(n) \(n == 1 ? "tool" : "tools")", "success")
                case .failed(let why)?: return (why, "destructive")
                case .starting?: return ("Starting…", "warning")
                case nil: return ("Not started", "")
                }
            }()
            return AgentSettingsRow(id: s.key, title: s.name, detail: scope + " · " + text, tone: tone,
                                    on: !off.contains(s.name), disabled: !trusted)
        }
        func errors(_ e: [String: String], _ file: String) -> [String] {
            e.keys.sorted().map { name in "\(file): \(name == "(file)" ? "" : name + ": ")\(e[name] ?? "")" }
        }
        let hookApp = HookSet.load(root: nil, includeProject: false)
        let hookFiles = root.map { r in HookSet.projectFiles(r).map { ($0, HookSet.parse($0)) } } ?? []
        let projectHooks = hookFiles.flatMap { $0.1.hooks }
        let hooksTrusted = root.map { chats.hookTrust.isTrusted($0) } ?? true
        func hook(_ h: HookCommand, trusted: Bool) -> AgentSettingsRow {
            AgentSettingsRow(id: h.command, title: "\(h.event.rawValue) · \(h.matcher.isEmpty ? "*" : h.matcher) → \(h.command)",
                             detail: h.source.lastPathComponent + (trusted ? "" : " · Not trusted"), tone: trusted ? "" : "warning",
                             disabled: !trusted)
        }
        let hookErrors = errors(hookApp.errors, "settings.json")
            + hookFiles.compactMap { f, r in r.error.map { "\(HookSet.label(f)): \($0)" } }
        self.write {
            put(self.settings, \.mcpServers, app.servers.map { row($0, trusted: true) })
            put(self.settings, \.mcpProject, root?.lastPathComponent ?? "")
            put(self.settings, \.mcpProjectServers, project?.servers.map { row($0, trusted: trusted) } ?? [])
            put(self.settings, \.mcpProjectTrusted, trusted)
            put(self.settings, \.mcpErrors, errors(app.errors, "mcp.json") + errors(project?.errors ?? [:], ".mcp.json"))
            put(self.settings, \.hooks, hookApp.hooks.map { hook($0, trusted: true) })
            put(self.settings, \.hooksProject, root?.lastPathComponent ?? "")
            put(self.settings, \.projectHooks, projectHooks.map { hook($0, trusted: hooksTrusted) })
            put(self.settings, \.hooksProjectTrusted, hooksTrusted)
            put(self.settings, \.hookErrors, hookErrors)
        }
    }

    /// The servers' status and the hooks' runs, while the tab is open.
    private func refreshStatus() {
        let counter = HookLog.shared.counter
        if counter != self.hookCounter {
            self.hookCounter = counter
            let f = DateFormatter()
            f.timeStyle = .short
            self.write {
                put(self.settings, \.hookRuns, HookLog.shared.entries.prefix(20).map { e in
                    let command = e.command.count > 60 ? String(e.command.prefix(60)) + "…" : e.command
                    let result = e.timedOut ? "timed out" : "exit \(e.exitCode)"
                    return AgentSettingsRow(id: e.id.uuidString, title: "\(f.string(from: e.date)) \(e.event.rawValue) \(command)",
                                            detail: result + String(format: " · %.1f s", e.seconds) + (e.stderr.isEmpty ? "" : " · " + e.stderr),
                                            tone: e.timedOut || e.exitCode != 0 ? "warning" : "success")
                })
            }
        }
        guard let chats else { return }
        Task {
            let status = await chats.mcpHub.status
            guard status != self.mcpStatus else { return }
            self.mcpStatus = status
            self.mirrorProject()
        }
    }

    private func countToolCalls() async {
        let n = await ToolCallLog.shared.records().count
        self.write { put(self.settings, \.toolCallCount, n) }
    }

    /// " (Studio, 3D)" for a skill that isn't coding-only, else "".
    static func agentsCaption(_ s: Skill) -> String {
        guard s.agents != [.coding] else { return "" }
        let names = AgentKind.allCases.filter { s.agents.contains($0) }.map { k -> String in
            switch k { case .coding: "Coding"; case .studio: "Studio"; case .object: "3D"; case .prompt: "Prompts" }
        }
        return " (\(names.joined(separator: ", ")))"
    }

    // MARK: Out of the model: the tab's edits

    private func apply() {
        guard !self.mirroring, let chats else { return }
        let d = AppDefaults.shared
        let s = self.settings
        func set(_ value: Any, _ key: String) {
            if (d.object(forKey: key) as? NSObject) != (value as? NSObject) { d.set(value, forKey: key) }
        }
        set(s.autoModeRules, "autoModeRules")
        set(s.branchPrefix, "worktreeBranchPrefix")
        set(s.gitCoAuthor, "gitCoAuthor")
        set(s.codeGraph, "codeGraph")
        set(s.sandboxCommands, CommandSandbox.defaultsKey)
        set(s.flowConcurrency, "flowConcurrency")
        set(min(max(s.flowMaxAgents, 5), 100), "flowMaxAgents")
        set(s.notifySessions, "notifySessions")
        // ChatsModel's own (it saves nothing in an automated run; the tab keeps what was chosen, as the SwiftUI one did).
        if chats.memoryEnabled != s.memoryOn { chats.memoryEnabled = s.memoryOn }
        if chats.mcpEnabled != s.mcpEnabled { chats.mcpEnabled = s.mcpEnabled }
        if chats.hooksEnabled != s.hooksEnabled { chats.hooksEnabled = s.hooksEnabled }
    }

    // MARK: Actions: the buttons

    package func perform(_ action: AgentSettingsAction) {
        guard let chats else { return }
        let s = self.settings
        switch action {
        case .saveSearchKey:
            let key = s.searchKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else { return }
            chats.setSearchAPIKey(key)
            self.write {
                put(s, \.searchKeyDraft, "")
                put(s, \.searchKeySaved, chats.searchAPIKey != nil)
            }
        case .removeSearchKey:
            chats.setSearchAPIKey("")
            self.write { put(s, \.searchKeySaved, chats.searchAPIKey != nil) }
        case .installGraphify:
            chats.host.alerts.alert("Install graphify?", message: "Runs “uv tool install graphifyy”, which downloads graphify from PyPI into ~/.local.",
                                    actions: [
                AlertAction(label: "Install") { [weak self] in self?.installGraphify() },
                .cancel(),
            ])
        case .studioMemory:
            self.reported = [:]
            self.reloadMemory(select: nil)
            let store = MemoryStore.studio()
            self.writeMemory {
                put(self.store.memory, \.memoryScope, store.scope.prefix(1).uppercased() + store.scope.dropFirst() + ".")
                put(self.store.memory, \.memoryConfirm, false)
                put(self.store.memory, \.memoryShown, true)
            }
        case .toolUse:
            put(s, \.toolUseShown, true)
            Task { await self.loadToolUse() }
        case .toolUseClose:
            put(s, \.toolUseShown, false)
            put(s, \.toolUseConfirmClear, false)
            Task { await self.countToolCalls() }
        case .toolUseReveal:
            guard !ServerConnection.isAutomatedRun else { return }
            NSWorkspace.shared.activateFileViewerSelecting([ToolCallLog.shared.fileURL])
        case .toolUseClear: put(s, \.toolUseConfirmClear, true)
        case .toolUseClearCancel: put(s, \.toolUseConfirmClear, false)
        case .toolUseClearConfirm:
            put(s, \.toolUseConfirmClear, false)
            // The log is this Mac's, not a session's: an automated run never clears it.
            guard !ServerConnection.isAutomatedRun else { return }
            Task {
                await ToolCallLog.shared.clear()
                self.records = []
                self.fillToolUse()
                await self.countToolCalls()
            }
        case .toolUseSelect(let tool): put(s, \.toolUseSelected, tool)
        case .toolUseAgent(let agent):
            put(s, \.toolUseAgent, agent)
            self.fillToolUse()
        case .toolUseModel(let model):
            put(s, \.toolUseModel, model)
            self.fillToolUse()
        case .openMCPFile:
            guard !ServerConnection.isAutomatedRun else { return }
            chats.openMCPFile(MCPConfig.appFile)
        case .trustMCPProject:
            // Trusting lets a project's servers run programs: never in an automated run.
            guard let root = self.projectRoot, !ServerConnection.isAutomatedRun else { return }
            chats.mcpTrust.trust(root)
            self.mirrorProject()
        case .reconnectMCP(let key):
            guard !ServerConnection.isAutomatedRun else { return }
            Task { await chats.mcpHub.reconnect(key) }
        case .setMCPServer(let key, let on):
            let name = (s.mcpServers + s.mcpProjectServers).first { $0.id == key }?.title ?? key
            var off = chats.mcpDisabled
            if on { off.remove(name) } else { off.insert(name) }
            chats.mcpDisabled = off
            self.write {
                put(s, \.mcpServers, s.mcpServers.map { var r = $0; if r.id == key { r.on = on }; return r })
                put(s, \.mcpProjectServers, s.mcpProjectServers.map { var r = $0; if r.id == key { r.on = on }; return r })
            }
        case .openHooksFile:
            guard !ServerConnection.isAutomatedRun else { return }
            chats.openHooksFile()
        case .trustHooksProject:
            guard let root = self.projectRoot, !ServerConnection.isAutomatedRun else { return }
            chats.hookTrust.trust(root)
            self.mirrorProject()
        case .setSkill(let name, let on):
            var off = chats.disabledSkills
            if on { off.remove(name) } else { off.insert(name) }
            chats.disabledSkills = off
            self.write { put(s, \.skills, s.skills.map { var r = $0; if r.id == name { r.on = on }; return r }) }
        case .showSkillsFolder:
            guard !ServerConnection.isAutomatedRun else { return }
            chats.showPersonalSkillsFolder()
        case .newSkill:
            guard !ServerConnection.isAutomatedRun else { return }
            chats.newPersonalSkill()
            self.mirrorChatSettings()
        case .setSchedule(let id, let on):
            guard var sc = chats.schedules.first(where: { $0.id.uuidString == id }) else { return }
            sc.enabled = on
            if on, sc.nextRun < Date() { sc.nextRun = ChatSchedule.next(after: Date(), sc.repeats) }
            chats.updateSchedule(sc)
        case .deleteSchedule(let id):
            guard let uuid = UUID(uuidString: id) else { return }
            chats.removeSchedule(uuid)
        }
    }

    private func installGraphify() {
        guard !ServerConnection.isAutomatedRun else { return }
        self.write {
            put(self.settings, \.installingGraphify, true)
            put(self.settings, \.installError, "")
        }
        Task {
            let error = await CodeGraphInstall.install()
            self.write {
                put(self.settings, \.installError, error ?? "")
                put(self.settings, \.installingGraphify, false)
                put(self.settings, \.graphifyPath, ProjectGraphs.findBinary() ?? "")
            }
        }
    }

    // MARK: Tool Use

    private func loadToolUse() async {
        self.records = await ToolCallLog.shared.records()
        self.fillToolUse()
        self.write { put(self.settings, \.toolCallCount, self.records.count) }
    }

    private func fillToolUse() {
        let s = self.settings
        let stats = ToolCallStats.summarize(self.records, model: s.toolUseModel.isEmpty ? nil : s.toolUseModel,
                                            agent: s.toolUseAgent.isEmpty ? nil : s.toolUseAgent)
        put(s, \.toolUseAgents, Array(Set(self.records.map(\.agent))).sorted())
        put(s, \.toolUseModels, Array(Set(self.records.map(\.model))).sorted())
        put(s, \.toolUseRows, stats.map { t in
            var r = ToolUseRow()
            r.tool = t.tool
            r.calls = t.calls
            r.failed = t.failed
            r.percent = String(format: "%.0f%%", t.failureRate * 100)
            r.denied = t.denied
            // Cut here, so the table's one line never ends at an ellipsis.
            let top = t.topErrors.first.map { "\($0.message) ×\($0.count)" } ?? ""
            r.topError = top.count > 36 ? String(top.prefix(35)) + "…" : top
            r.errors = t.topErrors.map { "\($0.message) ×\($0.count)" }
            return r
        })
        if !stats.contains(where: { $0.tool == s.toolUseSelected }) { put(s, \.toolUseSelected, "") }
    }

    // MARK: The Studio memory sheet (MGChat's memory sheet on the tab's own store)

    private func writeMemory(_ body: () -> Void) {
        self.writingMemory = true
        body()
        self.writingMemory = false
    }

    private func memoryChanged() {
        guard !self.writingMemory else { return }
        if !self.store.memory.memoryShown { put(self.store.memory, \.memoryConfirm, false) }
    }

    private func memoryText(_ name: String, _ value: String, _ path: ReferenceWritableKeyPath<ChatSheetsModel, SideText>) {
        var t = self.store.memory[keyPath: path]
        guard t.text != value else { return }
        if value != self.reported[name] { t.revision += 1 }
        t.text = value
        put(self.store.memory, path, t)
    }

    private func reloadMemory(select: String?) {
        let m = self.store.memory
        self.memoryEntries = MemoryStore.studio().list()
        let current = select ?? m.memorySelected
        let selected = self.memoryEntries.contains { $0.name == current } ? current : self.memoryEntries.first?.name ?? ""
        self.writeMemory {
            put(m, \.memoryEntries, self.memoryEntries.map { ChatMemoryEntry(name: $0.name, type: $0.type.rawValue, description: $0.description) })
            put(m, \.memorySelected, selected)
        }
        self.loadMemory()
    }

    private func loadMemory() {
        let m = self.store.memory
        let e = self.memoryEntries.first { $0.name == m.memorySelected }
        self.memoryDescription = e?.description ?? ""
        self.memoryBody = e?.body ?? ""
        self.reported["memory.description"] = nil
        self.reported["memory.body"] = nil
        self.writeMemory {
            self.memoryText("memory.description", self.memoryDescription, \.memoryDescription)
            self.memoryText("memory.body", self.memoryBody, \.memoryBody)
        }
        self.updateDirty()
    }

    private func updateDirty() {
        let m = self.store.memory
        let e = self.memoryEntries.first { $0.name == m.memorySelected }
        let dirty = e.map { $0.description != self.memoryDescription || $0.body != self.memoryBody.trimmingCharacters(in: .whitespacesAndNewlines) } ?? false
        self.writeMemory { put(m, \.memoryDirty, dirty) }
    }

    /// What the memory sheet asks: `.invoke("studio", "sheet/memory:…")` and its fields.
    package func memoryAction(_ action: ChatAction) {
        let m = self.store.memory
        switch action {
        case .field(_, let name, let text):
            self.reported[name] = text
            if name == "memory.description" { self.memoryDescription = text } else if name == "memory.body" { self.memoryBody = text }
            self.updateDirty()
        case .invoke(_, let name):
            let a = name.hasPrefix("sheet/") ? String(name.dropFirst(6)) : name
            let store = MemoryStore.studio()
            switch a {
            case "memory:finder":
                guard !ServerConnection.isAutomatedRun else { return }
                ChatsModel.showMemoryFolder(store)
            case "memory:done": self.writeMemory { put(m, \.memoryShown, false) }
            case "memory:save":
                // The Studio memory is the user's, not a session's: an automated run reads it only.
                guard !ServerConnection.isAutomatedRun else { return }
                guard let e = self.memoryEntries.first(where: { $0.name == m.memorySelected }) else { return }
                do {
                    _ = try store.write(name: e.name, description: self.memoryDescription, type: e.type, body: self.memoryBody)
                } catch {
                    NSSound.beep()
                    return
                }
                self.reloadMemory(select: e.name)
            case "memory:delete":
                guard !m.memorySelected.isEmpty else { return }
                self.writeMemory { put(m, \.memoryConfirm, true) }
            case "memory:deleteCancel": self.writeMemory { put(m, \.memoryConfirm, false) }
            case "memory:deleteConfirm":
                guard !m.memorySelected.isEmpty, !ServerConnection.isAutomatedRun else { return }
                try? store.delete(m.memorySelected)
                self.writeMemory {
                    put(m, \.memoryConfirm, false)
                    put(m, \.memorySelected, "")
                }
                self.reloadMemory(select: nil)
            default:
                guard a.hasPrefix("memory:select:") else { return }
                self.writeMemory {
                    put(m, \.memorySelected, String(a.dropFirst(14)))
                    put(m, \.memoryConfirm, false)
                }
                self.loadMemory()
            }
        default: break
        }
    }
}
