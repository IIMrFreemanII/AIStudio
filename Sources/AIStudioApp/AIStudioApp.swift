import Agent
import AppKit
import ChatKit
import ClaudeEngine
import CodeEditing
import MGDesign
import NodesStandard
import AIStudioLibrary
import SwiftUI
import UniformTypeIdentifiers
import NodesRemote

package final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Launch-argument hooks from outside this module (the smoke tests), started after the app's setup.
    @MainActor package static var launchHooks: (@MainActor () -> Void)?
    /// Set by the App so launch-argument hooks can drive the same model the window uses.
    @MainActor package static weak var model: AppModel?

    package func applicationWillFinishLaunching(_ notification: Notification) {
        // Messages, prompts and commands are typed for models and shells: "--name" must stay "--name", not "—name",
        // and quotes straight. Off by default in this app (before any text view exists); Edit › Substitutions still
        // turns them back on, and that choice is kept.
        let d = AppDefaults.shared
        let own = Bundle.main.bundleIdentifier.flatMap { d.persistentDomain(forName: $0) } ?? [:]
        for key in ["NSAutomaticDashSubstitutionEnabled", "NSAutomaticQuoteSubstitutionEnabled"] where own[key] == nil {
            d.set(false, forKey: key)
        }
        // Smoke and check runs and automation sessions ignore saved window state (registration domain only, so the
        // user's own setting is untouched): after a crash, or a run that quit with no window, restoring "no windows"
        // left the window, and so the model, never created, and the run waited forever (MCP's `launch` gave up).
        let automated = ProcessInfo.processInfo.environment["METALGRAPHICS_AUTOMATION_MODE"] != nil
        if SmokeTest.isLaunchHookRun || automated { d.register(defaults: ["ApplePersistenceIgnoreState": true]) }
    }

    package func applicationDidFinishLaunching(_ notification: Notification) {
        // Running as a bare SwiftPM executable: become a regular foreground app with a Dock icon and menu bar.
        // Headless runs (`--headless`) stay out of the Dock and the menu bar and never take focus.
        if SmokeTest.headless {
            NSApp.setActivationPolicy(.accessory)
        } else {
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
        }
        // Text fields' edit menu, drawn by the design system (event monitors need the running app).
        MainActor.assumeIsolated { MGTextMenu.install(quoting: .init(active: { ChatQuoting.active }, post: ChatQuoting.post)) }
        // MetalGraphics' MCP automation, when its server launched the app (docs/Automation.md).
        MainActor.assumeIsolated { AIStudioAutomation.enableIfRequested() }
        // The agent link, for MetalGraphics' Agent app: debug builds, not in automated runs (AIStudioAgentLink).
        MainActor.assumeIsolated { AIStudioAgentLink.serveIfWanted() }
        // Preview files only live for one session.
        try? FileManager.default.removeItem(at: previewDirectory)
        // LoRA links: the saved keys (Models window), read only when a site asks for one.
        LoRASources.tokenProvider = { host in
            let env = ProcessInfo.processInfo.environment
            switch host {
            case .civitai: return SavedToken.civitai.read() ?? env["CIVITAI_TOKEN"]
            case .huggingface: return SavedToken.huggingFace.read() ?? env["HF_TOKEN"]
            case .direct: return nil
            }
        }
        // This Mac: the local server for llama.cpp models, started when uv, its sources and llama.cpp are all here
        // (cheap: no model loads until a chat asks for one). Otherwise the first refresh of This Mac starts it.
        MainActor.assumeIsolated {
            let local = LocalServer.shared
            if !ServerConnection.isAutomatedRun, local.available, local.llamaServer != nil {
                Task { await local.start() }
            }
        }
        // Smoke tests (AIStudioSmoke), set by the executable before launch.
        AppDelegate.launchHooks?()
        if let file = SmokeTest.argument("--install-links") {
            Task { @MainActor in
                await SmokeTest.waitForModel(store: true)
                let ok = await InstallLinks.run(AppDelegate.model!, file: file, server: SmokeTest.argument("--install-server"))
                exit(ok ? 0 : 1)
            }
        }
        if let link = SmokeTest.argument("--install-llm") {
            Task { @MainActor in
                await SmokeTest.waitForModel(store: true)
                let ok = await InstallLLM.run(AppDelegate.model!, link: link)
                exit(ok ? 0 : 1)
            }
        }
        // `--open <graph.json|png|mp4…>` opens a graph at launch; `--generate` also queues it, like pressing Generate.
        if let path = SmokeTest.argument("--open") {
            Task { @MainActor in
                await SmokeTest.waitForModel()
                let model = AppDelegate.model!
                let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath,
                              relativeTo: URL(fileURLWithPath: FileManager.default.currentDirectoryPath))
                guard model.open(url.standardizedFileURL, undoManager: nil) else { return }
                if CommandLine.arguments.contains("--generate") {
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    model.enqueue(undoManager: nil)
                }
            }
        }
        if let dir = SmokeTest.argument("--export-presets") {
            Task { @MainActor in
                await SmokeTest.waitForModel()
                let only = SmokeTest.argument("--only").map { Set($0.split(separator: ",").map(String.init)) }
                let ok = PresetExport.run(AppDelegate.model!, to: URL(fileURLWithPath: dir), only: only)
                exit(ok ? 0 : 1)
            }
        }
    }

    /// A headless run has no window; it ends with its own exit.
    package func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { !SmokeTest.headless }

    /// Open tabs and their unsaved changes come back on the next launch.
    package func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated {
            if let model = AppDelegate.model {
                for doc in model.chats + model.helperChats { model.chatsModel.flushOpenFiles(doc) }
                // A reply streaming in the background is stopped and saved (the tab's text stays).
                for doc in model.chats + model.helperChats {
                    if doc.isStreaming || doc.permission != nil || doc.question != nil || doc.plan != nil {
                        model.chatsModel.stopReply(doc)
                        model.chatsModel.saveChat(doc)
                    }
                }
                model.chats.forEach {
                    $0.jobs.stopAll()
                    model.chatsModel.closeTerminals($0)
                }
            }
            AppDelegate.model?.saveSession()
        }
        // MCP servers' processes stop with the app (a short wait).
        if let hub = MainActor.assumeIsolated({ AppDelegate.model?.chatsModel.mcpHub }) {
            let done = DispatchSemaphore(value: 0)
            Task.detached { await hub.shutdown(); done.signal() }
            _ = done.wait(timeout: .now() + 1)
        }
        ClaudeCode.shutdown()
        MainActor.assumeIsolated { LocalServer.shared.stop() }
    }
}

package struct AIStudioApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @State private var model: AppModel
    @State private var store: ModelStore

    /// How the `claude` CLI is launched for Claude models (before the model catalog first looks for the binary).
    private static func configureClaude() {
        let env = ProcessInfo.processInfo.environment
        var launch = ClaudeLaunch.standard
        launch.binary = env["AISTUDIO_CLAUDE_BIN"].map { URL(fileURLWithPath: $0) }
        if ServerConnection.isAutomatedRun {  // smoke tests: a throwaway config folder
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("aistudio-claude-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
            launch.configDir = dir
            launch.workDir = dir.appendingPathComponent("work", isDirectory: true)
        }
        launch.token = { SavedToken.claude.read() ?? env["AISTUDIO_CLAUDE_TOKEN"] }
        ClaudeCode.configure(launch)
    }

    package init() {
        // The UI test fixture is a standalone window with none of the app's state: it takes over before anything loads.
        if CommandLine.arguments.contains("--ui-fixture") { UIFixture.run() }
        // An install from before the rename keeps its folders and settings; this runs before either is read.
        LegacyMigration.run()
        Self.configureClaude()
        // JetBrains Mono, the design system's typeface, before any view draws.
        MGFonts.register()
        let model = AppModel()
        let store = ModelStore()
        // The UI-control pill ChatKit shows while the agent uses another app: a MetalGraphics tree in a panel.
        UIControlPillWindow.install()
        _model = State(initialValue: model)
        _store = State(initialValue: store)
        // Headless: no window will appear to hand the model over, so the launch hooks get it now.
        if SmokeTest.headless {
            model.store = store
            store.adopt(model.modelPath)
            AppDelegate.model = model
            if MetalGraphicsPreview.isEnabled { TabsBridge.current = TabsBridge(model: model) }
            SettingsBridge.current = SettingsBridge(model: model)
            AgentSettingsBridge.ensure(model: model)
            ModelsBridge.current = ModelsBridge(model: model, modelStore: store)
            ServersBridge.current = ServersBridge(model: model)
            QueueBridge.current = QueueBridge(model: model)
            PresetsBridge.current = PresetsBridge(model: model)
            AssetsBridge.current = AssetsBridge(model: model)
            WorkflowsBridge.current = WorkflowsBridge(model: model)
            SessionsBridge.current = SessionsBridge(model: model)
            LanguageModelsBridge.current = LanguageModelsBridge(model: model)
            CharactersBridge.current = CharactersBridge(model: model)
            PromptBuilderBridge.ensure(model: model)
            MoviesBridge.current = MoviesBridge(model: model)
            Objects3DBridge.current = Objects3DBridge(model: model)
            NodeLibraryBridge.current = NodeLibraryBridge(model: model)
            EditorBridge.current = EditorBridge(model: model)
            InspectorBridge.current = InspectorBridge(model: model)
            Viewer3DBridge.ensure(model: model)
            ResultsBridge.current = ResultsBridge(model: model)
            SheetsBridge.current = SheetsBridge(model: model)
            WelcomeBridge.current = WelcomeBridge(model: model)
            LibraryAddBridge.current = LibraryAddBridge(model: model)
            MainWindowBridge.ensure(model: model, modelStore: store)
        }
    }

    package var body: some Scene {
        Window("AIStudio", id: "main") {
            ContentView()
                .environment(model)
                .environment(store)
                .defaultAppStorage(MetalGraphicsPreview.appStorage)
                .mgRoot()
                .frame(minWidth: 1000, minHeight: 640)
                .onAppear {
                    AppDelegate.model = model
                    model.store = store
                    store.adopt(model.modelPath)
                    if MetalGraphicsPreview.isEnabled, TabsBridge.current == nil { TabsBridge.current = TabsBridge(model: model) }
                    if SettingsBridge.current == nil { SettingsBridge.current = SettingsBridge(model: model) }
                    AgentSettingsBridge.ensure(model: model)
                    if ModelsBridge.current == nil { ModelsBridge.current = ModelsBridge(model: model, modelStore: store) }
                    if ServersBridge.current == nil { ServersBridge.current = ServersBridge(model: model) }
                    if QueueBridge.current == nil { QueueBridge.current = QueueBridge(model: model) }
                    if PresetsBridge.current == nil { PresetsBridge.current = PresetsBridge(model: model) }
                    if AssetsBridge.current == nil { AssetsBridge.current = AssetsBridge(model: model) }
                    if WorkflowsBridge.current == nil { WorkflowsBridge.current = WorkflowsBridge(model: model) }
                    if SessionsBridge.current == nil { SessionsBridge.current = SessionsBridge(model: model) }
                    if LanguageModelsBridge.current == nil { LanguageModelsBridge.current = LanguageModelsBridge(model: model) }
                    if CharactersBridge.current == nil { CharactersBridge.current = CharactersBridge(model: model) }
                    PromptBuilderBridge.ensure(model: model)
                    if MoviesBridge.current == nil { MoviesBridge.current = MoviesBridge(model: model) }
                    if Objects3DBridge.current == nil { Objects3DBridge.current = Objects3DBridge(model: model) }
                    if NodeLibraryBridge.current == nil { NodeLibraryBridge.current = NodeLibraryBridge(model: model) }
                    if EditorBridge.current == nil { EditorBridge.current = EditorBridge(model: model) }
                    if InspectorBridge.current == nil { InspectorBridge.current = InspectorBridge(model: model) }
                    Viewer3DBridge.ensure(model: model)
                    if ResultsBridge.current == nil { ResultsBridge.current = ResultsBridge(model: model) }
                    if SheetsBridge.current == nil { SheetsBridge.current = SheetsBridge(model: model) }
                    if WelcomeBridge.current == nil { WelcomeBridge.current = WelcomeBridge(model: model) }
                    if LibraryAddBridge.current == nil { LibraryAddBridge.current = LibraryAddBridge(model: model) }
                }
        }
        .defaultSize(width: 1440, height: 900)
        .defaultLaunchBehavior(SmokeTest.headless ? .suppressed : .automatic)
        .windowStyle(.hiddenTitleBar)
        .commands { AppCommands(model: model) }

        Window("Models", id: "models") {
            ModelsWindow()
                .mgWindow("Models")
                .environment(model)
                .environment(store)
                .mgRoot()
        }
        .defaultSize(width: 680, height: 720)
        .windowStyle(.hiddenTitleBar)

        Window("Prompt Builder", id: "prompt-builder") {
            PromptBuilderWindow()
                .mgWindow("Prompt Builder")
                .environment(model)
                .environment(store)
                .mgRoot()
        }
        .defaultSize(width: 1000, height: 720)
        .windowStyle(.hiddenTitleBar)

        Settings {
            SettingsWindowHost()
                .mgWindow("Settings")
                .environment(model)
                .environment(store)
                .mgRoot()
        }
    }
}

struct AppCommands: Commands {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow
    @AppStorage("wireStyle", store: AppDefaults.shared) private var wireStyle = WireStyle.rightAngle.rawValue
    @AppStorage("showModelWires", store: AppDefaults.shared) private var showModelWires = false
    @AppStorage("showMinimap", store: AppDefaults.shared) private var showMinimap = true
    @AppStorage("snapToGrid", store: AppDefaults.shared) private var snapToGrid = true
    @AppStorage("appearance", store: AppDefaults.shared) private var appearance = MGAppearance.system.rawValue
    @AppStorage("sidebarOpen", store: AppDefaults.shared) private var sidebarOpen = true

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Workflow from Preset…") { model.showPresetGallery = true }
                .keyboardShortcut("n")
            Button("New Blank Workflow") { model.newTab() }
                .keyboardShortcut("t")
            Button("New Chat") { model.chatsModel.newChat() }
                .keyboardShortcut("n", modifiers: [.command, .option])
            Button("New Character Chat…") { model.showCharacterGallery = true }
                .keyboardShortcut("n", modifiers: [.command, .control, .option])
            Button("New Coding Chat…") { model.chatsModel.chooseProjectAndChat() }
                .keyboardShortcut("n", modifiers: [.command, .option, .shift])
            Button("New Prompt Chat") { model.newPromptChat() }
                .keyboardShortcut("p", modifiers: [.command, .control, .option])
            Button("New Movie") { model.moviesModel.newMovie() }
                .keyboardShortcut("n", modifiers: [.command, .control])
            Button("New 3D Object") { model.objects3D.newObject3D() }
            Button("Open…") { Self.openPanel(model: model) }
                .keyboardShortcut("o")
            Divider()
            Button(model.welcomeInFront ? "Close" : model.activeMovie != nil ? "Close Movie" : model.activeObject != nil ? "Close 3D Object" : model.activeChat == nil ? "Close Workflow" : "Close Chat") {
                // With another window in front (Models, Settings), ⌘W closes that window: the main window's question
                // would open behind it.
                if let key = NSApp.keyWindow, key.identifier?.rawValue.hasPrefix("main") != true, key.styleMask.contains(.closable) {
                    key.performClose(nil)
                } else if model.welcomeInFront {
                    // Nothing to close: the workflow behind the page isn't in sight.
                } else if let movie = model.activeMovie { model.moviesModel.closeMovie(movie.id)
                } else if let object = model.activeObject { model.objects3D.closeObject3D(object.id)
                } else if let chat = model.activeChat { model.chatsModel.closeChat(chat.id) } else { TabCommands.close(model.active, model: model) }
            }
            .keyboardShortcut("w")
        }
        CommandGroup(replacing: .saveItem) {
            Button("Save") { TabCommands.save(model.active, model: model) }
                .keyboardShortcut("s")
            Button("Save As…") { TabCommands.saveAs(model.active, model: model) }
                .keyboardShortcut("s", modifiers: [.command, .shift])
            Button("Save as Preset…") { model.showSavePresetSheet = true }
        }
        // Each tab has its own undo history.
        CommandGroup(replacing: .undoRedo) {
            let _ = (model.undoRevision, model.activeTabID, model.activeChatID, model.welcomeInFront)
            if model.activeChat != nil || model.welcomeInFront {
                // A chat or the welcome page in front: its text field's own undo.
                Button("Undo") { NSApp.sendAction(Selector(("undo:")), to: nil, from: nil) }
                    .keyboardShortcut("z")
                Button("Redo") { NSApp.sendAction(Selector(("redo:")), to: nil, from: nil) }
                    .keyboardShortcut("z", modifiers: [.command, .shift])
            } else {
                Button(model.activeUndoManager.canUndo ? "Undo \(model.activeUndoManager.undoActionName)" : "Undo") {
                    model.activeUndoManager.undo()
                }
                .keyboardShortcut("z")
                .disabled(!model.activeUndoManager.canUndo)
                Button(model.activeUndoManager.canRedo ? "Redo \(model.activeUndoManager.redoActionName)" : "Redo") {
                    model.activeUndoManager.redo()
                }
                .keyboardShortcut("z", modifiers: [.command, .shift])
                .disabled(!model.activeUndoManager.canRedo)
            }
        }
        CommandGroup(after: .pasteboard) {
            Divider()
            // A file's selected lines (with their path and numbers) or a passage of the chat, into the quote bar.
            Button("Reply with Selection") { model.replyWithSelection() }
                .keyboardShortcut("l")
                .disabled(model.activeChat == nil)
        }
        CommandMenu("Generate") {
            Button("Queue Workflow") { model.enqueue(undoManager: model.activeUndoManager) }
                .keyboardShortcut(.return, modifiers: .command)
            // With a chat in front that's replying, ⌘. stops the reply (like esc in its field); else the workflow run.
            let reply = model.activeChat.flatMap { $0.isStreaming ? $0 : nil }
            Button(reply != nil ? "Stop Reply" : "Cancel Current") {
                if let reply { model.chatsModel.stopReply(reply) } else { model.cancelCurrent() }
            }
                .keyboardShortcut(".", modifiers: .command)
                .disabled(reply == nil && !model.isRunning)
            Button("Cancel All") { model.cancelAll() }
                .keyboardShortcut(".", modifiers: [.command, .shift])
            Divider()
            Button("Models…") { openWindow(id: "models") }
                .keyboardShortcut("m", modifiers: [.command, .shift])
            Button("Prompt Builder…") { openWindow(id: "prompt-builder") }
                .keyboardShortcut("p", modifiers: [.command, .option])
            Button("Load Model Now") { model.preloadModel() }
            Button("Unload Models") { model.unloadModels() }
        }
        CommandMenu("Graph") {
            let undo = model.activeUndoManager
            Button("Add Node…") {
                model.pendingWire = nil
                model.paletteLocation = nil
                model.showPalette = true
            }
            .keyboardShortcut("k")
            Menu("Add to Workflow") { MGNativeMenuItems(model.addToWorkflowItems()) }
            Divider()
            Button(model.selection.count > 1 ? "Arrange Selection" : "Arrange Graph") {
                model.arrange(selectionOnly: model.selection.count > 1, undoManager: undo)
            }
            .keyboardShortcut("l", modifiers: [.command, .shift])
            Menu("Align") {
                MGNativeMenuItems(MenuEntry.alignItems(count: model.selection.count) { model.alignSelection($0, undoManager: undo) })
            }
            Button(model.selectionAllCollapsed ? "Expand Node" : "Collapse Node") {
                model.toggleCollapsed(model.selection, undoManager: undo)
            }
            .keyboardShortcut("c", modifiers: .option)
            .disabled(model.selection.isEmpty)
            Toggle("Snap to Grid", isOn: $snapToGrid)
            Divider()
            Button("Copy Nodes") { model.copySelection() }
                .disabled(model.selection.isEmpty)
            Button("Cut Nodes") { model.cutSelection(undoManager: undo) }
                .disabled(model.selection.isEmpty)
            Button("Paste Nodes") { model.paste(undoManager: undo) }
            Button("Paste Nodes with Connections") { model.paste(keepExternalLinks: true, undoManager: undo) }
                .keyboardShortcut("v", modifiers: [.command, .shift])
            Button("Duplicate") { model.duplicateSelection(undoManager: undo) }
                .keyboardShortcut("d")
                .disabled(model.selection.isEmpty)
            Button("Group Selection") { model.groupSelection(undoManager: undo) }
                .keyboardShortcut("g")
                .disabled(model.selection.isEmpty)
            Button("Collapse to Subgraph") { model.collapseSelection(undoManager: undo) }
                .keyboardShortcut("g", modifiers: [.command, .option])
                .disabled(model.selection.isEmpty)
            Button("Expand Subgraph") {
                if let id = model.selection.first { model.expandSubgraph(id, undoManager: undo) }
            }
            .keyboardShortcut("g", modifiers: [.command, .shift])
            .disabled(model.selection.count != 1
                      || model.editorGraph[model.selection.first!]?.type != "Subgraph")
            Button("Exit Subgraph") { model.exitSubgraph() }
                .keyboardShortcut(.upArrow, modifiers: .command)
                .disabled(model.editingPath.isEmpty)
        }
        CommandGroup(after: .toolbar) {
            Button(sidebarOpen ? "Hide Sidebar" : "Show Sidebar") { sidebarOpen.toggle() }
                .keyboardShortcut("s", modifiers: [.command, .control])
            Button(model.showResultsPane ? "Hide Results Pane" : "Show Results Pane") { model.showResultsPane.toggle() }
                .keyboardShortcut("r", modifiers: [.command, .option])
            Button(model.showHelper ? "Hide Graph Helper" : "Show Graph Helper") { model.showHelper.toggle() }
                .keyboardShortcut("h", modifiers: [.command, .shift])
            Button("Open Result in Viewer") { model.openViewer() }
                .keyboardShortcut("y")
                .disabled(model.displayedResult == nil)
            Button(model.activeChat.map(model.chatsModel.sidePanelShown) == true ? "Hide Side Panel" : "Show Side Panel") {
                if let chat = model.activeChat { model.chatsModel.toggleSidePanel(chat) }
            }
            .keyboardShortcut("s", modifiers: [.command, .option])
            .disabled(model.activeChat?.isCoding != true)
            Button(model.activeChat?.sidePanel == .files ? "Hide Files" : "Show Files") {
                if let chat = model.activeChat { model.chatsModel.toggleSidePanel(chat, .files) }
            }
            .keyboardShortcut("e", modifiers: [.command, .shift])
            .disabled(model.activeChat?.isCoding != true)
            Button(model.activeChat?.changesOpen == true ? "Hide Changes" : "Show Changes") {
                if let chat = model.activeChat { model.chatsModel.toggleChanges(chat) }
            }
            .keyboardShortcut("d", modifiers: [.command, .shift])
            .disabled(model.activeChat?.isCoding != true)
            Button(model.activeChat?.sidePanel == .plans ? "Hide Plans" : "Show Plans") {
                if let chat = model.activeChat { model.chatsModel.toggleSidePanel(chat, .plans) }
            }
            .keyboardShortcut("p", modifiers: [.command, .shift])
            .disabled(model.activeChat?.isCoding != true)
            Button(model.activeChat?.sidePanel == .web ? "Hide Browser" : "Show Browser") {
                if let chat = model.activeChat { model.chatsModel.toggleSidePanel(chat, .web) }
            }
            .keyboardShortcut("b", modifiers: [.command, .shift])
            .disabled(model.activeChat?.isCoding != true)
            Button("Terminal") {
                if let chat = model.activeChat { model.chatsModel.toggleTerminal(chat) }
            }
            .keyboardShortcut("`", modifiers: .control)
            .disabled(model.activeChat?.isCoding != true)
            // (The chat view has the same shortcut, so it also works in the Studio agent's panel.)
            Toggle("Show Every Step", isOn: Binding(
                get: { model.activeChat?.transcript.showAllSteps == true },
                set: { on in model.activeChat?.transcript.showAllSteps = on ? true : nil }))
                .keyboardShortcut("o", modifiers: .control)
                .disabled(model.activeChat?.isAgent != true)
            Divider()
            Picker("Appearance", selection: $appearance) {
                ForEach(MGAppearance.allCases) { Text($0.title).tag($0.rawValue) }
            }
            Picker("Wire Style", selection: $wireStyle) {
                ForEach(WireStyle.allCases) { Text($0.title).tag($0.rawValue) }
            }
            Toggle("Show Model Wires", isOn: $showModelWires)
                .keyboardShortcut("m", modifiers: [.command, .option])
            Toggle("Show Minimap", isOn: $showMinimap)
            Divider()
            Button("Switch to Last Used") { model.switchToPrevious() }
                .keyboardShortcut(.tab, modifiers: .control)
            Button("Show Next Open Item") { model.selectOpenItem(offset: 1) }
                .keyboardShortcut("]", modifiers: [.command, .shift])
            Button("Show Previous Open Item") { model.selectOpenItem(offset: -1) }
                .keyboardShortcut("[", modifiers: [.command, .shift])
            Divider()
        }
        // The open workflows and recent chats, ⌘1–⌘9, as the sidebar has no tabs.
        CommandGroup(before: .windowList) {
            Button("Studio Agent") { model.studio.toggle() }
                .keyboardShortcut("a", modifiers: [.command, .option])
            Toggle("Welcome", isOn: Binding(get: { model.welcomeInFront }, set: { _ in model.showWelcome() }))
                .keyboardShortcut("0", modifiers: .command)
            Divider()
            let items = model.windowMenuItems
            ForEach(Array(items.enumerated()), id: \.offset) { i, item in
                Toggle(model.title(of: item), isOn: Binding(get: { item == model.frontItem }, set: { _ in model.show(item) }))
                    .keyboardShortcut(KeyEquivalent(Character(String(i + 1))), modifiers: .command)
            }
            if !items.isEmpty { Divider() }
        }
    }

    static let openableTypes: [UTType] = [.json, .png, .mpeg4Movie, .quickTimeMovie, .wav, .mpeg4Audio]

    /// File › Open: the workflow library in the app's picker (Finder for anywhere else).
    @MainActor static func openPanel(model: AppModel) {
        let message = "Open a workflow, or a PNG, video or sound made by AIStudio to restore its graph."
        model.chooseFile(
            title: "Open", message: message,
            roots: [FilePickerRoot(title: "Workflows", url: model.library.workflows),
                    FilePickerRoot(title: "Output", url: URL(fileURLWithPath: model.outputDirectory))],
            mode: .open(types: openableTypes, multiple: true),
            finder: {
                let panel = NSOpenPanel()
                panel.allowedContentTypes = openableTypes
                panel.allowsMultipleSelection = true
                panel.directoryURL = model.library.workflows
                panel.message = message
                return panel.runModal() == .OK ? panel.urls : nil
            },
            onChoose: { urls in for url in urls { model.open(url) } })
    }
}

extension AppModel {
    /// Edit ▸ Reply with Selection (⌘L) and `code.reply`: the selection into the quote bar of the chat in front. An
    /// AppKit text view's passage when one has the keys (`ChatQuoting`); else the code editor's selected lines, as its
    /// header's Reply; else, for the key, the focused element of the window's tree takes ⌘L itself (the code editor
    /// quotes the caret's line). False when nothing was replied with.
    @discardableResult
    package func replyWithSelection() -> Bool {
        let responder = NSApp.keyWindow?.firstResponder
        if responder is NSTextView {
            ChatQuoting.replyToFocusedSelection()
            return true
        }
        if let lines = self.selectedCodeLines() {
            lines.buffer.reply()
            return true
        }
        // The menu has the key before the window's tree: hand it on.
        if let event = NSApp.currentEvent, event.type == .keyDown, let view = responder as? NSView {
            view.keyDown(with: event)
        }
        return false
    }

    /// The code editor's file with lines selected, in the chat in front with the editor on screen (the Files pane or
    /// the editor expanded): what Reply quotes.
    package func selectedCodeLines() -> (path: String, buffer: FileBuffer)? {
        guard let doc = self.activeChat, ChatQuoting.active, doc.sidePanel == .files || doc.editorExpanded,
              let rel = doc.openFiles.list.active, let buffer = doc.openFiles.buffers[rel], buffer.selection.length > 0
        else { return nil }
        return (rel, buffer)
    }
}
