import AIStudioLibrary
import AppKit
import Foundation
import MetalGraphicsLib
import MGChat
import MGStudios
import MGSurfaces
import Observation

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// Keeps the main window's tree (`MainWindowStore`) in step with the app, on main (docs/metalgraphics-migration-plan.md,
/// phase 4.7): what is in front, which columns show and how wide (the settings, `AppDefaults`), the rail, the running
/// job and the last error. A dragged column width is written back to the settings; a rail click, the run pill, the
/// error's ×, and files dropped on the window come back as actions.
@MainActor
package final class MainWindowBridge {
    package static var current: MainWindowBridge?

    private weak var model: AppModel?
    private let store: MainWindowStore
    private var window: MainWindowModel { self.store.model }
    private var watcher: ModelWatcher?
    private var defaultsObserver: NSObjectProtocol?
    private var mirroring = false
    private var mirrorPending = false
    private var shownPanel: String?
    private var anchorNames: Set<String> = []

    /// The window's bridge, made by `Bridges.install` at launch, before its tree.
    @discardableResult package static func ensure(model: AppModel, modelStore: ModelStore) -> MainWindowBridge {
        if let current { return current }
        let bridge = MainWindowBridge(model: model, modelStore: modelStore)
        current = bridge
        return bridge
    }

    package init(model: AppModel, modelStore: ModelStore, store: MainWindowStore = .shared) {
        self.model = model
        self.store = store
        // The sidebar panels of the modules above MGSurfaces.
        store.setPanel(MainPanel.chats.rawValue) { SessionsPanel(store: .shared) }
        store.setPanel(MainPanel.movies.rawValue) { MoviesPanel(store: .shared) }
        store.setPanel(MainPanel.objects.rawValue) { Objects3DPanel(store: .shared) }
        // What is in front instead of the workflow, drawn by the tree: the movie's and the 3D object's workspaces
        // (MGStudios).
        store.setCentre("movie") { MovieWorkspace(store: .shared) }
        store.setCentre("object3d") { Object3DWorkspace(store: .shared) }
        store.setPanel(MainPanel.servers.rawValue) { ServersTabsPanel(servers: .shared, store: .shared) }
        // The language models' sheets, which the window's tree presents (`LanguageModelsBridge` asks for them).
        store.setSheet(LanguageModelsBridge.addSheet) { LLMAddPanel(store: .shared) }
        store.setSheet(LanguageModelsBridge.settingsSheet) { LLMSettingsPanel(store: .shared) }
        // Sheets the window's tree presents itself, nested ones too: the character sheets (MGStudios).
        store.addSheetHost("characters") { CharacterSheets(store: .shared) }
        store.addSheetHost("promptBuilder") { PromptBuilderSheetHost(store: .sheet) }
        // A chat's own sheets (MGChat): Create Pull Request, Memory, Scheduled Prompts.
        store.addSheetHost("chat") { ChatSheets(store: .shared) }
        // The 3D viewers' viewports (the results pane's, the viewer's, the chats', a file's and the 3D objects').
        Viewer3DBridge.ensure(model: model)
        store.setActions(perform: { [weak self] action in self?.perform(action) })
        // The chats the tree draws (MGChat's `ChatSurface`s).
        ChatBridge.ensure(model: model)
        if ChatSheetsBridge.current == nil { ChatSheetsBridge.current = ChatSheetsBridge(model: model) }
        let watcher = ModelWatcher { [weak self] in self?.treeChanged() }
        store.model.__observers(named: "*").add(watcher, token: 0)
        self.watcher = watcher
        self.defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: AppDefaults.shared, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.scheduleMirror() } }
        self.mirror()
    }

    private func scheduleMirror() {
        guard !self.mirrorPending else { return }
        self.mirrorPending = true
        DispatchQueue.main.async {
            self.mirrorPending = false
            self.mirror()
        }
    }

    /// The window's state into the tree; again on any change to it.
    package func mirror() {
        guard let model else { return }
        let d = AppDefaults.shared
        struct State {
            var workflow = true, welcome = false, movie = false, object = false, results = true, expanded = false, helper = false
            var running = "", error = "", queued = 0, servers = false
            var title = "", subtitle = "", studio = false, memory = 0, isRunning = false, generate = "Generate"
            var loaded: [MainLoadedModel] = [], budget = "", target = "", targets: [MainRunTarget] = []
            var windowTitle = "", edited = false
        }
        let state = withObservationTracking { () -> State in
            var s = State()
            s.welcome = model.welcomeInFront
            s.workflow = model.workflowInFront
            s.movie = model.activeMovie != nil
            s.object = model.activeObject != nil
            s.results = model.showResultsPane
            s.expanded = model.resultsHaveContent(model.active)
            s.helper = s.workflow && ((model.promptDock.map { $0.workflowID == model.activeTabID } ?? false) || model.showHelper)
            s.running = self.runStatus(model)
            s.error = model.lastError ?? ""
            s.queued = model.pendingCount + (model.isRunning ? 1 : 0)
            s.servers = model.showServersPanel
            // The title bar: what is in front, and its state.
            s.title = model.welcomeInFront ? "Welcome" : model.activeMovie?.movie.title ?? model.activeObject?.project.name
                ?? model.activeChat?.title ?? model.active.name
            if let m = model.activeMovie { s.subtitle = m.stage.title }
            else if let o = model.activeObject { s.subtitle = o.job?.title ?? o.project.currentVersion.map { "v\($0.number)" } ?? "" }
            else { s.subtitle = model.workflowInFront && model.active.isDirty ? "Edited" : "" }
            // The window's own title (the Window menu, Mission Control): the workflow and its unsaved state.
            s.windowTitle = model.active.name + (model.active.isDirty ? " — Edited" : "")
            s.edited = model.active.isDirty
            s.studio = model.studio.isWorking
            s.memory = model.activeMemory
            s.isRunning = model.isRunning
            let verb = model.isRunning ? "Queue" : "Generate"
            s.generate = model.batchCount > 1 ? "\(verb) \(model.batchCount)" : verb
            s.loaded = model.loadedModels.map {
                MainLoadedModel(key: $0.key, title: "\($0.name) · " + String(format: "%.1f GB", Double($0.bytes) / 1e9), pinned: $0.pinned)
            }
            let total = Double(ProcessInfo.processInfo.physicalMemory)
            s.budget = String(format: "Budget %.0f GB (%.0f%% of RAM): Settings changes it", total * model.memoryBudget / 1e9, model.memoryBudget * 100)
            let current = model.active.backendID
            s.target = model.backendName(current)
            s.targets = [MainRunTarget(id: BackendID.local, name: "This Mac", checked: current == BackendID.local)]
                + model.connections.macServers.map { MainRunTarget(id: $0.id, name: $0.name, checked: current == $0.id) }
            return s
        } onChange: { [weak self] in
            Task { @MainActor in self?.scheduleMirror() }
        }
        if state.servers {
            d.set(SidebarPanel.servers.rawValue, forKey: "sidebarPanel")
            d.set(true, forKey: "sidebarOpen")
            model.showServersPanel = false
        }
        let panel = MainPanel(rawValue: d.string(forKey: "sidebarPanel") ?? "") ?? .workflows
        let open = d.object(forKey: "sidebarOpen") as? Bool ?? true
        if Windows.title(for: AIStudioShell.mainSceneID) != WindowTitle(title: state.windowTitle, edited: state.edited) {
            Windows.setTitle(state.windowTitle, edited: state.edited, for: AIStudioShell.mainSceneID)
        }
        self.mirroring = true
        defer { self.mirroring = false }
        put(self.window, \.workflowInFront, state.workflow)
        put(self.window, \.welcomeInFront, state.welcome)
        put(self.window, \.centre, state.movie ? "movie" : state.object ? "object3d" : "")
        put(self.window, \.resultsShown, state.results)
        put(self.window, \.resultsExpanded, state.expanded)
        put(self.window, \.helperShown, state.helper)
        put(self.window, \.inspectorShown, state.workflow && (d.object(forKey: "showInspector") as? Bool ?? true))
        put(self.window, \.sidebarOpen, open)
        put(self.window, \.panel, panel.rawValue)
        put(self.window, \.sidebarWidth, Float(d.object(forKey: "sidebarWidth") as? Double ?? 270))
        put(self.window, \.inspectorWidth, Float(d.object(forKey: "inspectorWidth") as? Double ?? 330))
        put(self.window, \.helperWidth, Float(d.object(forKey: "helperWidth") as? Double ?? 380))
        put(self.window, \.resultsHeight, Float(d.object(forKey: "resultsHeight") as? Double ?? 280))
        let total = Double(ProcessInfo.processInfo.physicalMemory), used = Double(state.memory)
        put(self.window, \.title, state.title)
        put(self.window, \.subtitle, state.subtitle)
        put(self.window, \.studioWorking, state.studio)
        put(self.window, \.memoryFraction, Float(min(used / total, 1)))
        // Binary GB, the way Macs are sold ("48 GB").
        put(self.window, \.memoryText, String(format: "%.1f of %.0f GB", used / 1_073_741_824, total / 1_073_741_824))
        put(self.window, \.memoryHelp, "MLX active memory: click for the loaded models")
        put(self.window, \.loadedModels, state.loaded)
        put(self.window, \.memoryBudget, state.budget)
        put(self.window, \.running, state.isRunning)
        put(self.window, \.generateTitle, state.generate)
        put(self.window, \.runTarget, state.target)
        put(self.window, \.runTargets, state.targets)
        put(self.window, \.runStatus, state.running)
        put(self.window, \.error, state.error)
        self.updateRail(panel: panel, open: open, welcome: state.welcome, queued: state.queued)
        // A panel the tree shows for the first time looks at its files, as its host's onAppear did.
        if open, self.shownPanel != panel.rawValue {
            self.shownPanel = panel.rawValue
            if panel == .assets { AssetsBridge.current?.appeared() }
            if panel == .workflows { WorkflowsBridge.current?.appeared() }
            if panel == .chats { SessionsBridge.current?.appeared() }
            if panel == .movies { MoviesBridge.current?.appeared() }
            if panel == .objects { Objects3DBridge.current?.appeared() }
            if panel == .servers {
                ServersBridge.current?.appeared()
                if ServersStore.shared.model.tab == ServersTab.languageModels.rawValue { LanguageModelsBridge.current?.appeared() }
            }
        }
        if !open { self.shownPanel = nil }
    }

    /// Home, then the panels the rail shows.
    private func updateRail(panel: MainPanel, open: Bool, welcome: Bool, queued: Int) {
        var ids = ["home"]
        ids += MainPanel.allCases.map(\.rawValue)
        var items: [RailItem] = []
        for id in ids {
            let item = self.store.railItem(id) ?? RailItem(id: id)
            if let p = MainPanel(rawValue: id) {
                put(item, \.title, p.title)
                if item.image.size == .zero { item.image = RailItem.symbol(p.symbol) }
                put(item, \.selected, open && p == panel)
                put(item, \.badge, p == .queue ? queued : 0)
            } else {
                put(item, \.title, "Welcome (⌘0)")
                if item.image.size == .zero { item.image = RailItem.symbol("house") }
                put(item, \.selected, welcome)
            }
            items.append(item)
        }
        self.store.setRail(items)
        self.updateAnchors(items)
    }

    // MARK: The Studio agent's anchors

    /// `sidebar-rail`, `app-sidebar` (while open), `rail-welcome` and `sidebar-tab:<panel>`: what the Studio agent
    /// and the smoke checks point at, as the SwiftUI rail's anchors were. Read when asked, from the tree's frames.
    private func updateAnchors(_ items: [RailItem]) {
        var names: Set<String> = ["sidebar-rail", "app-sidebar", "studio-agent-button", "generate-button", "results-button"]
        self.anchor("studio-agent-button") { [weak self] in self?.window.studioFrame }
        self.anchor("generate-button") { [weak self] in
            guard let self, self.window.workflowInFront else { return nil }
            return self.window.generateFrame
        }
        self.anchor("results-button") { [weak self] in
            guard let self, self.window.workflowInFront else { return nil }
            return self.window.resultsButtonFrame
        }
        self.anchor("sidebar-rail") { [weak self] in self?.window.railFrame }
        self.anchor("app-sidebar") { [weak self] in
            guard let self, self.window.sidebarOpen else { return nil }
            return self.window.sidebarFrame
        }
        for item in items {
            let name = item.id == "home" ? "rail-welcome" : "sidebar-tab:\(item.id)"
            names.insert(name)
            self.anchor(name) { [weak item] in item?.frame }
        }
        for gone in self.anchorNames.subtracting(names) { EditorAnchors.remove(gone) }
        self.anchorNames = names
    }

    private func anchor(_ name: String, _ frame: @escaping @MainActor () -> SIMD4<Float>?) {
        EditorAnchors.set(name, frame: {
            MainActor.assumeIsolated {
                guard let f = frame(), f.z > 0, f.w > 0, let view = EditorBridge.canvasView, let window = view.window else { return nil }
                let y = view.isFlipped ? CGFloat(f.y) : view.bounds.height - CGFloat(f.y + f.w)
                return window.convertToScreen(view.convert(CGRect(x: CGFloat(f.x), y: y, width: CGFloat(f.z), height: CGFloat(f.w)), to: nil))
            }
        }, window: { MainActor.assumeIsolated { EditorBridge.canvasView?.window } })
    }

    /// "Sampler · step 3 of 8 · +2 queued", "Other workflow · Starting…"; empty while nothing runs.
    private func runStatus(_ model: AppModel) -> String {
        guard model.isRunning else { return "" }
        let doc = model.document(id: model.runningDocID)
        var parts: [String] = []
        if let doc, doc.id != model.activeTabID { parts.append(doc.name) }
        let running = doc?.nodeStates.first { if case .running = $0.value { return true }; return false }
        if let (id, state) = running, case .running(let step, let total) = state {
            let name = model.displayName(flatID: id, in: doc)
            parts.append(total > 0 ? "\(name) · step \(step) of \(total)" : "\(name)…")
        } else {
            parts.append("Starting…")
        }
        if model.pendingCount > 0 { parts.append("+\(model.pendingCount) queued") }
        return parts.joined(separator: " · ")
    }

    /// The tree wrote: a column's width or the results' height (a handle's drag).
    private func treeChanged() {
        guard !self.mirroring else { return }
        let d = AppDefaults.shared
        func save(_ value: Float, _ key: String) {
            if (d.object(forKey: key) as? Double).map({ Float($0) }) != value { d.set(Double(value), forKey: key) }
        }
        save(self.window.sidebarWidth, "sidebarWidth")
        save(self.window.inspectorWidth, "inspectorWidth")
        save(self.window.helperWidth, "helperWidth")
        save(self.window.resultsHeight, "resultsHeight")
    }

    // MARK: Actions

    /// A rail icon, as the SwiftUI rail did: Home shows the welcome page; a panel opens the sidebar on it, and the
    /// one open hides it.
    package func rail(_ id: String) {
        guard let model else { return }
        if id == "home" { model.showWelcome(); return }
        guard let panel = MainPanel(rawValue: id) else { return }
        let d = AppDefaults.shared
        let open = d.object(forKey: "sidebarOpen") as? Bool ?? true
        if open && d.string(forKey: "sidebarPanel") == panel.rawValue {
            d.set(false, forKey: "sidebarOpen")
        } else {
            d.set(panel.rawValue, forKey: "sidebarPanel")
            d.set(true, forKey: "sidebarOpen")
        }
        self.mirror()
    }

    package func perform(_ action: MainWindowAction) {
        guard let model else { return }
        switch action {
        case .rail(let id): self.rail(id)
        case .showRunning:
            if let doc = model.document(id: model.runningDocID) { model.activate(doc.id) }
        case .dismissError: model.lastError = nil
        case .open(let urls):
            // A 3D object in front takes pictures and GLBs; the rest open as workflows.
            if Objects3DBridge.current?.drop(urls) == true { return }
            for url in urls { _ = model.open(url) }
        case .toggleSidebar:
            let d = AppDefaults.shared
            d.set(!(d.object(forKey: "sidebarOpen") as? Bool ?? true), forKey: "sidebarOpen")
        case .studio: model.studio.toggle()
        case .cancelRun: model.cancelCurrent()
        case .plot: SheetsBridge.current?.openPlot()
        case .generate: model.enqueue(undoManager: model.activeUndoManager)
        case .toggleResults: model.showResultsPane.toggle()
        case .toggleHelper: model.showHelper.toggle()
        case .toggleInspector:
            let d = AppDefaults.shared
            d.set(!(d.object(forKey: "showInspector") as? Bool ?? true), forKey: "showInspector")
        case .runOn(let id): model.active.backendID = id
        case .manageServers: model.showServersPanel = true
        case .unload(let key): model.unloadModel(key)
        case .answerAlert(let id, let button): model.windowAlerts.answer(id: id, button: button)
        }
    }
}
