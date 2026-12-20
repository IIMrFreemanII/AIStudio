import AIStudioLibrary
import AppKit
import Foundation
import MetalGraphicsLib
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

    /// The window's bridge, made the first time its host is: before its tree, which takes the hosting views.
    @discardableResult package static func ensure(model: AppModel, modelStore: ModelStore) -> MainWindowBridge {
        if let current { return current }
        let bridge = MainWindowBridge(model: model, modelStore: modelStore)
        current = bridge
        return bridge
    }

    package init(model: AppModel, modelStore: ModelStore, store: MainWindowStore = .shared) {
        self.model = model
        self.store = store
        let views = MainWindowHosting.views(model: model, store: modelStore)
        store.setHosts(centre: NativeViewHost(views.centre, label: "Centre"),
                       helper: NativeViewHost(views.helper, label: "Graph Helper"),
                       sidebar: NativeViewHost(views.sidebar, label: "Sidebar panel"))
        ResultsStore.shared.model3D = NativeViewHost(views.result3D, label: "3D model")
        ResultsStore.shared.viewer3D = NativeViewHost(views.viewer3D, label: "3D model in the viewer")
        store.setActions(perform: { [weak self] action in self?.perform(action) })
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
            var workflow = true, welcome = false, results = true, expanded = false, helper = false
            var running = "", error = "", queued = 0, servers = false
        }
        let state = withObservationTracking { () -> State in
            var s = State()
            s.welcome = model.welcomeInFront
            s.workflow = model.workflowInFront
            s.results = model.showResultsPane
            s.expanded = model.resultsHaveContent(model.active)
            s.helper = s.workflow && ((model.promptDock.map { $0.workflowID == model.activeTabID } ?? false) || model.showHelper)
            s.running = self.runStatus(model)
            s.error = model.lastError ?? ""
            s.queued = model.pendingCount + (model.isRunning ? 1 : 0)
            s.servers = model.showServersPanel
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
        self.mirroring = true
        defer { self.mirroring = false }
        put(self.window, \.workflowInFront, state.workflow)
        put(self.window, \.resultsShown, state.results)
        put(self.window, \.resultsExpanded, state.expanded)
        put(self.window, \.helperShown, state.helper)
        put(self.window, \.inspectorShown, state.workflow && (d.object(forKey: "showInspector") as? Bool ?? true))
        put(self.window, \.sidebarOpen, open)
        put(self.window, \.panel, panel.rawValue)
        put(self.window, \.swiftUIPanel, panel.isSwiftUI)
        put(self.window, \.sidebarWidth, Float(d.object(forKey: "sidebarWidth") as? Double ?? 270))
        put(self.window, \.inspectorWidth, Float(d.object(forKey: "inspectorWidth") as? Double ?? 330))
        put(self.window, \.helperWidth, Float(d.object(forKey: "helperWidth") as? Double ?? 380))
        put(self.window, \.resultsHeight, Float(d.object(forKey: "resultsHeight") as? Double ?? 280))
        put(self.window, \.runStatus, state.running)
        put(self.window, \.error, state.error)
        self.updateRail(panel: panel, open: open, welcome: state.welcome, queued: state.queued)
        // A panel the tree shows for the first time looks at its files, as its host's onAppear did.
        if open, self.shownPanel != panel.rawValue {
            self.shownPanel = panel.rawValue
            if panel == .assets { AssetsBridge.current?.appeared() }
            if panel == .workflows { WorkflowsBridge.current?.appeared() }
        }
        if !open { self.shownPanel = nil }
    }

    /// Home, then the panels the rail shows (the MetalGraphics preview only while it is on).
    private func updateRail(panel: MainPanel, open: Bool, welcome: Bool, queued: Int) {
        var ids = ["home"]
        ids += MainPanel.allCases.filter { $0 != .metalGraphics || MetalGraphicsPreview.isEnabled }.map(\.rawValue)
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
        var names: Set<String> = ["sidebar-rail", "app-sidebar"]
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
            for url in urls { _ = model.open(url) }
        }
    }
}
