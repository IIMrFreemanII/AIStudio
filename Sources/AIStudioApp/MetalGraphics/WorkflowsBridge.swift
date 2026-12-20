import AIStudioLibrary
import AppKit
import Foundation
import MetalGraphicsLib
import MGSurfaces
import NodesRemote
import Observation

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// Keeps the sidebar's Workflows panel (`WorkflowsModel` and its rows) in step with `AppModel`'s tabs and workflow
/// library, on main, and does what the panel asks (the pattern `ServersBridge` follows). Which folders are open is
/// the panel's, kept here for the session, as the SwiftUI panel kept it.
@MainActor
package final class WorkflowsBridge {
    /// The bridge of the window's model, made when the window hands its model over.
    package static var current: WorkflowsBridge?

    private weak var model: AppModel?
    private let store: WorkflowsStore
    private var workflows: WorkflowsModel { self.store.model }
    private var mirrorPending = false
    private var mirroring = false
    private var watcher: ModelWatcher?
    /// The folders shown open, by path.
    private var expanded = Set<String>()
    private var cells: [String: WorkflowRowItem] = [:]
    /// The workflow or folder the rename sheet renames.
    private var renaming: URL?
    private var tree: WorkflowFolder

    package init(model: AppModel, store: WorkflowsStore = .shared) {
        self.model = model
        self.store = store
        self.tree = model.workflowTree
        store.setActions(perform: { [weak self] action in _ = self?.perform(action) })
        let watcher = ModelWatcher { [weak self] in self?.treeChanged() }
        store.model.__observers(named: "*").add(watcher, token: 0)
        self.watcher = watcher
        self.mirror()
    }

    /// The panel came on screen: the library is read again, as the SwiftUI panel did.
    package func appeared() {
        self.model?.reloadWorkflows()
    }

    // MARK: Into the model

    private struct Tab {
        var id: UUID
        var name: String
        var file: URL?
        var dirty: Bool
    }

    private struct Snapshot {
        var tabs: [Tab]
        var active: UUID?
        var running: UUID?
        var tree: WorkflowFolder
    }

    package func mirror() {
        guard let model else { return }
        let s = withObservationTracking {
            Snapshot(tabs: model.tabs.map { Tab(id: $0.id, name: $0.name, file: $0.fileURL, dirty: $0.isDirty) },
                     active: model.activeChatID == nil ? model.activeTabID : nil, running: model.runningDocID,
                     tree: model.workflowTree)
        } onChange: { [weak self] in
            Task { @MainActor in self?.scheduleMirror() }
        }
        self.write { self.apply(s, model) }
    }

    /// An edit marks its tab dirty, a run its spinner: one mirror per main-queue turn.
    private func scheduleMirror() {
        guard !self.mirrorPending else { return }
        self.mirrorPending = true
        DispatchQueue.main.async {
            self.mirrorPending = false
            self.mirror()
        }
    }

    private var tabs: [Tab] = []
    private var active: UUID?
    private var running: UUID?

    private func apply(_ s: Snapshot, _ model: AppModel) {
        self.tabs = s.tabs
        self.active = s.active
        self.running = s.running
        self.tree = s.tree
        let root = s.tree.url.standardizedFileURL.path
        func folders(_ f: WorkflowFolder) -> [(String, String)] {
            f.folders.flatMap { sub -> [(String, String)] in
                let path = sub.url.standardizedFileURL.path
                let title = path.hasPrefix(root + "/") ? String(path.dropFirst(root.count + 1)) : sub.name
                return [(title, path)] + folders(sub)
            }
        }
        self.store.setFolders(root: root, folders(s.tree))
        put(self.workflows, \.libraryEmpty, s.tree.allWorkflows.isEmpty)
        self.rebuild()
    }

    private func cell(_ id: String, _ kind: String) -> WorkflowRowItem {
        let item = self.cells[id] ?? WorkflowRowItem(id: id)
        self.cells[id] = item
        put(item, \.kind, kind)
        return item
    }

    /// The rows: the OPEN section, then the library as its folders are open (or what the search finds).
    private func rebuild() {
        var rows = [self.cell("header", "header")]
        let openFiles = Set(self.tabs.compactMap { $0.file?.standardizedFileURL.path })
        for t in self.tabs {
            let item = self.cell("open:" + t.id.uuidString, "open")
            put(item, \.name, t.name)
            put(item, \.selected, t.id == self.active)
            put(item, \.running, t.id == self.running)
            put(item, \.dirty, t.dirty)
            put(item, \.saved, t.file != nil)
            put(item, \.canCloseOthers, self.tabs.count > 1)
            put(item, \.help, t.file?.path ?? "Not saved yet")
            rows.append(item)
        }
        rows.append(self.cell("divider", "divider"))
        let activeFile = self.tabs.first { $0.id == self.active }?.file?.standardizedFileURL.path

        func workflow(_ w: WorkflowEntry, depth: Int) -> WorkflowRowItem {
            let path = w.url.standardizedFileURL.path
            let item = self.cell("wf:" + path, "workflow")
            put(item, \.name, w.name)
            put(item, \.depth, depth)
            put(item, \.isOpen, openFiles.contains(path))
            put(item, \.selected, activeFile == path)
            return item
        }
        func folder(_ f: WorkflowFolder, depth: Int) {
            for sub in f.folders {
                let path = sub.url.standardizedFileURL.path
                let item = self.cell("folder:" + path, "folder")
                put(item, \.name, sub.name)
                put(item, \.depth, depth)
                put(item, \.expanded, self.expanded.contains(path))
                rows.append(item)
                if self.expanded.contains(path) { folder(sub, depth: depth + 1) }
            }
            rows += f.workflows.map { workflow($0, depth: depth) }
        }
        let q = self.workflows.query.trimmingCharacters(in: .whitespaces).lowercased()
        if q.isEmpty {
            folder(self.tree, depth: 0)
        } else {
            rows += self.tree.allWorkflows.filter { $0.name.lowercased().contains(q) }.map { workflow($0, depth: 0) }
        }
        let ids = Set(rows.map(\.id))
        self.cells = self.cells.filter { ids.contains($0.key) }
        self.store.setRows(rows)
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
            if !self.workflows.renameShown { self.renaming = nil }
            self.rebuild()
        }
    }

    /// Types into the search, as its field does (automation's path).
    package func search(_ query: String) {
        self.workflows.query = query
        self.treeChanged()
    }

    // MARK: Out of the model: what the panel asks

    private func tab(_ id: String) -> WorkflowDocument? {
        guard let uuid = UUID(uuidString: id) else { return nil }
        return self.model?.tabs.first { $0.id == uuid }
    }

    /// A path in the library (a workflow or a folder), or nil.
    private func libraryItem(_ path: String) -> URL? {
        let url = URL(fileURLWithPath: path).standardizedFileURL
        let root = self.tree.url.standardizedFileURL.path
        guard url.path.hasPrefix(root + "/"), FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    private func isFolder(_ url: URL) -> Bool {
        var dir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &dir) && dir.boolValue
    }

    /// Does what a click, a button, a drop or a menu asked. False when it can't now (an unknown tab or path, a move
    /// into itself, a rename with no name).
    @discardableResult package func perform(_ action: WorkflowsAction) -> Bool {
        guard let model else { return false }
        switch action {
        case .newFolder(let parent):
            if let parent {
                guard let url = self.libraryItem(parent), self.isFolder(url) else { return false }
                model.newWorkflowFolder(in: url)
                self.expanded.insert(url.path)
            } else {
                model.newWorkflowFolder(in: nil)
            }
        case .openLibraryFolder:
            if !ServerConnection.isAutomatedRun { NSWorkspace.shared.open(model.library.workflows) }
        case .refresh:
            model.reloadWorkflows()
        case .newFromPreset:
            model.showPresetGallery = true
        case .activate(let id):
            guard let doc = self.tab(id) else { return false }
            model.activate(doc.id)
        case .close(let id):
            guard let doc = self.tab(id) else { return false }
            TabCommands.close(doc, model: model)
        case .closeOthers(let id):
            guard let doc = self.tab(id), model.tabs.count > 1 else { return false }
            TabCommands.close(model.tabs.filter { $0.id != doc.id }, model: model)
        case .save(let id):
            guard let doc = self.tab(id) else { return false }
            TabCommands.save(doc, model: model)
        case .duplicateTab(let id):
            guard let doc = self.tab(id) else { return false }
            model.openTab(doc.graph, name: doc.name, presetID: doc.presetID)
        case .revealTab(let id):
            guard let url = self.tab(id)?.fileURL else { return false }
            if !ServerConnection.isAutomatedRun { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        case .toggleFolder(let path):
            guard let url = self.libraryItem(path), self.isFolder(url) else { return false }
            if self.expanded.contains(url.path) { self.expanded.remove(url.path) } else { self.expanded.insert(url.path) }
            self.rebuild()
        case .open(let path):
            guard let url = self.libraryItem(path), !self.isFolder(url) else { return false }
            return model.open(url)
        case .rename(let path):
            guard let url = self.libraryItem(path) else { return false }
            let name = self.isFolder(url) ? url.lastPathComponent : url.deletingPathExtension().lastPathComponent
            self.renaming = url
            self.write {
                self.workflows.renameTitle = "Rename “\(name)”"
                self.workflows.renameDraft = name
                self.workflows.renameShown = true
            }
        case .confirmRename:
            let name = self.workflows.renameDraft.trimmingCharacters(in: .whitespaces)
            guard let url = self.renaming, !name.isEmpty else { return false }
            model.renameWorkflow(url, to: name)
            self.renaming = nil
            self.write { self.workflows.renameShown = false }
        case .duplicate(let path):
            guard let url = self.libraryItem(path), !self.isFolder(url) else { return false }
            model.duplicateWorkflow(url)
        case .move(let path, let to):
            guard let url = self.libraryItem(path) else { return false }
            let root = self.tree.url.standardizedFileURL
            let folder = to == root.path ? root : self.libraryItem(to)
            guard let folder, self.isFolder(folder), folder.path != url.path,
                  !folder.path.hasPrefix(url.path + "/"), url.deletingLastPathComponent().path != folder.path else { return false }
            model.moveWorkflow(url, to: folder)
        case .reveal(let path):
            guard let url = self.libraryItem(path) else { return false }
            if !ServerConnection.isAutomatedRun { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        case .trash(let path):
            guard let url = self.libraryItem(path) else { return false }
            model.trashWorkflow(url)
        case .moveToTop(let urls):
            let root = model.library.workflows
            let moving = urls.filter { $0.deletingLastPathComponent().standardizedFileURL.path != root.standardizedFileURL.path }
            guard !moving.isEmpty else { return false }
            for u in moving { model.moveWorkflow(u, to: root) }
        }
        return true
    }
}
