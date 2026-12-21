import MetalGraphicsLib
import ReactiveUI

/// The Settings window's General tab, drawn by MetalGraphics (docs/metalgraphics-migration-plan.md, phase 3): the
/// app's settings in the library's `Form`, bound to `SettingsModel`. The app's bridge mirrors the settings into the
/// model and applies its edits; the buttons that open a panel, Finder or Terminal ask main through the store. The
/// Coding Agent tab beside it stays SwiftUI until ChatKit moves (phase 5).
@Component
public final class SettingsPanel: SingleChildElement {
    @Bindable let model: SettingsModel
    let store: SettingsStore
    /// One row: the styles list, a component of its own, is built in a list's row closure.
    @State var stylesList: [SettingsStylesHolder] = [SettingsStylesHolder()]

    public init(store: SettingsStore = .shared) {
        self.model = store.model
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        Form {
            Section {
                Picker("Appearance", selection: $model.appearance) {
                    Text("System").tag("system")
                    Text("Light").tag("light")
                    Text("Dark").tag("dark")
                }
                .pickerStyle(.segmented)
            } header: {
                Text("Appearance")
            } footer: {
                Text("MetalGraphics Frosted Glass, in JetBrains Mono. System follows macOS.")
            }

            Section {
                LabeledContent("Workflows, presets", value: self.model.libraryPath)
                HStack(spacing: 8) {
                    Button("Show Library") { self.store.request(.showLibrary) }.buttonStyle(.bordered)
                    Button("Change Library…") { self.store.request(.changeLibrary) }.buttonStyle(.bordered)
                }
                if !self.model.libraryNext.isEmpty {
                    LabeledContent("From the next launch", value: self.model.libraryNext)
                }
            } header: {
                Text("Library")
            } footer: {
                Text("Saved workflows live in its workflows folder, your presets in presets. Open workflows and their unsaved changes are kept separately and come back on the next launch.")
            }

            Section {
                LabeledContent("Qwen-Image folder", value: self.model.modelPath)
                Button("Choose Qwen-Image Folder…") { self.store.request(.chooseModelFolder) }.buttonStyle(.bordered)
                LabeledContent("Output folder", value: self.model.outputDirectory)
                Button("Choose Output Folder…") { self.store.request(.chooseOutputFolder) }.buttonStyle(.bordered)
            } header: {
                Text("Folders")
            } footer: {
                Text("Each workflow saves into its own subfolder of the output folder; Save nodes pointed elsewhere keep their own directory.")
            }

            Section {
                Picker("Wires", selection: $model.wireStyle) {
                    Text("Right-angle").tag("rightAngle")
                    Text("Curved").tag("curved")
                    Text("Straight").tag("straight")
                }
                .pickerStyle(.segmented)
                Toggle("Show model wires", isOn: $model.showModelWires)
                Toggle("Snap nodes to the grid", isOn: $model.snapToGrid)
                Toggle("Show minimap", isOn: $model.showMinimap)
            } header: {
                Text("Graph Editor")
            } footer: {
                Text("Hidden model wires show while you hover or select either end; the input names the model it comes from. Hold ⌘ while dragging to place a node freely.")
            }

            Section {
                Toggle("Draw chats with MetalGraphics", isOn: $model.metalGraphicsChat)
            } header: {
                Text("Chat")
            } footer: {
                Text("A preview: the chats, the Graph Helper and the prompt dock are drawn by MetalGraphics instead of SwiftUI. Takes effect at once.")
            }

            Section {
                Slider("Models may use", value: $model.memoryBudget, in: 0.5 ... 0.95, step: 0.05)
                LabeledContent("Up to", value: self.model.memoryText(budget: self.model.memoryBudget, total: self.model.memoryTotalGB))
            } header: {
                Text("Memory")
            } footer: {
                Text("When a model doesn't fit, the least recently used one is unloaded first. Models used by the running job are never unloaded.")
            }

            Section {
                if self.model.claudePath.isEmpty {
                    LabeledContent("Claude Code", value: "Not installed")
                    Button("Get Claude Code") { self.store.request(.getClaude) }.buttonStyle(.bordered)
                } else {
                    LabeledContent("Claude Code", value: self.model.claudePath)
                    LabeledContent("Version", value: self.model.claudeVersion)
                    if self.model.claudeOutdated {
                        HStack(spacing: 8) {
                            Button("Update Claude Code…") { self.store.request(.updateClaude) }
                                .buttonStyle(.bordered)
                                .help("Opens Terminal and runs “claude update”")
                            Button("Check Version Again") { self.store.request(.checkClaude) }.buttonStyle(.bordered)
                        }
                    }
                }
                LabeledContent("Subscription token", value: self.model.claudeTokenSaved ? "Saved" : "Not saved")
                SecureField("Token", text: $model.claudeTokenDraft, prompt: "Paste the token")
                HStack(spacing: 8) {
                    Button("Save Token") { self.store.request(.saveClaudeToken) }
                        .buttonStyle(.bordered)
                        .disabled(self.model.claudeTokenDraft.isEmpty)
                    if self.model.claudeTokenSaved {
                        Button("Remove Token") { self.store.request(.removeClaudeToken) }.buttonStyle(.bordered)
                    }
                    Button("Get a Token…") { self.store.request(.getClaudeToken) }
                        .buttonStyle(.bordered)
                        .disabled(self.model.claudePath.isEmpty)
                        .help("Opens Terminal and runs “claude setup-token”; paste the token it prints here")
                }
            } header: {
                Text("Claude")
            } footer: {
                Text("Uses your Claude Pro or Max plan through Claude Code, running in the background. Claude chats keep their sessions in AIStudio's own folder, not in your Claude Code history. Claude uses only AIStudio's tools, and each chat's permission mode decides what runs. Helpers in a Claude chat use Haiku.")
            }

            Section {
                LabeledContent("Local server", value: self.model.serverStatus)
                HStack(spacing: 8) {
                    if self.model.serverState == "running" {
                        Button("Restart Server") { self.store.request(.restartServer) }.buttonStyle(.bordered)
                        Button("Stop Server") { self.store.request(.stopServer) }.buttonStyle(.bordered)
                    }
                    if self.model.serverState == "stopped" || self.model.serverState == "failed" {
                        Button("Start Server") { self.store.request(.startServer) }
                            .buttonStyle(.bordered)
                            .disabled(!self.model.serverAvailable)
                    }
                    Button("Show Log") { self.store.request(.showServerLog) }
                        .buttonStyle(.bordered)
                        .disabled(!self.model.serverLogExists)
                }
                if self.model.uvPath.isEmpty {
                    LabeledContent("uv", value: "Not installed")
                    Button("Get uv") { self.store.request(.getUV) }.buttonStyle(.bordered)
                } else {
                    LabeledContent("uv", value: self.model.uvPath)
                }
                LabeledContent("llama.cpp", value: self.model.llamaCommit.isEmpty ? "Not built" : self.model.llamaCommit)
                HStack(spacing: 8) {
                    Button("Build llama.cpp…") { self.store.request(.buildLlama) }
                        .buttonStyle(.bordered)
                        .disabled(!self.model.llamaScriptBundled)
                        .help("Opens Terminal and builds llama.cpp for this Mac")
                    Button("Check Again") { self.store.request(.recheckServer) }.buttonStyle(.bordered)
                }
                LabeledContent("Memory", value: self.model.macMemory)
                LabeledContent("Models folder", value: self.model.modelsFolder)
                Button("Show Models Folder") { self.store.request(.showModelsFolder) }.buttonStyle(.bordered)
            } header: {
                Text("This Mac")
            } footer: {
                Text("Local models run with llama.cpp on this Mac's GPU and cost nothing. One runs at a time and stops after 5 idle minutes. Add them from Hugging Face GGUF links in the Models panel.")
            }

            Section {
                VList(alignment: .leading, spacing: 0, items: self.stylesList) { _ in
                    SettingsStylesList(store: self.store)
                }
                HStack(spacing: 8) {
                    Button("Add Style") { self.store.request(.addStyle) }.buttonStyle(.bordered)
                    Button("Restore Built-in Styles") { self.store.request(.restoreStyles) }.buttonStyle(.bordered)
                    Button("Open Wildcards Folder") { self.store.request(.openWildcards) }.buttonStyle(.bordered)
                }
            } header: {
                Text("Prompt Styles")
            } footer: {
                Text("{prompt} marks where the prompt goes.")
            }

            Section {
                LabeledContent("Enhance", value: self.model.enhancePrompt.isEmpty ? "Built-in" : "Customized")
                if self.model.enhancePrompt.isEmpty {
                    Text(self.model.enhanceDefault).font(Theme.current.typography.subheadline).foregroundColor(.secondaryLabel).lineLimit(3)
                    Button("Customize Enhance") { self.model.enhancePrompt = self.model.enhanceDefault }.buttonStyle(.bordered)
                } else {
                    TextEditor(text: $model.enhancePrompt).frame(height: 96)
                    Button("Use Default Enhance") { self.model.enhancePrompt = "" }.buttonStyle(.bordered)
                }
                LabeledContent("Enhance with a reference image", value: self.model.editPrompt.isEmpty ? "Built-in" : "Customized")
                if self.model.editPrompt.isEmpty {
                    Text(self.model.editDefault).font(Theme.current.typography.subheadline).foregroundColor(.secondaryLabel).lineLimit(3)
                    Button("Customize Reference Enhance") { self.model.editPrompt = self.model.editDefault }.buttonStyle(.bordered)
                } else {
                    TextEditor(text: $model.editPrompt).frame(height: 96)
                    Button("Use Default Reference Enhance") { self.model.editPrompt = "" }.buttonStyle(.bordered)
                }
                LabeledContent("Describe Image", value: self.model.describePrompt.isEmpty ? "Built-in" : "Customized")
                if self.model.describePrompt.isEmpty {
                    Text(self.model.describeDefault).font(Theme.current.typography.subheadline).foregroundColor(.secondaryLabel).lineLimit(3)
                    Button("Customize Describe") { self.model.describePrompt = self.model.describeDefault }.buttonStyle(.bordered)
                } else {
                    TextEditor(text: $model.describePrompt).frame(height: 96)
                    Button("Use Default Describe") { self.model.describePrompt = "" }.buttonStyle(.bordered)
                }
            } header: {
                Text("Prompt Assistant")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The styles section's one row.
public struct SettingsStylesHolder: Identifiable, Equatable, Sendable {
    public let id = 0
}

/// The prompt styles: a row per item, refreshed from the store by hand (a list over a store's array).
@Component
public final class SettingsStylesList: SingleChildElement {
    let store: SettingsStore
    @State var rows: [PromptStyleRowID] = []

    public init(store: SettingsStore) {
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VList(alignment: .leading, spacing: 8, items: self.rows) { row in
            SettingsStyleRow(store: self.store, row: row)
        }
    }

    public override func onMount(_ context: UIContext) {
        self.store.changes.add(self, token: 0)
        self.rows = self.store.rows
    }

    public override func onUnmount(_ context: UIContext) {
        self.store.changes.remove(self)
    }

    public override func __modelDidChange(_ token: Int, _ animated: Bool) {
        let rows = self.store.rows
        if rows != self.rows { self.rows = rows }
    }
}

/// One prompt style: its name and template, bound to its item, and Remove.
@Component
public final class SettingsStyleRow: SingleChildElement {
    @Bindable let item: PromptStyleItem
    let store: SettingsStore
    let index: Int

    public init(store: SettingsStore, row: PromptStyleRowID) {
        self.item = store.item(at: row.index) ?? PromptStyleItem(name: "", template: "")
        self.store = store
        self.index = row.index
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                TextField("Name", text: $item.name, prompt: "Name")
                TextField("Template", text: $item.template, prompt: "Template with {prompt}")
            }
            Button("Remove") { self.store.requestRemoveStyle(at: self.index) }
                .buttonStyle(.bordered)
                .help("Remove this style")
        }
    }
}
