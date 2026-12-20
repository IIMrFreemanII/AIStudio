import AppKit
import Foundation
import MetalGraphicsLib
import ReactiveUI

/// The sidebar's Workflows panel, drawn by MetalGraphics (docs/metalgraphics-migration-plan.md, phase 3): the open
/// workflows (click to bring one in front, × to close, + for a preset), then the library's folders and saved
/// workflows, searchable. A saved workflow drags onto a folder to move there (onto the panel's top for the library's
/// top), or out of the panel as its file; workflows dropped from Finder move into the library. The app's bridge keeps
/// the rows' items; clicks, buttons, drops and menus ask main through the store.
@Component
public final class WorkflowsPanel: SingleChildElement {
    @Bindable let model: WorkflowsModel
    let store: WorkflowsStore
    @State var list: [ModelsRowID] = [ModelsRowID("workflows")]

    public init(store: WorkflowsStore = .shared) {
        self.model = store.model
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text("Workflows").font(Theme.current.typography.headline)
                Spacer()
                Button(action: { self.store.request(.newFolder(nil)) }) { Image(icon: .plus) }
                    .buttonStyle(.borderless)
                    .help("New folder")
                Button(action: { self.store.request(.openLibraryFolder) }) { Image(icon: .folder) }
                    .buttonStyle(.borderless)
                    .help("Open the workflows folder in Finder")
                Button(action: { self.store.request(.refresh) }) { Image(icon: .refresh) }
                    .buttonStyle(.borderless)
                    .help("Refresh")
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 36, maxHeight: 36)
            TextField("", text: $model.query, prompt: "Search workflows")
                .leadingIcon(.magnifier)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    VList(alignment: .leading, spacing: 0, items: self.list) { _ in
                        WorkflowsRows(store: self.store)
                    }
                    if self.model.libraryEmpty {
                        Text("Saved workflows appear here. Press ⌘S to save the current workflow.")
                            .font(Theme.current.typography.callout)
                            .foregroundColor(.secondaryLabel)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 6)
                    }
                }
                .padding(.bottom, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .dropDestination(for: URL.self) { urls, _ in
                self.droppedOnTop(urls)
            }
            .dropDestination(for: ExternalItem.self) { items, _ in
                self.droppedFromFinder(items)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(isPresented: $model.renameShown) { WorkflowRenameSheet(store: self.store) }
        .presentationWindow(.attached)
    }

    /// A saved workflow dragged in the panel, dropped off any folder: to the library's top.
    func droppedOnTop(_ urls: [URL]) -> Bool {
        guard !urls.isEmpty else { return false }
        self.store.request(.moveToTop(urls))
        return true
    }

    /// Workflows dropped from Finder: moved into the library's top.
    func droppedFromFinder(_ items: [ExternalItem]) -> Bool {
        let urls = items.compactMap { item -> URL? in
            if case .file(let url) = item, url.pathExtension == "json" { return url }
            return nil
        }
        guard !urls.isEmpty else { return false }
        self.store.request(.moveToTop(urls))
        return true
    }
}

/// The panel's rows, refreshed from the store by hand (a list over a store's array).
@Component
public final class WorkflowsRows: SingleChildElement {
    let store: WorkflowsStore
    @State var rows: [ModelsRowID] = []

    public init(store: WorkflowsStore) {
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VList(alignment: .leading, spacing: 0, items: self.rows) { row in
            WorkflowsRows.row(self.store, row.id)
        }
    }

    static func row(_ store: WorkflowsStore, _ id: String) -> UIElement {
        let item = store.item(id) ?? WorkflowRowItem(id: id)
        switch item.kind {
        case "header": return OpenWorkflowsHeader(store: store)
        case "divider": return Divider().padding(.horizontal, 12).padding(.vertical, 6)
        case "open": return OpenWorkflowRow(store: store, item: item)
        case "folder": return WorkflowFolderRow(store: store, item: item)
        default: return SavedWorkflowRow(store: store, item: item)
        }
    }

    public override func onMount(_ context: UIContext) {
        self.store.changes.add(self, token: 0)
        self.refresh()
    }

    public override func onUnmount(_ context: UIContext) {
        self.store.changes.remove(self)
    }

    public override func __modelDidChange(_ token: Int, _ animated: Bool) { self.refresh() }

    private func refresh() {
        let rows = self.store.rows
        if rows != self.rows { self.rows = rows }
    }
}

/// The OPEN section's title, and + for a workflow from a preset.
@Component
public final class OpenWorkflowsHeader: SingleChildElement {
    let store: WorkflowsStore

    public init(store: WorkflowsStore) {
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        HStack(spacing: 4) {
            Text("OPEN").font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
            Spacer()
            Button(action: { self.store.request(.newFromPreset) }) { Image(icon: .plus) }
                .buttonStyle(.borderless)
                .help("New workflow from a preset (⌘N); ⌘T for a blank text-to-image workflow")
        }
        .padding(.leading, 16)
        .padding(.trailing, 10)
        .padding(.top, 4)
        .padding(.bottom, 2)
    }
}

/// An open workflow: a spinner while it runs, its name, a dot for unsaved changes (× to close while hovered).
@Component
public final class OpenWorkflowRow: SingleChildElement {
    @Bindable let item: WorkflowRowItem
    let store: WorkflowsStore
    @State var hovered: Bool = false

    public init(store: WorkflowsStore, item: WorkflowRowItem) {
        self.item = item
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        ListRow(selected: self.item.selected, action: self.tapped) {
            if self.item.running {
                AnimatedIcon(.spinner, trigger: .none, loop: true).foregroundColor(.accent).iconSize(14)
            } else {
                Image(icon: .document)
                    .foregroundColor(self.item.selected ? .accent : .secondaryLabel)
                    .frame(width: 14, height: 14)
            }
            Text(self.item.name).lineLimit(1)
            Spacer()
            if self.hovered {
                Button(action: self.close) { Image(icon: .xmark) }
                    .buttonStyle(.borderless)
                    .help("Close (⌘W)")
            } else if self.item.dirty {
                EmptyElement()
                    .frame(width: 7, height: 7)
                    .background(.secondaryLabel, in: .circle)
                    .padding(3)
                    .help("Unsaved changes")
            }
        }
        .onHover { hovered, _ in self.hovered = hovered }
        .help(self.item.help)
        .contextMenu(self.menuEntries)
    }

    func tapped() { self.store.request(.activate(self.tabID)) }
    func close() { self.store.request(.close(self.tabID)) }

    /// The tab's id: the row's, without "open:".
    var tabID: String { String(self.item.id.dropFirst(5)) }

    func menuEntries() -> [UIElement] {
        let store = self.store
        let id = self.tabID
        var out: [UIElement] = [
            MenuItem("Close", shortcut: "⌘W") { store.request(.close(id)) },
            MenuItem("Close Others", disabled: !self.item.canCloseOthers) { store.request(.closeOthers(id)) },
            MenuSeparator(),
            MenuItem(self.item.saved ? "Save" : "Save…") { store.request(.save(id)) },
            MenuItem("Duplicate") { store.request(.duplicateTab(id)) },
        ]
        if self.item.saved { out.append(MenuItem("Reveal in Finder") { store.request(.revealTab(id)) }) }
        return out
    }
}

/// A folder of the library: a click shows or hides what is in it; workflows drop on it to move there.
@Component
public final class WorkflowFolderRow: SingleChildElement {
    @Bindable let item: WorkflowRowItem
    let store: WorkflowsStore
    @State var targeted: Bool = false

    public init(store: WorkflowsStore, item: WorkflowRowItem) {
        self.item = item
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        ListRow(selected: self.targeted, indent: Float(self.item.depth) * 14, spacing: 4, action: self.tapped) {
            if self.item.expanded {
                Image(icon: .chevronDown).foregroundColor(.secondaryLabel).frame(width: 10, height: 10)
            } else {
                Image(icon: .chevronRight).foregroundColor(.secondaryLabel).frame(width: 10, height: 10)
            }
            Image(icon: .folder).foregroundColor(.hue(.folder)).frame(width: 14, height: 14)
            Text(self.item.name).lineLimit(1)
            Spacer()
        }
        .dropDestination(for: URL.self) { urls, _ in
            self.dropped(urls)
        } isTargeted: { over in
            self.targeted = over
        }
        .contextMenu(self.menuEntries)
    }

    var path: String { String(self.item.id.dropFirst(7)) }

    func tapped() { self.store.request(.toggleFolder(self.path)) }

    func dropped(_ urls: [URL]) -> Bool {
        let to = self.path
        let moving = urls.filter { $0.path != to }
        guard !moving.isEmpty else { return false }
        for url in moving { self.store.request(.move(url.path, to: to)) }
        return true
    }

    func menuEntries() -> [UIElement] {
        let store = self.store
        let path = self.path
        return [
            MenuItem("New Folder Inside") { store.request(.newFolder(path)) },
            MenuItem("Rename…") { store.request(.rename(path)) },
            MenuItem("Reveal in Finder") { store.request(.reveal(path)) },
            MenuSeparator(),
            MenuItem("Move to Trash", role: .destructive) { store.request(.trash(path)) },
        ]
    }
}

/// A saved workflow: a click opens it (or brings its tab in front); a dot while it is open. It drags onto a folder,
/// or out of the panel as its file.
@Component
public final class SavedWorkflowRow: SingleChildElement {
    @Bindable let item: WorkflowRowItem
    let store: WorkflowsStore

    public init(store: WorkflowsStore, item: WorkflowRowItem) {
        self.item = item
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        // Opened on the button's release (`.onTapGesture`), not on its press as a row's action is: a press that becomes
        // a drag to another folder opens nothing.
        ListRow(selected: self.item.selected, indent: Float(self.item.depth) * 14 + 16, action: {}) {
            Image(icon: .document)
                .foregroundColor(self.item.selected ? .accent : .secondaryLabel)
                .frame(width: 14, height: 14)
            Text(self.item.name).lineLimit(1)
            Spacer()
            if self.item.isOpen {
                EmptyElement()
                    .frame(width: 6, height: 6)
                    .background(self.item.selected ? .accent : .tertiaryLabel, in: .circle)
                    .padding(4)
                    .help("Open")
            }
        }
        .draggable(URL(fileURLWithPath: self.path))
        .onTapGesture { self.tapped() }
        .contextMenu(self.menuEntries)
    }

    var path: String { String(self.item.id.dropFirst(3)) }

    func tapped() { self.store.request(.open(self.path)) }

    func menuEntries() -> [UIElement] {
        let store = self.store
        let path = self.path
        return [
            MenuItem("Open") { store.request(.open(path)) },
            MenuItem("Rename…") { store.request(.rename(path)) },
            MenuItem("Duplicate") { store.request(.duplicate(path)) },
            Submenu("Move to") { SavedWorkflowRow.moveEntries(store, path) },
            MenuSeparator(),
            MenuItem("Reveal in Finder") { store.request(.reveal(path)) },
            MenuItem("Move to Trash", role: .destructive) { store.request(.trash(path)) },
        ]
    }

    /// The library's top and each of its folders.
    static func moveEntries(_ store: WorkflowsStore, _ path: String) -> [UIElement] {
        let root = store.libraryRoot
        var out: [UIElement] = [MenuItem("Workflows") { store.request(.move(path, to: root)) }]
        for (title, folder) in store.folderChoices {
            out.append(MenuItem(title) { store.request(.move(path, to: folder)) })
        }
        return out
    }
}

/// Renames a saved workflow or a folder.
@Component
public final class WorkflowRenameSheet: SingleChildElement {
    @Bindable let model: WorkflowsModel
    let store: WorkflowsStore

    public init(store: WorkflowsStore) {
        self.model = store.model
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 14) {
            Text(self.model.renameTitle).font(Theme.current.typography.headline)
            TextField("", text: $model.renameDraft, prompt: "Name")
            HStack(spacing: 8) {
                Spacer()
                Button("Cancel") { self.model.renameShown = false }.buttonStyle(.bordered)
                Button("Rename") { self.store.request(.confirmRename) }
                    .buttonStyle(.borderedProminent)
                    .disabled(self.model.renameDraft.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 360)
    }
}
