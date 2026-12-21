import AIStudioLibrary
import AppKit
import ChatKit
import ClaudeEngine
import Foundation
import GraphRuntime
import MetalGraphicsLib
import MGSurfaces
import MLXDiffusionCore
import NodesRemote
import Observation

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// Keeps `SettingsModel` in step with the app's settings, on main, and applies the Settings window's General tab's
/// edits back (the migration plan's state bridge, §1). The truth stays where it was: `AppDefaults` for the
/// appearance, the graph editor and the assistant's prompts, `AppModel` for the folders, the memory budget and the
/// styles, `LocalServer` and Claude Code's install for what they report.
@MainActor
package final class SettingsBridge {
    /// The bridge of the window's model, made when the window hands its model over.
    package static var current: SettingsBridge?

    private weak var model: AppModel?
    private let store: SettingsStore
    private var settings: SettingsModel { self.store.model }
    private var watcher: ModelWatcher?
    private var styleWatchers: [ModelWatcher] = []
    private var defaultsObserver: (any NSObjectProtocol)?
    /// Set while the bridge writes the model, so those writes are not taken for the tree's edits.
    private var mirroring = false

    package init(model: AppModel, store: SettingsStore = .shared) {
        self.model = model
        self.store = store
        store.setActions(
            perform: { [weak self] action in self?.perform(action) },
            removeStyle: { [weak self] index in self?.removeStyle(at: index) }
        )
        let watcher = ModelWatcher { [weak self] in self?.apply() }
        store.model.__observers(named: "*").add(watcher, token: 0)
        self.watcher = watcher
        self.defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: AppDefaults.shared, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.mirrorDefaults() } }
        self.settings.enhanceDefault = PromptAssistant.enhanceSystem
        self.settings.editDefault = PromptAssistant.editSystem
        self.settings.describeDefault = PromptAssistant.describeSystem
        self.settings.memoryTotalGB = Double(ProcessInfo.processInfo.physicalMemory) / 1e9
        self.mirrorDefaults()
        self.mirrorModel()
        self.mirrorServer()
        Task { await self.checkClaude() }
    }

    // MARK: Into the model

    private func mirror(_ body: () -> Void) {
        self.mirroring = true
        body()
        self.mirroring = false
    }

    /// The settings `AppDefaults` holds.
    private func mirrorDefaults() {
        let d = AppDefaults.shared
        let library = self.model?.library.root.path ?? ""
        let next = d.string(forKey: "libraryRoot") ?? ""
        self.mirror {
            self.settings.appearance = d.string(forKey: "appearance") ?? "system"
            self.settings.wireStyle = d.string(forKey: "wireStyle") ?? WireStyle.rightAngle.rawValue
            self.settings.showModelWires = d.object(forKey: "showModelWires") as? Bool ?? false
            self.settings.snapToGrid = d.object(forKey: "snapToGrid") as? Bool ?? true
            self.settings.showMinimap = d.object(forKey: "showMinimap") as? Bool ?? true
            self.settings.metalGraphicsChat = d.bool(forKey: ChatBridge.flagKey)
            self.settings.libraryPath = library
            self.settings.libraryNext = next.isEmpty || next == library ? "" : next
            self.settings.enhancePrompt = d.string(forKey: AppModel.assistantDefaultsKey("enhance")) ?? ""
            self.settings.editPrompt = d.string(forKey: AppModel.assistantDefaultsKey("edit")) ?? ""
            self.settings.describePrompt = d.string(forKey: AppModel.assistantDefaultsKey("describe")) ?? ""
            self.settings.claudeTokenSaved = SavedToken.claude.isSaved
        }
    }

    /// The settings `AppModel` holds, again on the next change to any of them.
    private func mirrorModel() {
        guard let model else { return }
        let (modelPath, output, budget, styles, memory) = withObservationTracking {
            (model.modelPath, model.outputDirectory, model.memoryBudget, model.styles, Self.macMemory(model))
        } onChange: { [weak self] in
            Task { @MainActor in self?.mirrorModel() }
        }
        self.mirror {
            self.settings.modelPath = modelPath
            self.settings.outputDirectory = output
            self.settings.memoryBudget = budget
            self.settings.macMemory = memory
        }
        let shown = self.store.styles.map { PromptStyle(name: $0.name, template: $0.template) }
        if shown != styles { self.setStyleItems(styles) }
    }

    /// What `LocalServer` reports, again on its next change.
    private func mirrorServer() {
        let server = LocalServer.shared
        let (state, available, uv, commit, llama, logURL, models) = withObservationTracking {
            (server.state, server.available, server.uvPath, server.llamaCommit, server.llamaServer, server.logURL,
             server.modelsDir)
        } onChange: { [weak self] in
            Task { @MainActor in self?.mirrorServer() }
        }
        let script = Bundle.main.resourceURL?.appendingPathComponent("build-llama.sh")
        self.mirror {
            switch state {
            case .stopped:
                self.settings.serverState = "stopped"
                self.settings.serverStatus = "Stopped"
            case .starting:
                self.settings.serverState = "starting"
                self.settings.serverStatus = "Starting…"
            case .running(let port):
                self.settings.serverState = "running"
                self.settings.serverStatus = "Running on port \(port)"
            case .failed(let message):
                self.settings.serverState = "failed"
                self.settings.serverStatus = message
            }
            self.settings.serverAvailable = available
            self.settings.serverLogExists = FileManager.default.fileExists(atPath: logURL.path)
            self.settings.uvPath = uv?.path ?? ""
            self.settings.llamaCommit = llama != nil ? commit.map { String($0.prefix(7)) } ?? "" : ""
            self.settings.llamaScriptBundled = script.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
            self.settings.modelsFolder = models.path
        }
    }

    private static func macMemory(_ model: AppModel) -> String {
        guard let h = model.llm.listings[LocalMacSource.serverID]?.host else { return "—" }
        return String(format: "%@ · %.1f GB, %.1f GB for models", h.name, h.memoryGB, h.gpuGB)
    }

    /// Claude Code's install and version, read off main.
    private func checkClaude() async {
        let cli = ClaudeCode.cli
        var version = ""
        var outdated = false
        if cli != nil {
            let (v, problem) = await Task.detached { () -> (String?, Bool) in
                ClaudeCode.recheckVersion()
                return (ClaudeCode.installedVersion(), ClaudeCode.versionProblem() != nil)
            }.value
            outdated = problem
            if let v { version = outdated ? "\(v): too old, Claude chats need \(ClaudeCode.minimumVersion) or newer" : v }
        }
        self.mirror {
            self.settings.claudePath = cli?.path ?? ""
            self.settings.claudeVersion = version
            self.settings.claudeOutdated = outdated
            self.settings.claudeTokenSaved = SavedToken.claude.isSaved
        }
    }

    /// New items for `styles`, each watched for its row's edits.
    private func setStyleItems(_ styles: [PromptStyle]) {
        for w in self.styleWatchers { w.detach() }
        let items = styles.map { PromptStyleItem(name: $0.name, template: $0.template) }
        self.styleWatchers = items.map { item in
            let w = ModelWatcher { [weak self] in self?.applyStyles() }
            item.__observers(named: "*").add(w, token: 0)
            w.detachment = { item.__observers(named: "*").remove(w) }
            return w
        }
        self.store.setStyles(items)
    }

    // MARK: Out of the model: the tree's edits

    /// Applies what the tree changed in the model to the app. A value equal to the app's changes nothing.
    private func apply() {
        guard !self.mirroring, let model else { return }
        let d = AppDefaults.shared
        let s = self.settings
        func set(_ value: Any, _ key: String) {
            if (d.object(forKey: key) as? NSObject) != (value as? NSObject) { d.set(value, forKey: key) }
        }
        set(s.appearance, "appearance")
        set(s.wireStyle, "wireStyle")
        set(s.showModelWires, "showModelWires")
        set(s.snapToGrid, "snapToGrid")
        set(s.showMinimap, "showMinimap")
        set(s.metalGraphicsChat, ChatBridge.flagKey)
        for (key, text) in [("enhance", s.enhancePrompt), ("edit", s.editPrompt), ("describe", s.describePrompt)] {
            let stored = d.string(forKey: AppModel.assistantDefaultsKey(key)) ?? ""
            if stored != text { d.set(text, forKey: AppModel.assistantDefaultsKey(key)) }
        }
        let budget = (s.memoryBudget * 20).rounded() / 20
        if abs(model.memoryBudget - budget) > 1e-9 { model.memoryBudget = budget }
    }

    /// A row's edit of a style's name or template.
    private func applyStyles() {
        guard let model else { return }
        let styles = self.store.styles.map { PromptStyle(name: $0.name, template: $0.template) }
        if styles != model.styles { model.styles = styles }
    }

    /// What a style row's Remove does.
    package func removeStyle(at index: Int) {
        guard let model, model.styles.indices.contains(index) else { return }
        model.styles.remove(at: index)
    }

    // MARK: Actions: the buttons

    package func perform(_ action: SettingsAction) {
        guard let model else { return }
        switch action {
        case .showLibrary: NSWorkspace.shared.open(model.library.root)
        case .changeLibrary:
            if let url = Self.chooseFolder("Choose the folder for your workflows and presets (used from the next launch).",
                                           creates: true) {
                self.setLibrary(url.path)
            }
        case .chooseModelFolder:
            if let url = Self.chooseFolder(nil, creates: false) { self.setModelFolder(url.path) }
        case .chooseOutputFolder:
            if let url = Self.chooseFolder(nil, creates: true) { self.setOutputFolder(url.path) }
        case .checkClaude: Task { await self.checkClaude() }
        case .updateClaude:
            if let cli = ClaudeCode.cli {
                Self.openInTerminal(cli, "update", then: "Reopen Settings › General › Claude to check the new version.")
            }
        case .getClaude: if let url = URL(string: "https://claude.com/claude-code") { NSWorkspace.shared.open(url) }
        case .saveClaudeToken:
            let token = self.settings.claudeTokenDraft.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !token.isEmpty else { return }
            SavedToken.claude.save(token)
            self.mirror {
                self.settings.claudeTokenDraft = ""
                self.settings.claudeTokenSaved = SavedToken.claude.isSaved
            }
        case .removeClaudeToken:
            SavedToken.claude.delete()
            self.mirror { self.settings.claudeTokenSaved = SavedToken.claude.isSaved }
        case .getClaudeToken:
            if let cli = ClaudeCode.cli {
                Self.openInTerminal(cli, "setup-token", then: "Copy the token above into AIStudio › Settings › General › Claude.")
            }
        case .startServer: Task { await LocalServer.shared.start() }
        case .stopServer: LocalServer.shared.stop()
        case .restartServer: Task { await LocalServer.shared.restart() }
        case .showServerLog: NSWorkspace.shared.open(LocalServer.shared.logURL)
        case .getUV:
            if let url = URL(string: "https://docs.astral.sh/uv/getting-started/installation/") { NSWorkspace.shared.open(url) }
        case .buildLlama:
            if let script = Bundle.main.resourceURL?.appendingPathComponent("build-llama.sh") {
                Self.openScriptInTerminal(script)
            }
        case .recheckServer: LocalServer.shared.recheck()
        case .showModelsFolder:
            let dir = LocalServer.shared.modelsDir
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            NSWorkspace.shared.activateFileViewerSelecting([dir])
        case .addStyle: self.addStyle()
        case .restoreStyles: model.styles = PromptStyle.builtIn
        case .openWildcards:
            try? FileManager.default.createDirectory(at: AppModel.wildcardDirectory, withIntermediateDirectories: true)
            NSWorkspace.shared.open(AppModel.wildcardDirectory)
        }
    }

    /// What Change Library… does with the folder chosen: used from the next launch.
    package func setLibrary(_ path: String) {
        AppDefaults.shared.set(path, forKey: "libraryRoot")
        self.mirrorDefaults()
    }

    /// What Choose Qwen-Image Folder… does: one undo step on the open workflow.
    package func setModelFolder(_ path: String) {
        guard let model else { return }
        model.applyModelPath(path, undoManager: model.activeUndoManager)
        // Shown at once, so a command's result has it; the observation's own update follows.
        self.mirror { self.settings.modelPath = model.modelPath }
    }

    package func setOutputFolder(_ path: String) {
        guard let model else { return }
        model.outputDirectory = path
        self.mirror { self.settings.outputDirectory = model.outputDirectory }
    }

    /// Add Style: "New Style", "New Style 2"…, template "{prompt}, ".
    @discardableResult package func addStyle() -> String? {
        guard let model else { return nil }
        var name = "New Style"
        var n = 2
        while model.styles.contains(where: { $0.name == name }) { name = "New Style \(n)"; n += 1 }
        model.styles.append(PromptStyle(name: name, template: "{prompt}, "))
        return name
    }

    private static func chooseFolder(_ message: String?, creates: Bool) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = creates
        if let message { panel.message = message }
        return panel.runModal() == .OK ? panel.url : nil
    }

    /// A `.command` file that runs `claude <command>` in Terminal, then prints `hint`.
    static func openInTerminal(_ cli: URL, _ command: String, then hint: String) {
        let quoted = cli.path.replacingOccurrences(of: "'", with: "'\\''")
        Self.runInTerminal("aistudio-claude-\(command)", "'\(quoted)' \(command)\necho\necho \"\(hint)\"")
    }

    /// A `.command` file that runs the llama.cpp build script in Terminal.
    static func openScriptInTerminal(_ script: URL) {
        let quoted = script.path.replacingOccurrences(of: "'", with: "'\\''")
        Self.runInTerminal(
            "aistudio-build-llama",
            "/bin/bash '\(quoted)'\necho\necho \"Done. Return to AIStudio › Settings › General › This Mac and press Check Again.\""
        )
    }

    private static func runInTerminal(_ name: String, _ body: String) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(name).command")
        do {
            try "#!/bin/zsh\n\(body)\n".write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            NSWorkspace.shared.open(url)
        } catch {
            NSSound.beep()
        }
    }
}

/// Hears a `@Model`'s writes on main: an element no tree holds, subscribed to the model's observers from the main
/// thread, so a write from a window's tree reaches it in one posted message (`ModelObservers`).
final class ModelWatcher: UIElement {
    private let changed: () -> Void
    var detachment: (() -> Void)?

    init(_ changed: @escaping () -> Void) {
        self.changed = changed
        super.init()
    }

    override func __modelDidChange(_ token: Int, _ animated: Bool) { self.changed() }

    func detach() {
        self.detachment?()
        self.detachment = nil
    }
}
