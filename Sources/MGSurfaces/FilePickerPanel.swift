import AppKit
import Foundation
import MetalGraphicsLib
import ReactiveUI

/// The in-app file picker (docs/metalgraphics-migration-plan.md, phase 5.11): open and save inside the app's own
/// folders (the workflow library, Assets › Input and Output), a sheet the main window's tree presents. Its roots are a
/// segmented picker, its folder a row of breadcrumbs, its listing the folders first, then the files of the wanted
/// types (thumbnails when it takes only images); Save As adds a name field and New Folder. "Browse in Finder…" hands
/// over to the system's panel. The app's bridge lists the folders off the tree, makes the thumbnails, and does what
/// the buttons ask; the tree only shows plain values.

@Model
public final class FilePickerModel {
    /// The sheet is up.
    public var shown: Bool = false
    public var title: String = ""
    public var message: String = ""
    /// Save As: a name field, New Folder, and Save for Open.
    public var save: Bool = false
    /// The roots' titles, for the segmented picker (shown with two or more), and the one shown, by its place as text.
    public var rootTitles: [String] = []
    public var root: String = "0"
    /// The listing: nothing there, or files of images only (a grid of thumbnails).
    public var empty: Bool = true
    public var imagesOnly: Bool = false
    /// Save As's name, and New Folder's field while it is up.
    public var name: String = ""
    public var newFolderShown: Bool = false
    public var newFolderName: String = ""
    /// Open or Save can run: something chosen, or a name typed.
    public var canCommit: Bool = false
    /// "Replace?" when Save As names a file that is there.
    public var replaceShown: Bool = false
    public var replaceTitle: String = ""
    public var replaceMessage: String = ""

    public init() {}

    public var rootCount: Int { self.rootTitles.count }
    public var firstRootTitle: String { self.rootTitles.first ?? "" }
    public var secondRootTitle: String { self.rootTitles.count > 1 ? self.rootTitles[1] : "" }
}

/// A folder or file of the listing: its path (the id), name as shown, its kind's symbol, when it changed.
@Model
public final class FilePickerEntry: Identifiable {
    public let id: String
    public var name: String = ""
    public var isFolder: Bool = false
    /// "folder", "photo", "film", "waveform" or "doc".
    public var symbol: String = "doc"
    /// When it changed ("21 Dec, 14:02"); empty for a folder.
    public var detail: String = ""
    public var selected: Bool = false
    public var hasThumbnail: Bool = false
    public var thumbnail: NSImage = NSImage()

    public init(id: String) { self.id = id }
}

/// A breadcrumb: the root (depth 0) or a folder under it.
public struct FilePickerCrumb: Equatable, Sendable {
    public var depth: Int
    public var title: String
    public init(depth: Int, title: String) {
        self.depth = depth
        self.title = title
    }
}

public enum FilePickerAction: Equatable, Sendable {
    /// A breadcrumb: back up to that depth.
    case crumb(Int)
    /// A click on an entry (`toggle`: ⌘-click, in a multiple choice).
    case select(String, toggle: Bool)
    /// A double click: into a folder, or choose the file.
    case open(String)
    /// Open or Save (Return in the name field).
    case commit
    case cancel
    /// Save As named a file that is there: replace it.
    case replace
    case browse
    case newFolder
    case createFolder
    case cancelNewFolder
    /// A thumbnail came into view: its picture, once.
    case thumbnail(String)
}

/// The picker's listing and crumbs, and the way back to main. Thread-safe: the tree reads it on its own thread.
public final class FilePickerStore: @unchecked Sendable {
    public static let shared = FilePickerStore()
    /// The grid's columns (the sheet is 600 wide) and a thumbnail's side.
    public static let columns = 5
    public static let cell: Float = 96

    public let model: FilePickerModel
    private let lock = NSLock()
    private var ids: [String] = []
    private var items: [String: FilePickerEntry] = [:]
    private var crumbList: [FilePickerCrumb] = []
    private let observers = ModelObservers()
    private let crumbObservers = ModelObservers()
    private var perform: @MainActor @Sendable (FilePickerAction) -> Void = { _ in }

    public init(model: FilePickerModel = FilePickerModel()) {
        self.model = model
    }

    public var changes: ModelObservers { self.observers }
    public var crumbChanges: ModelObservers { self.crumbObservers }

    /// The listing, in order: one row each.
    public var rows: [ModelsRowID] { self.lock.withLock { self.ids.map(ModelsRowID.init) } }
    public func item(_ id: String) -> FilePickerEntry? { self.lock.withLock { self.items[id] } }
    public var entries: [FilePickerEntry] { self.lock.withLock { self.ids.compactMap { self.items[$0] } } }

    /// The grid's rows: runs of `columns` entries, named by their first index.
    public var gridRows: [ModelsRowID] {
        self.lock.withLock { stride(from: 0, to: self.ids.count, by: Self.columns).map { ModelsRowID("g\($0)") } }
    }

    public func gridRow(_ row: String) -> [ModelsRowID] {
        guard let start = Int(row.dropFirst()) else { return [] }
        return self.lock.withLock {
            let from = min(start, self.ids.count), to = min(start + Self.columns, self.ids.count)
            return self.ids[from..<to].map(ModelsRowID.init)
        }
    }

    /// The listing: its entries, kept by id so one keeps its thumbnail while the folder is listed again.
    public func setEntries(_ new: [FilePickerEntry]) {
        let ids = new.map(\.id)
        let changed: Bool = self.lock.withLock {
            var kept: [String: FilePickerEntry] = [:]
            for e in new { kept[e.id] = self.items[e.id] ?? e }
            self.items = kept
            let changed = self.ids != ids
            self.ids = ids
            return changed
        }
        if changed { self.observers.notify() }
    }

    public var crumbs: [FilePickerCrumb] { self.lock.withLock { self.crumbList } }
    public var crumbRows: [ModelsRowID] {
        self.lock.withLock { self.crumbList.map { ModelsRowID("\($0.depth):\($0.title)") } }
    }

    public func setCrumbs(_ new: [FilePickerCrumb]) {
        let changed: Bool = self.lock.withLock {
            guard self.crumbList != new else { return false }
            self.crumbList = new
            return true
        }
        if changed { self.crumbObservers.notify() }
    }

    public func setActions(perform: @escaping @MainActor @Sendable (FilePickerAction) -> Void) {
        self.lock.withLock { self.perform = perform }
    }

    public func request(_ action: FilePickerAction) {
        let perform = self.lock.withLock { self.perform }
        DispatchQueue.main.async { perform(action) }
    }
}

/// The picker's sheet: 600 by 460, as the SwiftUI one was.
@Component
public final class FilePickerPanel: SingleChildElement {
    public static let width: Float = 600
    public static let height: Float = 460

    @Bindable let model: FilePickerModel
    let store: FilePickerStore
    @State var crumbList: [ModelsRowID] = [ModelsRowID("crumbs")]
    @State var listing: [ModelsRowID] = [ModelsRowID("listing")]

    public init(store: FilePickerStore = .shared) {
        self.model = store.model
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(self.model.title).font(Theme.current.typography.headline)
                    if !self.model.message.isEmpty {
                        Text(self.model.message)
                            .font(Theme.current.typography.callout)
                            .foregroundColor(.secondaryLabel)
                            .lineLimit(2)
                    }
                }
                Spacer()
                if self.model.rootCount > 1 {
                    Picker("", selection: $model.root) {
                        Text(self.model.firstRootTitle).tag("0")
                        Text(self.model.secondRootTitle).tag("1")
                    }
                    .pickerStyle(.segmented)
                    .accessibilityLabel("Location")
                    .frame(width: 220)
                }
            }
            HStack(spacing: 2) {
                VList(spacing: 0, items: self.crumbList) { _ in FilePickerCrumbs(store: self.store) }
                Spacer()
                if self.model.save {
                    if self.model.newFolderShown {
                        TextField("", text: $model.newFolderName, prompt: "Folder name")
                            .onSubmit { self.store.request(.createFolder) }
                            .frame(width: 160)
                        Button("Create") { self.store.request(.createFolder) }
                            .buttonStyle(.bordered)
                            .disabled(self.model.newFolderName.trimmingCharacters(in: .whitespaces).isEmpty)
                        Button("Cancel") { self.store.request(.cancelNewFolder) }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Cancel New Folder")
                    } else {
                        Button(action: { self.store.request(.newFolder) }) {
                            HStack(spacing: 4) {
                                Image(icon: .plus).frame(width: 10, height: 10)
                                Text("New Folder")
                            }
                        }
                        .buttonStyle(.borderless)
                        .help("Make a folder here")
                    }
                }
            }
            .frame(height: 24)
            ZStack {
                if self.model.empty {
                    VStack(spacing: 6) {
                        Image(icon: .folder).foregroundColor(.tertiaryLabel).frame(width: 28, height: 28)
                        Text("Nothing here").font(Theme.current.typography.headline).foregroundColor(.secondaryLabel)
                        Text("Use Browse in Finder… for files elsewhere on your Mac.")
                            .font(Theme.current.typography.callout)
                            .foregroundColor(.secondaryLabel)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if self.model.imagesOnly {
                    VList(spacing: 0, items: self.listing) { _ in FilePickerListing(store: self.store, grid: true) }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    VList(spacing: 0, items: self.listing) { _ in FilePickerListing(store: self.store, grid: false) }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.contentBackground, in: .rect(cornerRadius: Theme.current.radii.md))
            .border(.border, width: 0.5, in: .rect(cornerRadius: Theme.current.radii.md))
            if self.model.save {
                HStack(spacing: 8) {
                    Text("Save As").foregroundColor(.secondaryLabel)
                    TextField("", text: $model.name, prompt: "Name")
                        .onSubmit { self.store.request(.commit) }
                        .frame(width: 300)
                    Spacer()
                }
            }
            HStack(spacing: 8) {
                Button("Browse in Finder…") { self.store.request(.browse) }
                    .buttonStyle(.borderless)
                    .help("Choose with the system's panel, anywhere on your Mac")
                Spacer()
                Button("Cancel") { self.store.request(.cancel) }.buttonStyle(.bordered)
                Button(self.model.save ? "Save" : "Open") { self.store.request(.commit) }
                    .buttonStyle(.borderedProminent)
                    .disabled(!self.model.canCommit)
            }
        }
        .padding(20)
        .frame(width: FilePickerPanel.width, height: FilePickerPanel.height)
        .alert(self.model.replaceTitle, isPresented: $model.replaceShown) {
            Button("Cancel", role: .cancel) {}
            Button("Replace", role: .destructive) { self.store.request(.replace) }
        } message: {
            Text(self.model.replaceMessage)
        }
    }
}

/// The breadcrumbs: the root, then each folder under it; a click goes back up there.
@Component
public final class FilePickerCrumbs: SingleChildElement {
    let store: FilePickerStore
    @State var rows: [ModelsRowID] = []

    public init(store: FilePickerStore) {
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        HList(spacing: 2, items: self.rows) { row in FilePickerCrumbs.crumb(self.store, row.id) }
    }

    static func crumb(_ store: FilePickerStore, _ id: String) -> UIElement {
        let parts = id.split(separator: ":", maxSplits: 1)
        let depth = Int(parts.first ?? "") ?? 0
        let title = parts.count > 1 ? String(parts[1]) : ""
        let button = Button(title) { store.request(.crumb(depth)) }.buttonStyle(.borderless)
        guard depth > 0 else { return button }
        return HStack(spacing: 2) {
            Image(icon: .chevronRight).foregroundColor(.tertiaryLabel).frame(width: 7, height: 7)
            button
        }
    }

    public override func onMount(_ context: UIContext) {
        self.store.crumbChanges.add(self, token: 0)
        self.refresh()
    }

    public override func onUnmount(_ context: UIContext) {
        self.store.crumbChanges.remove(self)
    }

    public override func __modelDidChange(_ token: Int, _ animated: Bool) { self.refresh() }

    private func refresh() {
        let rows = self.store.crumbRows
        if rows != self.rows { self.rows = rows }
    }
}

/// The listing: rows, or a grid of thumbnails when the picker takes only images.
@Component
public final class FilePickerListing: SingleChildElement {
    let store: FilePickerStore
    let grid: Bool
    @State var rows: [ModelsRowID] = []
    @State var gridRows: [ModelsRowID] = []

    public init(store: FilePickerStore, grid: Bool) {
        self.store = store
        self.grid = grid
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        ScrollView {
            if self.grid {
                LazyVStack(alignment: .leading, spacing: 10, items: self.gridRows) { row in
                    FilePickerGridRow(store: self.store, row: row.id)
                }
                .padding(10)
            } else {
                LazyVStack(alignment: .leading, spacing: 0, items: self.rows) { row in
                    FilePickerRow(store: self.store, item: self.store.item(row.id) ?? FilePickerEntry(id: row.id))
                }
                .padding(.vertical, 6)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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
        if self.grid {
            let grid = self.store.gridRows
            if grid != self.gridRows { self.gridRows = grid }
        } else {
            let rows = self.store.rows
            if rows != self.rows { self.rows = rows }
        }
    }
}

/// A folder or file in the list: its kind's symbol, its name, when it changed (a chevron for a folder). A click
/// selects it (⌘-click adds to a multiple choice), a double click opens it.
@Component
public final class FilePickerRow: SingleChildElement {
    @Bindable let item: FilePickerEntry
    let store: FilePickerStore

    public init(store: FilePickerStore, item: FilePickerEntry) {
        self.item = item
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        ListRow(selected: self.item.selected, height: 24, spacing: 8, action: {}) {
            Image(nsImage: FilePickerIcons.symbol(self.item.symbol))
                .renderingMode(.template)
                .foregroundColor(self.item.isFolder ? .hue(.folder) : .secondaryLabel)
                .frame(width: 16, height: 16)
            Text(self.item.name).lineLimit(1)
            Spacer()
            if self.item.isFolder {
                Image(icon: .chevronRight).foregroundColor(.tertiaryLabel).frame(width: 7, height: 7)
            } else {
                Text(self.item.detail).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
            }
        }
        .onTap { input in self.tapped(input) }
    }

    func tapped(_ input: Input) {
        if input.clickCount >= 2 {
            self.store.request(.open(self.item.id))
        } else {
            self.store.request(.select(self.item.id, toggle: input.commandPressed))
        }
    }
}

/// A row of the thumbnail grid.
@Component
public final class FilePickerGridRow: SingleChildElement {
    let store: FilePickerStore
    let row: String
    @State var cells: [ModelsRowID] = []

    public init(store: FilePickerStore, row: String) {
        self.store = store
        self.row = row
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        HList(alignment: .top, spacing: 10, items: self.cells) { cell in
            FilePickerThumb(store: self.store, item: self.store.item(cell.id) ?? FilePickerEntry(id: cell.id))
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
        let cells = self.store.gridRow(self.row)
        if cells != self.cells { self.cells = cells }
    }
}

/// A picture (or a folder) in the grid: its thumbnail over its name, ringed in the accent while selected.
@Component
public final class FilePickerThumb: SingleChildElement {
    @Bindable let item: FilePickerEntry
    let store: FilePickerStore

    public init(store: FilePickerStore, item: FilePickerEntry) {
        self.item = item
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(spacing: 4) {
            ZStack {
                EmptyElement()
                    .frame(width: FilePickerStore.cell, height: FilePickerStore.cell)
                    .background(.fill, in: .rect(cornerRadius: Theme.current.radii.md))
                if self.item.hasThumbnail {
                    Image(nsImage: self.item.thumbnail)
                        .resizable()
                        .scaledToFill()
                        .frame(width: FilePickerStore.cell, height: FilePickerStore.cell)
                        .cornerRadius(Theme.current.radii.md)
                } else {
                    Image(nsImage: FilePickerIcons.symbol(self.item.symbol, size: 24))
                        .renderingMode(.template)
                        .foregroundColor(self.item.isFolder ? .hue(.folder) : .tertiaryLabel)
                }
            }
            .frame(width: FilePickerStore.cell, height: FilePickerStore.cell)
            .border(self.item.selected ? .accent : .separator, width: self.item.selected ? 2 : 0.5,
                    in: .rect(cornerRadius: Theme.current.radii.md))
            Text(self.item.name)
                .font(Theme.current.typography.footnote)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(width: FilePickerStore.cell + 4)
        }
        .onTap { input in self.tapped(input) }
        .help(self.item.name)
    }

    func tapped(_ input: Input) {
        if input.clickCount >= 2 {
            self.store.request(.open(self.item.id))
        } else {
            self.store.request(.select(self.item.id, toggle: input.commandPressed))
        }
    }

    /// In view: its picture, once.
    public override func onMount(_ context: UIContext) {
        if !self.item.hasThumbnail, !self.item.isFolder { self.store.request(.thumbnail(self.item.id)) }
    }
}

/// The listing's symbols, SF Symbols as templates, made once.
public enum FilePickerIcons {
    nonisolated(unsafe) private static var cache: [String: NSImage] = [:]
    private static let lock = NSLock()

    public static func symbol(_ name: String, size: CGFloat = 12) -> NSImage {
        let key = "\(name)@\(size)"
        return lock.withLock {
            if let image = cache[key] { return image }
            let symbol = switch name {
            case "folder": "folder.fill"
            case "photo": "photo"
            case "film": "film"
            case "waveform": "waveform"
            default: "doc.text"
            }
            let config = NSImage.SymbolConfiguration(pointSize: size, weight: .regular)
            let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(config) ?? NSImage()
            image.isTemplate = true
            cache[key] = image
            return image
        }
    }
}
