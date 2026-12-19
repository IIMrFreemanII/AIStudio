import Agent
import AIStudioLibrary
import MGDesign
import SwiftUI

/// Settings for the coding agent: the web search key and the skills.
package struct AgentSettingsSection: View {
    @Environment(ChatsModel.self) private var model
    @State private var key = ""
    @State private var keySaved = false
    @State private var skills: [Skill] = []
    @State private var disabled: Set<String> = []
    @AppStorage("notifySessions", store: AppDefaults.shared) private var notifySessions = true
    @AppStorage("worktreeBranchPrefix", store: AppDefaults.shared) private var branchPrefix = "aistudio/"
    @AppStorage("gitCoAuthor", store: AppDefaults.shared) private var gitCoAuthor = true
    @AppStorage("codeGraph", store: AppDefaults.shared) private var codeGraph = true
    @AppStorage(CommandSandbox.defaultsKey, store: AppDefaults.shared) private var sandboxCommands = true
    @AppStorage("flowConcurrency", store: AppDefaults.shared) private var flowConcurrency = 0
    @AppStorage("flowMaxAgents", store: AppDefaults.shared) private var flowMaxAgents = 30
    /// Extra rules for auto mode's reviewer, in your words (see `AutoReviewer`).
    @AppStorage("autoModeRules", store: AppDefaults.shared) private var autoModeRules = ""
    @State private var graphifyPath: String?
    @State private var installing = false
    @State private var installError: String?
    @State private var memoryOn = true
    @State private var showStudioMemory = false
    @State private var showToolUse = false
    @State private var toolCallCount = 0
    package init() {}

    package var body: some View {
        MGSection("Coding Agent") {
            MGFormRow("Web search") {
                HStack(spacing: 8) {
                    SecureField("Brave Search API key", text: $key,
                                prompt: Text(keySaved ? "Saved — type to replace" : "Brave Search API key"))
                        .frame(maxWidth: 260)
                    Button("Save") {
                        model.setSearchAPIKey(key)
                        key = ""
                        keySaved = model.searchAPIKey != nil
                    }
                    .buttonStyle(.mg(.bordered))
                    .disabled(key.isEmpty && !keySaved)
                    .mgHelp(key.isEmpty ? "Remove the saved key" : "Save the key")
                    if keySaved { Text("Key saved").font(.mgFootnote).foregroundStyle(MG.secondaryLabel) }
                }
            }
            MGFormRow("Auto mode rules") {
                TextField("e.g. Pushing to my fork is fine. Never touch deploy/.", text: $autoModeRules, axis: .vertical)
                    .lineLimit(2...5)
                    .frame(maxWidth: 360)
                    .mgHelp("In Auto mode a reviewer model checks risky actions against your request; these rules win over its defaults.")
            }
            MGFormRow("Worktree branch prefix") {
                TextField("aistudio/", text: $branchPrefix).frame(maxWidth: 260)
            }
            VStack(alignment: .leading, spacing: 3) {
                Toggle("Add a co-author line to commits", isOn: $gitCoAuthor)
                Text("Co-Authored-By: AIStudio (<model>) <noreply@aistudio.local> — used by the Commit button and asked of the agent.")
                    .font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
            }
            VStack(alignment: .leading, spacing: 3) {
                Toggle("Run commands in a sandbox", isOn: $sandboxCommands)
                Text("Commands the agent runs can write only in the project, temporary and cache folders. Network stays open. A command that needs more is run outside it only after you agree.")
                    .font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
            }
            VStack(alignment: .leading, spacing: 3) {
                Toggle("Project map for the agent (graphify)", isOn: $codeGraph)
                Text("The agent asks a graph of the project where code lives and how it connects, then reads only those lines — fewer tokens than searching and reading whole files. Built locally, kept in the app's cache.")
                    .font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
                HStack(spacing: 8) {
                    if let graphifyPath {
                        Label("Installed", systemImage: "checkmark.circle.fill").foregroundStyle(MG.success)
                            .mgHelp(graphifyPath)
                    } else {
                        Label("graphify isn't installed", systemImage: "exclamationmark.circle").foregroundStyle(MG.warning)
                        if CodeGraphInstall.uvPath != nil {
                            Button(installing ? "Installing…" : "Install") { confirmInstall() }
                                .buttonStyle(.mg(.bordered)).disabled(installing)
                        } else {
                            Text("Install with: uv tool install graphifyy").textSelection(.enabled)
                        }
                    }
                }
                .font(.mgFootnote)
                if let installError {
                    Text(installError).font(.mgFootnote).foregroundStyle(MG.destructive).textSelection(.enabled).lineLimit(4)
                }
            }
            VStack(alignment: .leading, spacing: 3) {
                MGFormRow("Flows: agents at a time") {
                    MGPicker(selection: $flowConcurrency,
                             options: [(0, "Auto")] + [2, 3, 4, 6, 8, 12, 16].map { ($0, "\($0)") })
                }
                Text("Auto fits the GPU's memory (KV cache).").font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
            }
            MGFormRow("Max agents per flow") {
                HStack(spacing: 8) {
                    Text("\(flowMaxAgents)").foregroundStyle(MG.secondaryLabel).monospacedDigit()
                    MGStepper(value: $flowMaxAgents, in: 5...100, step: 5)
                }
            }
            Toggle("Notify when a background session finishes or needs you", isOn: $notifySessions)
            VStack(alignment: .leading, spacing: 6) {
                MGFormRow("Memory") {
                    HStack(spacing: 8) {
                        Toggle("Remember things across chats", isOn: Binding(get: { memoryOn }, set: { on in
                            memoryOn = on
                            model.memoryEnabled = on
                        }))
                        Button("Studio Memory…") { showStudioMemory = true }.buttonStyle(.mg(.bordered))
                    }
                }
                Text("Coding chats keep a memory per project; the Studio agent, 3D object chats and prompt chats share one. Type /memory in a chat to see its memory.")
                    .font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
            }
            VStack(alignment: .leading, spacing: 6) {
                MGFormRow("Tool use") {
                    Button("Show…") { showToolUse = true }.buttonStyle(.mg(.bordered))
                }
                Text("\(toolCallCount) tool calls logged on this Mac").font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
            }
            MCPSettingsSection()
            ScheduleSettingsList()
            HooksSettingsSection()
            VStack(alignment: .leading, spacing: 6) {
                Text("Skills").font(.mgCallout)
                if skills.isEmpty {
                    Text("No personal skills yet.").font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
                }
                ForEach(skills, id: \.name) { s in
                    Toggle(isOn: Binding(get: { !disabled.contains(s.name) }, set: { on in
                        if on { disabled.remove(s.name) } else { disabled.insert(s.name) }
                        model.disabledSkills = disabled
                    })) {
                        Text("\(s.name)\(Self.agentsCaption(s)) — \(s.description)").font(.mgFootnote).lineLimit(2)
                    }
                }
                HStack(spacing: 8) {
                    Button("Show Folder") { model.showPersonalSkillsFolder() }.buttonStyle(.mg(.bordered))
                    Button("New Skill…") {
                        model.newPersonalSkill()
                        reload()
                    }
                    .buttonStyle(.mg(.bordered))
                }
            }
        } footer: {
            Text("Skills are folders with a SKILL.md. They can be for coding chats, the Studio agent, 3D object chats and prompt chats (frontmatter agents: studio, object, prompt, coding; without it, coding only). Personal skills live here; ~/.claude/skills is read too; a project's .claude/skills and .aistudio/skills are loaded in its coding chats. web_search uses Brave Search when a key is saved, else DuckDuckGo (no key needed, but it limits automated searches).")
        }
        .sheet(isPresented: $showToolUse, onDismiss: { Task { toolCallCount = await ToolCallLog.shared.records().count } }) {
            ToolUseSheet()
        }
        .task { toolCallCount = await ToolCallLog.shared.records().count }
        .sheet(isPresented: $showStudioMemory) {
            MemoryPane(store: .studio(), scope: MemoryStore.studio().scope).environment(model)
        }
        .onAppear {
            keySaved = model.searchAPIKey != nil
            memoryOn = model.memoryEnabled
            graphifyPath = ProjectGraphs.findBinary()
            reload()
        }
    }

    func confirmInstall() {
        model.host.presenter.alert("Install graphify?", message: "Runs “uv tool install graphifyy”, which downloads graphify from PyPI into ~/.local.",
                              actions: [
            MGAlertAction(label: "Install") {
                installing = true
                installError = nil
                Task {
                    installError = await CodeGraphInstall.install()
                    graphifyPath = ProjectGraphs.findBinary()
                    installing = false
                }
            },
            .cancel(),
        ])
    }

    /// " (Studio, 3D)" for a skill that isn't coding-only, else "".
    static func agentsCaption(_ s: Skill) -> String {
        guard s.agents != [.coding] else { return "" }
        let names = AgentKind.allCases.filter { s.agents.contains($0) }.map { k -> String in
            switch k { case .coding: "Coding"; case .studio: "Studio"; case .object: "3D"; case .prompt: "Prompts" }
        }
        return " (\(names.joined(separator: ", ")))"
    }

    func reload() {
        disabled = model.disabledSkills
        skills = SkillStore.load(root: nil)
    }
}
