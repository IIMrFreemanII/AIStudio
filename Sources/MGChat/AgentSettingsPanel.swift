import AppKit
import Foundation
import MetalGraphicsLib
import ReactiveUI

/// A list of the Coding Agent tab, built by `AgentSettingsList`.
public struct AgentSettingsSlot: Identifiable, Equatable, Sendable {
    public let id: String
    public init(_ id: String) { self.id = id }
}

/// Settings ▸ Coding Agent, drawn by MetalGraphics (docs/metalgraphics-migration-plan.md, phase 5.11): the coding
/// agent's settings in the library's `Form`, bound to `AgentSettingsModel`. The lists (MCP servers, scheduled
/// prompts, hooks, skills) are `AgentSettingsList`s; Tool Use and the Studio memory are sheets of this window.
@Component
public final class AgentSettingsPanel: SingleChildElement {
    @Bindable let model: AgentSettingsModel
    @Bindable let memory: ChatSheetsModel
    let store: AgentSettingsStore
    @State var mcpList: [AgentSettingsSlot] = [AgentSettingsSlot("mcp")]
    @State var scheduleList: [AgentSettingsSlot] = [AgentSettingsSlot("schedules")]
    @State var hookList: [AgentSettingsSlot] = [AgentSettingsSlot("hooks")]
    @State var skillList: [AgentSettingsSlot] = [AgentSettingsSlot("skills")]

    public init(store: AgentSettingsStore = .shared) {
        self.model = store.model
        self.memory = store.memory
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        Form {
            Section {
                LabeledContent("Brave Search key", value: self.model.searchKeySaved ? "Saved" : "Not saved")
                SecureField("Brave Search API key", text: $model.searchKeyDraft, prompt: "Brave Search API key")
                HStack(spacing: 8) {
                    Button("Save Key") { self.store.request(.saveSearchKey) }
                        .buttonStyle(.bordered)
                        .disabled(self.model.searchKeyDraft.isEmpty)
                    if self.model.searchKeySaved {
                        Button("Remove Key") { self.store.request(.removeSearchKey) }
                            .buttonStyle(.bordered)
                            .help("Remove the saved key")
                    }
                }
            } header: {
                Text("Web Search")
            } footer: {
                Text("web_search uses Brave Search when a key is saved, else DuckDuckGo (no key needed, but it limits automated searches).")
            }

            Section {
                Text("Auto mode rules").font(Theme.current.typography.body)
                TextEditor(text: $model.autoModeRules)
                    .frame(height: 64)
                    .help("In Auto mode a reviewer model checks risky actions against your request; these rules win over its defaults.")
                Text("In Auto mode a reviewer model checks risky actions against your request; these rules win over its defaults. For example: Pushing to my fork is fine. Never touch deploy/.")
                    .font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel).lineLimit(nil)
                TextField("Worktree branch prefix", text: $model.branchPrefix, prompt: "aistudio/")
                Toggle("Add a co-author line to commits", isOn: $model.gitCoAuthor)
                Text("Co-Authored-By: AIStudio (<model>) <noreply@aistudio.local> — used by the Commit button and asked of the agent.")
                    .font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel).lineLimit(nil)
                Toggle("Run commands in a sandbox", isOn: $model.sandboxCommands)
                Text("Commands the agent runs can write only in the project, temporary and cache folders. Network stays open. A command that needs more is run outside it only after you agree.")
                    .font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel).lineLimit(nil)
                Toggle("Notify when a background session finishes or needs you", isOn: $model.notifySessions)
            } header: {
                Text("Coding Agent")
            }

            Section {
                Toggle("Project map for the agent (graphify)", isOn: $model.codeGraph)
                if self.model.graphifyPath.isEmpty {
                    LabeledContent("graphify", value: "Not installed")
                    if self.model.canInstallGraphify {
                        if self.model.installingGraphify {
                            Text("Installing graphify…").font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
                        } else {
                            Button("Install graphify") { self.store.request(.installGraphify) }
                                .buttonStyle(.bordered)
                                .help("Runs “uv tool install graphifyy”, which downloads graphify from PyPI into ~/.local")
                        }
                    } else {
                        Text("Install with: uv tool install graphifyy").font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
                    }
                } else {
                    LabeledContent("graphify", value: self.model.graphifyPath)
                }
                if !self.model.installError.isEmpty {
                    Text(self.model.installError).font(Theme.current.typography.footnote).foregroundColor(.destructive).lineLimit(4)
                }
            } header: {
                Text("Project Map")
            } footer: {
                Text("The agent asks a graph of the project where code lives and how it connects, then reads only those lines — fewer tokens than searching and reading whole files. Built locally, kept in the app's cache.")
            }

            Section {
                Picker("Agents at a time", selection: $model.flowConcurrency) {
                    Text("Auto").tag(0)
                    Text("2").tag(2)
                    Text("3").tag(3)
                    Text("4").tag(4)
                    Text("6").tag(6)
                    Text("8").tag(8)
                    Text("12").tag(12)
                    Text("16").tag(16)
                }
                LabeledContent("Max agents per flow", value: String(self.model.flowMaxAgents))
                Stepper("Agents per flow", value: $model.flowMaxAgents, in: 5 ... 100, step: 5)
            } header: {
                Text("Flows")
            } footer: {
                Text("Auto fits the GPU's memory (KV cache).")
            }

            Section {
                Toggle("Remember things across chats", isOn: $model.memoryOn)
                Button("Studio Memory…") { self.store.request(.studioMemory) }.buttonStyle(.bordered)
                LabeledContent("Tool use", value: String(self.model.toolCallCount) + " tool calls logged on this Mac")
                Button("Show Tool Use…") { self.store.request(.toolUse) }.buttonStyle(.bordered)
            } header: {
                Text("Memory and Tool Use")
            } footer: {
                Text("Coding chats keep a memory per project; the Studio agent, 3D object chats and prompt chats share one. Type /memory in a chat to see its memory.")
            }

            Section {
                Toggle("Use MCP servers", isOn: $model.mcpEnabled)
                VList(alignment: .leading, spacing: 0, items: self.mcpList) { slot in
                    AgentSettingsList(store: self.store, part: slot.id)
                }
            } header: {
                Text("MCP")
            } footer: {
                Text("MCP servers give agents more tools. App servers (mcp.json) are for every agent chat; a project's .mcp.json is for its coding chats once you trust it. Tools from MCP servers ask before running, like commands.")
            }

            Section {
                VList(alignment: .leading, spacing: 0, items: self.scheduleList) { slot in
                    AgentSettingsList(store: self.store, part: slot.id)
                }
            } header: {
                Text("Scheduled Prompts")
            }

            Section {
                Toggle("Run hooks", isOn: $model.hooksEnabled)
                VList(alignment: .leading, spacing: 0, items: self.hookList) { slot in
                    AgentSettingsList(store: self.store, part: slot.id)
                }
            } header: {
                Text("Hooks")
            } footer: {
                Text("Hooks run your commands when the agent uses a tool, when you send a message, when it stops, and when a chat starts. They use Claude Code's format: .claude/settings.json in a project (after you trust it) and AIStudio's settings.json for every agent chat. Exit code 2 blocks the step and sends your message to the agent.")
            }

            Section {
                VList(alignment: .leading, spacing: 0, items: self.skillList) { slot in
                    AgentSettingsList(store: self.store, part: slot.id)
                }
                HStack(spacing: 8) {
                    Button("Show Skills Folder") { self.store.request(.showSkillsFolder) }.buttonStyle(.bordered)
                    Button("New Skill…") { self.store.request(.newSkill) }.buttonStyle(.bordered)
                }
            } header: {
                Text("Skills")
            } footer: {
                Text("Skills are folders with a SKILL.md. They can be for coding chats, the Studio agent, 3D object chats and prompt chats (frontmatter agents: studio, object, prompt, coding; without it, coding only). Personal skills live here; ~/.claude/skills is read too; a project's .claude/skills and .aistudio/skills are loaded in its coding chats.")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .presentationWindow(.attached)
        .sheet(isPresented: $model.toolUseShown) { ToolUseSheet(store: self.store) }
        .sheet(isPresented: $memory.memoryShown) { ChatMemorySheet(sheets: self.store.memory, store: self.store.memoryActions) }
    }
}

/// A list of the Coding Agent tab ("mcp", "schedules", "hooks" or "skills"), made again from the model when what it
/// shows changes.
final class AgentSettingsList: SingleChildElement {
    let store: AgentSettingsStore
    let part: String
    private let slot = ChatSlot()
    private weak var context: UIContext?
    private var shown: [AnyHashable] = []

    init(store: AgentSettingsStore, part: String) {
        self.store = store
        self.part = part
        super.init()
        self.child = self.slot.frame(maxWidth: .infinity, alignment: .leading)
    }

    override func mount(_ context: UIContext) {
        self.context = context
        self.store.model.__observers(named: "*").add(self, token: 0)
    }

    override func onMount(_ context: UIContext) { self.refresh(context) }

    override func unmount(_ context: UIContext) {
        self.store.model.__observers(named: "*").remove(self)
        self.context = nil
    }

    override func __modelDidChange(_ token: Int, _ animated: Bool) {
        guard let context = self.context else { return }
        self.refresh(context)
    }

    private var model: AgentSettingsModel { self.store.model }

    /// What the list shows now, to compare with what it shows.
    private var facts: [AnyHashable] {
        let m = self.model
        switch self.part {
        case "mcp": return [m.mcpEnabled, Rows(m.mcpServers), m.mcpProject, Rows(m.mcpProjectServers), m.mcpProjectTrusted, m.mcpErrors]
        case "schedules": return [Rows(m.schedules)]
        case "hooks": return [m.hooksEnabled, Rows(m.hooks), m.hooksProject, Rows(m.projectHooks), m.hooksProjectTrusted, m.hookErrors, Rows(m.hookRuns)]
        default: return [Rows(m.skills)]
        }
    }

    private func refresh(_ context: UIContext) {
        let now = self.facts
        guard now != self.shown else { return }
        self.shown = now
        let elements: [UIElement]
        switch self.part {
        case "mcp": elements = self.mcp()
        case "schedules": elements = self.schedules()
        case "hooks": elements = self.hooks()
        default: elements = self.skills()
        }
        self.slot.set([VStack(alignment: .leading, spacing: 8) { elements }.frame(maxWidth: .infinity, alignment: .leading)], context)
    }

    static func note(_ text: String, _ color: float4 = .secondaryLabel) -> UIElement {
        Text(text).font(ChatUI.footnote).foregroundColor(color).lineLimit(nil)
    }

    static func color(_ tone: String) -> float4 {
        switch tone {
        case "success": .success
        case "warning": .warning
        case "destructive": .destructive
        default: .secondaryLabel
        }
    }

    // MARK: MCP

    private func mcp() -> [UIElement] {
        let m = self.model
        guard m.mcpEnabled else { return [] }
        var out: [UIElement] = []
        if m.mcpServers.isEmpty { out.append(Self.note("No app servers yet.")) }
        out += m.mcpServers.map { self.server($0) }
        if !m.mcpProject.isEmpty {
            out.append(Text("Project: " + m.mcpProject).font(ChatUI.callout))
            if m.mcpProjectServers.isEmpty { out.append(Self.note("This project has no MCP servers.")) }
            out += m.mcpProjectServers.map { self.server($0) }
        }
        out += m.mcpErrors.map { Self.note($0, .destructive) }
        let store = self.store
        out.append(HStack(spacing: 8) {
            Button("Open mcp.json") { store.request(.openMCPFile) }.buttonStyle(.bordered)
            if !m.mcpProject.isEmpty, !m.mcpProjectTrusted {
                Button("Trust Project's MCP Servers") { store.request(.trustMCPProject) }
                    .buttonStyle(.bordered)
                    .help("Let this project's MCP servers run: they can run programs on this Mac")
            }
        })
        return out
    }

    private func server(_ r: AgentSettingsRow) -> UIElement {
        let store = self.store
        let id = r.id
        return HStack(spacing: 8) {
            Toggle("", isOn: r.on, onIsOnChange: { on in store.request(.setMCPServer(id, on)) })
                .accessibilityLabel("Use " + r.title)
            VStack(alignment: .leading, spacing: 1) {
                Text(r.title).font(ChatUI.callout).lineLimit(nil)
                Text(r.detail).font(ChatUI.footnote).foregroundColor(Self.color(r.tone)).lineLimit(nil)
            }
            Spacer(minLength: 0)
            Button("Reconnect") { store.request(.reconnectMCP(id)) }
                .buttonStyle(.bordered)
                .disabled(r.disabled || !r.on)
                .accessibilityLabel("Reconnect " + r.title)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Scheduled prompts

    private func schedules() -> [UIElement] {
        let rows = self.model.schedules
        guard !rows.isEmpty else { return [Self.note("None yet. Type /schedule in a coding chat or the Studio agent.")] }
        let store = self.store
        return rows.map { r in
            let id = r.id
            return HStack(spacing: 8) {
                Toggle("", isOn: r.on, onIsOnChange: { on in store.request(.setSchedule(id, on)) })
                    .disabled(r.disabled)
                    .accessibilityLabel("Run “" + String(r.title.prefix(30)) + "”")
                VStack(alignment: .leading, spacing: 1) {
                    Text(r.title).font(ChatUI.callout).lineLimit(nil)
                    Text(r.detail).font(ChatUI.footnote).foregroundColor(Self.color(r.tone)).lineLimit(nil)
                }
                Spacer(minLength: 0)
                Button(action: { store.request(.deleteSchedule(id)) }) { ChatUI.symbol("trash", size: 11) }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Delete Schedule")
                    .help("Delete this schedule")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: Hooks

    private func hooks() -> [UIElement] {
        let m = self.model
        guard m.hooksEnabled else { return [] }
        var out: [UIElement] = []
        if m.hooks.isEmpty { out.append(Self.note("No app hooks yet.")) }
        out += m.hooks.map { self.hook($0) }
        if !m.hooksProject.isEmpty {
            out.append(Text("Project: " + m.hooksProject).font(ChatUI.callout))
            if m.projectHooks.isEmpty { out.append(Self.note("This project has no hooks.")) }
            out += m.projectHooks.map { self.hook($0) }
            if !m.projectHooks.isEmpty, !m.hooksProjectTrusted {
                out.append(Self.note("These hooks run commands on this Mac and don't run until you trust the project.", .warning))
            }
        }
        out += m.hookErrors.map { Self.note($0, .destructive) }
        let store = self.store
        out.append(HStack(spacing: 8) {
            Button("Open settings.json") { store.request(.openHooksFile) }.buttonStyle(.bordered)
            if !m.hooksProject.isEmpty, !m.projectHooks.isEmpty, !m.hooksProjectTrusted {
                Button("Trust Project's Hooks") { store.request(.trustHooksProject) }
                    .buttonStyle(.bordered)
                    .help("Let this project's hooks run: they can run programs on this Mac")
            }
        })
        if !m.hookRuns.isEmpty {
            out.append(Text("Recent runs").font(ChatUI.callout))
            out += m.hookRuns.map { r in
                HStack(spacing: 6) {
                    Text(r.title).font(ChatUI.footnote).lineLimit(nil)
                    Spacer(minLength: 0)
                    Text(r.detail).font(ChatUI.footnote).foregroundColor(Self.color(r.tone)).lineLimit(nil)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        return out
    }

    private func hook(_ r: AgentSettingsRow) -> UIElement {
        HStack(spacing: 8) {
            Text(r.title).font(ChatUI.footnote).foregroundColor(r.disabled ? .secondaryLabel : .label).lineLimit(nil)
            Spacer(minLength: 0)
            Text(r.detail).font(ChatUI.footnote).foregroundColor(Self.color(r.tone)).lineLimit(nil)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Skills

    private func skills() -> [UIElement] {
        let rows = self.model.skills
        guard !rows.isEmpty else { return [Self.note("No personal skills yet.")] }
        let store = self.store
        return rows.map { r in
            let id = r.id
            return HStack(alignment: .top, spacing: 8) {
                Toggle("", isOn: r.on, onIsOnChange: { on in store.request(.setSkill(id, on)) })
                    .accessibilityLabel("Use the " + r.title + " skill")
                VStack(alignment: .leading, spacing: 1) {
                    Text(r.title).font(ChatUI.callout).lineLimit(nil)
                    Text(r.detail).font(ChatUI.footnote).foregroundColor(.secondaryLabel).lineLimit(nil)
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Rows compared as one value.
private struct Rows: Hashable {
    let rows: [AgentSettingsRow]
    init(_ rows: [AgentSettingsRow]) { self.rows = rows }
    static func == (a: Rows, b: Rows) -> Bool { a.rows == b.rows }
    func hash(into h: inout Hasher) { h.combine(self.rows.count) }
}

/// Tool Use: per-tool failure counts from the local tool-call log, filtered by agent and model; the selected tool's
/// errors under the table.
final class ToolUseSheet: SingleChildElement {
    let store: AgentSettingsStore
    private let header = ChatSlot()
    private let filters = ChatSlot()
    private let table = ChatSlot()
    private let detail = ChatSlot()
    private let footer = ChatSlot()
    private weak var context: UIContext?
    private var shown: [AnyHashable] = []

    init(store: AgentSettingsStore) {
        self.store = store
        super.init()
        self.child = VStack(alignment: .leading, spacing: 10) {
            self.header
            self.filters
            self.table.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            self.detail
            self.footer
        }
        .padding(16)
        .frame(width: 760, height: 480)
    }

    override func mount(_ context: UIContext) {
        self.context = context
        self.store.model.__observers(named: "*").add(self, token: 0)
    }

    override func onMount(_ context: UIContext) { self.refresh(context) }

    override func unmount(_ context: UIContext) {
        self.store.model.__observers(named: "*").remove(self)
        self.context = nil
    }

    override func __modelDidChange(_ token: Int, _ animated: Bool) {
        guard let context = self.context else { return }
        self.refresh(context)
    }

    static let widths: [Float] = [180, 50, 50, 64, 56]

    private func refresh(_ context: UIContext) {
        let m = self.store.model
        let now: [AnyHashable] = [m.toolCallCount, m.toolUseAgent, m.toolUseModel, m.toolUseAgents, m.toolUseModels,
                                  ToolRows(m.toolUseRows), m.toolUseSelected, m.toolUseConfirmClear]
        guard now != self.shown else { return }
        self.shown = now
        let store = self.store
        self.header.set([HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Tool Use").font(Theme.current.typography.headline)
                Text(String(m.toolCallCount) + " tool calls logged on this Mac").font(ChatUI.footnote).foregroundColor(.secondaryLabel)
            }
            Spacer()
            Button("Reveal Log") { store.request(.toolUseReveal) }.buttonStyle(.bordered)
            Button("Clear…") { store.request(.toolUseClear) }.buttonStyle(.bordered).disabled(m.toolCallCount == 0)
                .accessibilityLabel("Clear Log")
            Button("Done") { store.request(.toolUseClose) }.buttonStyle(.bordered)
        }], context)
        func picker(_ label: String, _ all: String, _ value: String, _ options: [String], _ make: @escaping (String) -> AgentSettingsAction) -> UIElement {
            Picker(label, selection: value, onSelectionChange: { tag in store.request(make(tag.base as? String ?? "")) }) { () -> [UIElement] in
                [Text(all).tag("")] + options.map { Text($0).tag($0) }
            }
            .frame(maxWidth: 260)
        }
        self.filters.set([HStack(spacing: 10) {
            picker("Agent", "All agents", m.toolUseAgent, m.toolUseAgents) { .toolUseAgent($0) }
            picker("Model", "All models", m.toolUseModel, m.toolUseModels) { .toolUseModel($0) }
            Spacer(minLength: 0)
        }], context)
        if m.toolUseRows.isEmpty {
            self.table.set([Text("No tool calls logged yet.").foregroundColor(.secondaryLabel)
                .frame(maxWidth: .infinity, maxHeight: .infinity)], context)
        } else {
            let w = Self.widths
            func cells(_ values: [String], bold: Bool) -> UIElement {
                HStack(spacing: 8) { () -> [UIElement] in
                    values.enumerated().map { i, v in
                        let t = Text(v).font(bold ? ChatUI.semibold(ChatUI.footnote) : (i == 0 ? ChatUI.callout : ChatUI.footnote))
                            .foregroundColor(i == values.count - 1 && !bold ? .secondaryLabel : .label).lineLimit(1)
                        if i < w.count { return t.frame(width: w[i], alignment: .leading) as UIElement }
                        return t.frame(maxWidth: .infinity, alignment: .leading) as UIElement
                    }
                }
            }
            let head = cells(["Tool", "Calls", "Failed", "Failed %", "Denied", "Most common error"], bold: true)
            self.table.set([VStack(alignment: .leading, spacing: 4) {
                head.padding(Inset(vertical: 0, horizontal: 8))
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) { () -> [UIElement] in
                        m.toolUseRows.map { r in
                            let tool = r.tool
                            return ListRow(selected: r.tool == m.toolUseSelected, height: 24, spacing: 0, action: {
                                store.request(.toolUseSelect(tool))
                            }) {
                                cells([r.tool, String(r.calls), String(r.failed), r.percent, String(r.denied), r.topError], bold: false)
                            }
                        }
                    }
                }
            }], context)
        }
        if let r = m.toolUseRows.first(where: { $0.tool == m.toolUseSelected }) {
            self.detail.set([VStack(alignment: .leading, spacing: 3) { () -> [UIElement] in
                [Text(r.tool).font(ChatUI.callout)]
                    + (r.errors.isEmpty ? [AgentSettingsList.note("No failures.")] : r.errors.map { AgentSettingsList.note($0) })
            }.frame(maxWidth: .infinity, alignment: .leading)], context)
        } else {
            self.detail.set([], context)
        }
        self.footer.set(m.toolUseConfirmClear ? [HStack(spacing: 8) {
            Text("Clear the tool-call log? This deletes the log on this Mac. It can't be undone.")
                .font(ChatUI.footnote).foregroundColor(.secondaryLabel).lineLimit(nil)
            Spacer()
            Button("Cancel") { store.request(.toolUseClearCancel) }.buttonStyle(.bordered)
                .accessibilityLabel("Keep the Log")
            Button("Clear", role: .destructive) { store.request(.toolUseClearConfirm) }
                .buttonStyle(.borderedProminent)
                .accessibilityLabel("Clear the Log Now")
        }] : [], context)
    }
}

private struct ToolRows: Hashable {
    let rows: [ToolUseRow]
    init(_ rows: [ToolUseRow]) { self.rows = rows }
    static func == (a: ToolRows, b: ToolRows) -> Bool { a.rows == b.rows }
    func hash(into h: inout Hasher) { h.combine(self.rows.count) }
}
