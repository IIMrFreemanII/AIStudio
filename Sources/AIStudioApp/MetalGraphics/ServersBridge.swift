import AIStudioProtocol
import AppKit
import Foundation
import MetalGraphicsLib
import MGSurfaces
import NodesRemote
import Observation

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// The Servers panel's two tabs: the servers, and the GPU servers' language models (MGChat's `LanguageModelsPanel`).
package enum ServersTab: String, Sendable {
    case servers, languageModels
}

/// Keeps the sidebar's Servers panel (`ServersModel` and its rows) in step with the connection store and the active
/// tab's run target, on main, and does what the panel's buttons, menus and editor ask (the pattern `ModelsBridge`
/// follows). The truth stays in `ConnectionStore`. The tab switch is the tree's (`ServersModel.tab`).
@MainActor
package final class ServersBridge {
    /// The bridge of the window's model, made when the window hands its model over.
    package static var current: ServersBridge?

    /// The tab the panel shows; Language Models only while a GPU server is saved.
    package var tab: ServersTab {
        get { ServersTab(rawValue: self.servers.tab) ?? .servers }
        set {
            self.servers.tab = newValue.rawValue
            self.tabShown()
        }
    }

    private weak var model: AppModel?
    private let store: ServersStore
    private var servers: ServersModel { self.store.model }
    private var mirrorPending = false
    /// Set while the bridge writes the editor's fields, so those writes are not taken for the tree's edits.
    private var mirroring = false
    private var watcher: ModelWatcher?
    /// The server the editor holds: a new one keeps its id from Add to Save.
    private var editing = ServerConnection(name: "", baseURL: "http://")
    /// The tab last shown: Language Models asks the servers for their models when it comes on screen.
    private var shownTab = "servers"

    package init(model: AppModel, store: ServersStore = .shared) {
        self.model = model
        self.store = store
        store.setActions(perform: { [weak self] action in _ = self?.perform(action) })
        let watcher = ModelWatcher { [weak self] in self?.editorChanged() }
        store.model.__observers(named: "*").add(watcher, token: 0)
        self.watcher = watcher
        self.mirror()
    }

    // MARK: Into the model

    /// What the panel shows, again on the next change to any of it.
    package func mirror() {
        guard let model else { return }
        let snapshot = withObservationTracking {
            Snapshot(
                connections: model.connections.connections, status: model.connections.status,
                refreshing: model.connections.refreshingAll || !model.llm.refreshing.isEmpty,
                target: model.active.backendID
            )
        } onChange: { [weak self] in
            Task { @MainActor in self?.scheduleMirror() }
        }
        self.apply(snapshot)
    }

    /// A refresh reports each server as it answers: one mirror per main-queue turn.
    private func scheduleMirror() {
        guard !self.mirrorPending else { return }
        self.mirrorPending = true
        DispatchQueue.main.async {
            self.mirrorPending = false
            self.mirror()
        }
    }

    private struct Snapshot {
        var connections: [ServerConnection]
        var status: [String: ConnectionStore.Status]
        var refreshing: Bool
        var target: String
    }

    private func apply(_ s: Snapshot) {
        let m = self.servers
        let macs = s.connections.filter { $0.kind == .aistudio }
        let gpus = s.connections.filter { $0.kind == .gpu }
        put(m, \.refreshing, s.refreshing)
        put(m, \.hasMacServers, !macs.isEmpty)
        put(m, \.hasGPUServers, !gpus.isEmpty)
        if gpus.isEmpty && m.tab == ServersTab.languageModels.rawValue { m.tab = ServersTab.servers.rawValue }

        let local = self.store.item(BackendID.local) ?? ServerItem(id: BackendID.local)
        put(local, \.name, "This Mac")
        put(local, \.detail, "Runs here with MLX")
        put(local, \.status, "none")
        put(local, \.isTarget, s.target == BackendID.local)
        let item = { (c: ServerConnection) -> ServerItem in
            let item = self.store.item(c.id) ?? ServerItem(id: c.id)
            Self.fill(item, c, s.status[c.id] ?? .unknown, target: s.target)
            return item
        }
        self.store.setServers(.mac, [local] + macs.map(item))
        self.store.setServers(.gpu, gpus.map(item))
    }

    private static func fill(_ item: ServerItem, _ c: ServerConnection, _ status: ConnectionStore.Status, target: String) {
        put(item, \.name, c.name)
        put(item, \.detail, c.baseURL)
        put(item, \.gpu, c.kind == .gpu)
        put(item, \.isTarget, c.kind == .aistudio && target == c.id)
        put(item, \.insecure, c.isInsecure)
        put(item, \.hasDashboard, c.url != nil)
        var state = "unknown", info = "", failure = "", summary = "", tasks = "", runner = ""
        switch status {
        case .unknown: break
        case .checking: state = "checking"
        case .online(let i):
            state = "online"
            info = "\(i.chip) · \(i.memory.total >> 30) GB · \(i.models.count) models"
        case .gpuOnline(let i):
            state = "online"
            (summary, tasks, runner) = Self.gpuLines(i)
        case .offline(let message):
            state = "offline"
            failure = message
        }
        put(item, \.status, state)
        put(item, \.info, info)
        put(item, \.failure, failure)
        put(item, \.gpuSummary, summary)
        put(item, \.gpuTasks, tasks)
        put(item, \.gpuRunner, runner)
    }

    /// A GPU server's functions: "4 functions · L40S–H100 · from $1.95/h", one line each (title, GPU, price, and
    /// whether the server has downloaded it), and how it bills.
    static func gpuLines(_ info: GPUServerInfo) -> (String, String, String) {
        let tasks = info.tasks.filter { $0.gpu != "CPU" }
        let gpus = Array(Set(tasks.map(\.gpu))).sorted { rank($0) < rank($1) }
        var parts = ["\(tasks.count) function" + (tasks.count == 1 ? "" : "s")]
        if let lo = gpus.first { parts.append(gpus.count > 1 ? "\(lo)–\(gpus.last!)" : lo) }
        if let p = tasks.compactMap(\.pricePerSecond).min() { parts.append(String(format: "from $%.2f/h", p * 3600)) }
        let lines = tasks.map { t in
            [t.title, t.gpu + (t.pricePerSecond.map { String(format: " · $%.2f/h", $0 * 3600) } ?? "")]
                .joined(separator: " · ") + (t.installed ? "" : " · not downloaded yet")
        }
        let runner = info.runner == "modal" ? "Modal: billed per second, idle after \(info.idleSeconds ?? 120) s"
            : "GPU box (\(info.runner))"
        return (parts.joined(separator: " · "), lines.joined(separator: "\n"), runner)
    }

    /// Cheaper GPUs first.
    private static func rank(_ gpu: String) -> Int {
        ["T4", "L4", "A10G", "L40S", "A100", "H100", "H200", "B200"].firstIndex { gpu.contains($0) } ?? 50
    }

    // MARK: The editor

    private func write(_ body: () -> Void) {
        self.mirroring = true
        body()
        self.mirroring = false
    }

    /// The tree typed in the editor: whether its URL is one, and plain http to a public address. A closed editor
    /// keeps no token.
    private func editorChanged() {
        guard !self.mirroring else { return }
        self.tabShown()
        self.write { self.checkEditor() }
    }

    /// The panel came on screen: every server is checked, as the SwiftUI panel's host did on appear.
    package func appeared() {
        guard let model, model.connections.checksOnAppear else { return }
        Task { await model.connections.refreshAll() }
    }

    /// The tab switched (a click on its segment, or `servers.show`): the language models are asked for on the way in.
    private func tabShown() {
        let tab = self.servers.tab
        guard tab != self.shownTab else { return }
        self.shownTab = tab
        if tab == ServersTab.languageModels.rawValue { LanguageModelsBridge.current?.appeared() }
    }

    private func checkEditor() {
        let m = self.servers
        let c = self.edited()
        put(m, \.editorURLValid, c.url != nil)
        put(m, \.editorInsecure, c.isInsecure)
        if !m.editorShown { put(m, \.editorToken, "") }
    }

    /// The server as the editor has it now.
    private func edited() -> ServerConnection {
        let m = self.servers
        var c = self.editing
        c.name = m.editorName
        c.baseURL = m.editorURL
        if m.editorIsNew { c.kind = ServerConnection.Kind(rawValue: m.editorKind) ?? .aistudio }
        return c
    }

    private func openEditor(_ saved: ServerConnection?, kind: ServerConnection.Kind = .aistudio) {
        let c = saved ?? ServerConnection(name: "", kind: kind, baseURL: kind == .gpu ? "https://" : "http://")
        self.editing = c
        let m = self.servers
        self.write {
            m.editorID = c.id
            m.editorIsNew = saved == nil
            m.editorKind = c.kind.rawValue
            m.editorName = c.name
            m.editorURL = c.baseURL
            m.editorToken = ""
            m.editorResult = ""
            m.editorOK = false
            m.editorTesting = false
            m.editorShown = true
            self.checkEditor()
        }
    }

    /// Asks the server in the editor for its info, with the typed token or the saved one. No GPU starts.
    private func testEditor() {
        let m = self.servers
        let c = self.edited()
        guard let url = c.url else { return }
        let token = m.editorToken.isEmpty ? (ConnectionToken.read(c.id) ?? "") : m.editorToken
        m.editorTesting = true
        Task {
            let (text, ok): (String, Bool)
            do {
                switch try await ConnectionStore.check(kind: c.kind, url: url, token: token) {
                case .online(let info):
                    (text, ok) = ("Connected: \(info.hostName), \(info.chip), \(info.memory.total >> 30) GB, \(info.models.count) models, server \(info.serverVersion)", true)
                case .gpuOnline(let info):
                    let ready = info.tasks.filter { $0.gpu != "CPU" && $0.installed }.map(\.title)
                    (text, ok) = ("Connected (\(info.runner == "modal" ? "Modal" : info.runner), server \(info.version)): "
                        + (ready.isEmpty ? "no models downloaded yet — run the download step"
                           : "\(ready.joined(separator: ", ")) ready") + ". No GPU was started.", true)
                default: (text, ok) = ("", true)
                }
            } catch {
                (text, ok) = (ConnectionStore.describe(error), false)
            }
            m.editorResult = text
            m.editorOK = ok
            m.editorTesting = false
        }
    }

    private func saveEditor() {
        guard let model else { return }
        let m = self.servers
        var c = self.edited()
        if c.name.trimmingCharacters(in: .whitespaces).isEmpty { c.name = c.url?.host ?? "Server" }
        model.connections.save(c, token: m.editorToken.isEmpty ? nil : m.editorToken)
        Task { await model.connections.test(c.id) }
        self.write {
            m.editorShown = false
            m.editorToken = ""
        }
    }

    // MARK: Out of the model: what the panel asks

    /// Does what a button, menu item or the editor asked. False when it can't now (an unknown server, a check already
    /// running, an editor that isn't open or isn't filled in).
    @discardableResult package func perform(_ action: ServersAction) -> Bool {
        guard let model else { return false }
        let store = model.connections
        let m = self.servers
        switch action {
        case .refreshAll:
            guard !m.refreshing else { return false }
            Task {
                await store.refreshAll()
                await model.llm.refreshAll()  // and the language models (new installs, removals)
            }
        case .add:
            self.openEditor(nil)
        case .target(let id):
            guard id == BackendID.local || store.macServers.contains(where: { $0.id == id }) else { return false }
            model.active.backendID = id
        case .check(let id):
            guard store.connection(id) != nil, !self.isChecking(id) else { return false }
            Task { await store.test(id) }
        case .dashboard(let id):
            guard let c = store.connection(id), c.kind == .aistudio, let url = c.url else { return false }
            // An automated run says where it would go and opens nothing.
            if !ServerConnection.isAutomatedRun { NSWorkspace.shared.open(url) }
        case .edit(let id):
            guard let c = store.connection(id) else { return false }
            self.openEditor(c)
        case .remove(let id):
            guard let c = store.connection(id) else { return false }
            if c.kind == .aistudio {
                for doc in model.tabs where doc.backendID == id { doc.backendID = BackendID.local }
            }
            store.remove(id)
            model.llm.forget(server: id)  // its models and anything they were doing
        case .test:
            guard m.editorShown, m.editorURLValid, !m.editorTesting else { return false }
            self.testEditor()
        case .save:
            guard m.editorShown, m.editorURLValid, !(m.editorIsNew && m.editorToken.isEmpty) else { return false }
            self.saveEditor()
        }
        return true
    }

    /// The editor for a new server of `kind` (automation's Add with the kind picked).
    package func add(kind: ServerConnection.Kind) { self.openEditor(nil, kind: kind) }

    /// The editor's fields, as typed (never its token).
    package func setEditor(kind: ServerConnection.Kind?, name: String?, url: String?) -> Bool {
        let m = self.servers
        guard m.editorShown else { return false }
        if let kind {
            guard m.editorIsNew else { return false }
            m.editorKind = kind.rawValue
        }
        if let name { m.editorName = name }
        if let url { m.editorURL = url }
        self.write { self.checkEditor() }
        return true
    }

    /// A GPU server's functions shown or hidden.
    package func showFunctions(_ id: String, _ open: Bool) -> Bool {
        guard let item = self.store.item(id), item.gpu, !item.gpuSummary.isEmpty else { return false }
        item.tasksOpen = open
        return true
    }

    package func dismiss() {
        self.write {
            self.servers.editorShown = false
            self.servers.editorToken = ""
        }
    }

    package func isChecking(_ id: String) -> Bool {
        if case .checking? = self.model?.connections.status[id] { return true }
        return false
    }

    /// Where the dashboard of a Mac server is (automation reports it).
    package func dashboardURL(_ id: String) -> URL? {
        guard let c = self.model?.connections.connection(id), c.kind == .aistudio else { return nil }
        return c.url
    }
}
