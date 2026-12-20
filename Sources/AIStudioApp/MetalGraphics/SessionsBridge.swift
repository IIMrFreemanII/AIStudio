import AIStudioLibrary
import AppKit
import ChatKit
import Foundation
import MetalGraphicsLib
import MGChat
import MGSurfaces
import NodesRemote
import Observation

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// Keeps the sidebar's Sessions panel (`SessionsModel` and its rows) in step with the chats, on main, and does what
/// the panel asks (the pattern `WorkflowsBridge` follows; docs/metalgraphics-migration-plan.md, phase 5.3). Which
/// groups are folded is kept between launches, as the SwiftUI panel kept it.
@MainActor
package final class SessionsBridge {
    /// The bridge of the window's model, made when the window hands its model over.
    package static var current: SessionsBridge?

    private weak var app: AppModel?
    private let store: SessionsStore
    private var sessions: SessionsModel { self.store.model }
    private var mirrorPending = false
    private var mirroring = false
    private var watcher: ModelWatcher?
    private var cells: [String: SessionRowItem] = [:]
    private var items: [SessionItem] = []
    private var active: UUID?
    /// What the transcript search found (id to snippet), for `searched`.
    private var found: [UUID: String] = [:]
    private var searched = ""
    private var searchTask: Task<Void, Never>?
    private var lastQuery = ""
    /// The session the rename sheet renames.
    private var renaming: UUID?

    private static let foldedKey = "foldedSessionGroups"
    private var anchorNames: Set<String> = []

    package init(model: AppModel, store: SessionsStore = .shared) {
        self.app = model
        self.store = store
        store.setActions(perform: { [weak self] action in _ = self?.perform(action) })
        let watcher = ModelWatcher { [weak self] in self?.treeChanged() }
        store.model.__observers(named: "*").add(watcher, token: 0)
        self.watcher = watcher
        self.mirror()
    }

    private var chats: ChatsModel? { self.app?.chatsModel }

    /// The panel came on screen: the saved sessions are read again, and "5m ago" moves on.
    package func appeared() {
        self.chats?.reloadChats()
        self.mirror()
    }

    // MARK: Into the model

    package func mirror() {
        guard let chats else { return }
        let (items, active) = withObservationTracking {
            (chats.sessionItems(), chats.activeChatID)
        } onChange: { [weak self] in
            Task { @MainActor in self?.scheduleMirror() }
        }
        self.items = items
        self.active = active
        self.write { self.rebuild() }
    }

    /// A streaming reply changes its session's status many times a second: one mirror per main-queue turn.
    private func scheduleMirror() {
        guard !self.mirrorPending else { return }
        self.mirrorPending = true
        DispatchQueue.main.async {
            self.mirrorPending = false
            self.mirror()
        }
    }

    private var folded: Set<String> {
        get { Set((AppDefaults.shared.string(forKey: Self.foldedKey) ?? "archived").split(separator: "\n").map(String.init)) }
        set { AppDefaults.shared.set(newValue.sorted().joined(separator: "\n"), forKey: Self.foldedKey) }
    }

    private func cell(_ id: String, _ kind: String) -> SessionRowItem {
        let item = self.cells[id] ?? SessionRowItem(id: id)
        self.cells[id] = item
        put(item, \.kind, kind)
        return item
    }

    private func sessionCell(_ i: SessionItem, now: Date) -> SessionRowItem {
        let item = self.cell("session:" + i.id.uuidString, "session")
        put(item, \.title, i.title)
        put(item, \.icon, i.kindIcon)
        put(item, \.status, i.status.rowName)
        put(item, \.active, i.id == self.active)
        put(item, \.pinned, i.pinned)
        put(item, \.archived, i.archived)
        put(item, \.depth, i.depth)
        put(item, \.snippet, i.snippet ?? "")
        let todos = i.status == .working ? (i.todoDone.flatMap { n in i.todoTotal.map { t in t > 0 ? "\(n)/\(t)" : "" } } ?? "") : ""
        put(item, \.todos, todos)
        put(item, \.branch, i.branch != nil)
        put(item, \.ago, i.date.map { SessionItem.ago($0, now: now) } ?? "")
        put(item, \.help, i.details)
        put(item, \.stoppable, i.status == .working || i.status == .waiting)
        return item
    }

    /// The rows: the groups (folded ones as their header alone), or what the search finds.
    private func rebuild() {
        guard let chats else { return }
        let now = Date()
        let project = chats.defaultSessionProject(self.items)
        put(self.sessions, \.newProject, project?.lastPathComponent ?? "")
        put(self.sessions, \.newHelp, project.map { "New coding session in \($0.lastPathComponent) (⇧⌥⌘N picks a folder)" }
            ?? "New coding session in a project folder (⇧⌥⌘N)")
        put(self.sessions, \.empty, self.items.isEmpty)
        self.store.setRecentProjects(ChatsModel.recentSessionProjects(self.items).map { (($0 as NSString).lastPathComponent, $0) })

        var rows: [SessionRowItem] = []
        let q = self.sessions.query.trimmingCharacters(in: .whitespacesAndNewlines)
        if q.isEmpty || self.items.isEmpty {
            put(self.sessions, \.noMatches, "")
            let folded = self.folded
            for g in ChatsModel.sessionGroups(self.items) {
                let header = self.cell("group:" + g.key, "group")
                let open = !folded.contains(g.key)
                put(header, \.title, g.title)
                put(header, \.icon, g.icon)
                put(header, \.count, g.items.count)
                put(header, \.open, open)
                put(header, \.working, g.items.contains { $0.status == .working || $0.status == .waiting })
                put(header, \.canNew, g.project != nil)
                rows.append(header)
                if open { rows += ChatsModel.nested(g.items).map { self.sessionCell($0, now: now) } }
            }
        } else {
            let found = q == self.searched ? self.found : [:]
            let byTitle = self.items.filter { $0.title.range(of: q, options: .caseInsensitive) != nil }
            let titleIDs = Set(byTitle.map(\.id))
            let byText = self.items.filter { !titleIDs.contains($0.id) && found[$0.id] != nil }
            put(self.sessions, \.noMatches, byTitle.isEmpty && byText.isEmpty ? "No sessions match “\(q)”." : "")
            rows = (byTitle + byText).map { i in
                var x = i
                x.snippet = found[i.id]
                return self.sessionCell(x, now: now)
            }
        }
        let ids = Set(rows.map(\.id))
        self.cells = self.cells.filter { ids.contains($0.key) }
        self.store.setRows(rows)
        self.updateAnchors(rows)
    }

    // MARK: The Studio agent's anchors

    /// `new-session`, `session-group:<key>` and `session-row:<id>`, as the SwiftUI panel's were: read when asked, from
    /// the tree's frames, while the panel is open.
    private func updateAnchors(_ rows: [SessionRowItem]) {
        var names: Set<String> = []
        func add(_ name: String, _ frame: @escaping @MainActor () -> SIMD4<Float>?) {
            names.insert(name)
            self.anchor(name, frame)
        }
        add("new-session") { [weak self] in self?.sessions.newFrame }
        for row in rows {
            let name = row.kind == "group" ? "session-group:" + row.id.dropFirst(6) : "session-row:" + row.id.dropFirst(8)
            add(name) { [weak row] in row?.frame }
        }
        for gone in self.anchorNames.subtracting(names) { EditorAnchors.remove(gone) }
        self.anchorNames = names
    }

    private func anchor(_ name: String, _ frame: @escaping @MainActor () -> SIMD4<Float>?) {
        EditorAnchors.set(name, frame: {
            MainActor.assumeIsolated {
                let d = AppDefaults.shared
                guard d.string(forKey: "sidebarPanel") == SidebarPanel.chats.rawValue, d.object(forKey: "sidebarOpen") as? Bool != false,
                      let f = frame(), f.z > 0, f.w > 0,
                      let view = EditorBridge.canvasView, let window = view.window else { return nil }
                let y = view.isFlipped ? CGFloat(f.y) : view.bounds.height - CGFloat(f.y + f.w)
                return window.convertToScreen(view.convert(CGRect(x: CGFloat(f.x), y: y, width: CGFloat(f.z), height: CGFloat(f.w)), to: nil))
            }
        }, window: { MainActor.assumeIsolated { EditorBridge.canvasView?.window } })
    }

    private func write(_ body: () -> Void) {
        self.mirroring = true
        body()
        self.mirroring = false
    }

    /// The tree wrote: the search typed, or the rename sheet closed itself.
    private func treeChanged() {
        guard !self.mirroring else { return }
        self.write {
            if !self.sessions.renameShown { self.renaming = nil }
            let q = self.sessions.query.trimmingCharacters(in: .whitespacesAndNewlines)
            if q != self.lastQuery {
                self.lastQuery = q
                self.searchTranscripts(q)
            }
            self.rebuild()
        }
    }

    /// The transcripts are searched off main a quarter second after the typing stops; titles match at once.
    private func searchTranscripts(_ q: String) {
        self.searchTask?.cancel()
        guard !q.isEmpty, let store = self.chats?.chatStore else {
            self.found = [:]
            self.searched = ""
            return
        }
        self.searchTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            let result = await Task.detached(priority: .userInitiated) { store.search(q) }.value
            guard !Task.isCancelled, let self else { return }
            self.found = result
            self.searched = q
            self.write { self.rebuild() }
        }
    }

    /// Types into the search, as its field does (automation's path).
    package func search(_ query: String) {
        self.sessions.query = query
        self.treeChanged()
    }

    /// Whether the transcript search for the current query has come back.
    package var searchSettled: Bool {
        let q = self.sessions.query.trimmingCharacters(in: .whitespacesAndNewlines)
        return q.isEmpty || self.searched == q
    }

    // MARK: Out of the model: what the panel asks

    private func title(_ id: UUID) -> String? { self.items.first { $0.id == id }?.title }

    /// Does what a click, a button or a menu asked. False when it can't now (an unknown session, a rename with no
    /// title, a worktree action on a session without one).
    @discardableResult package func perform(_ action: SessionsAction) -> Bool {
        guard let app, let chats else { return false }
        switch action {
        case .newSession:
            if let project = chats.defaultSessionProject(self.items) {
                chats.startCodingSession(in: project)
            } else {
                guard !ServerConnection.isAutomatedRun else { return false }
                chats.chooseProjectAndChat()
            }
        case .newSessionIn(let path), .newInGroup(let path):
            let folder = path.hasPrefix("project:") ? String(path.dropFirst(8)) : path
            guard !folder.isEmpty, FileManager.default.fileExists(atPath: folder) else { return false }
            chats.startCodingSession(in: URL(fileURLWithPath: folder))
        case .chooseFolder:
            guard !ServerConnection.isAutomatedRun else { return false }
            chats.chooseProjectAndChat()
        case .newChat:
            _ = chats.newChat()
        case .newCharacterChat:
            app.showCharacterGallery = true
        case .newPromptChat:
            chats.newPromptChat()
        case .toggleGroup(let key):
            var f = self.folded
            if f.contains(key) { f.remove(key) } else { f.insert(key) }
            self.folded = f
            self.write { self.rebuild() }
        case .open(let id):
            guard self.title(id) != nil else { return false }
            chats.openChat(id)
        case .rename(let id):
            guard let title = self.title(id) else { return false }
            self.renaming = id
            self.write {
                self.sessions.renameDraft = title
                self.sessions.renameShown = true
            }
        case .confirmRename:
            let title = self.sessions.renameDraft.trimmingCharacters(in: .whitespaces)
            guard let id = self.renaming, !title.isEmpty else { return false }
            chats.rename(id, to: title)
            self.renaming = nil
            self.write { self.sessions.renameShown = false }
        case .setPinned(let id, let on):
            guard self.title(id) != nil else { return false }
            chats.setPinned(id, on)
        case .setArchived(let id, let on):
            guard self.title(id) != nil else { return false }
            chats.setArchived(id, on)
        case .fork(let id):
            guard self.title(id) != nil else { return false }
            chats.forkSession(id)
        case .stop(let id):
            guard self.title(id) != nil else { return false }
            chats.stopSession(id)
        case .revealWorktree(let id):
            guard let url = chats.sessionWorktree(id) else { return false }
            if !ServerConnection.isAutomatedRun { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        case .mergeBranch(let id):
            guard self.items.first(where: { $0.id == id })?.branch != nil else { return false }
            chats.withSession(id) { chats.mergeWorktree($0) }
        case .createPullRequest(let id):
            guard self.items.first(where: { $0.id == id })?.branch != nil else { return false }
            chats.withSession(id) { chats.openPRSheet($0) }
        case .removeWorktree(let id):
            guard self.items.first(where: { $0.id == id })?.branch != nil else { return false }
            chats.withSession(id) { chats.removeWorktree($0) }
        case .delete(let id):
            guard let title = self.title(id) else { return false }
            chats.confirmDeleteSession(id, title: title)
        }
        return true
    }
}

private extension SessionStatus {
    /// The row's name for it.
    var rowName: String {
        switch self {
        case .working: "working"
        case .waiting: "waiting"
        case .unread: "unread"
        case .failed: "failed"
        case .idle: "idle"
        }
    }
}
