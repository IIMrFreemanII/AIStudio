import Foundation
import MetalGraphicsLib
import ReactiveUI

/// What the sidebar's Workflows panel shows beyond its rows: the search, the empty text and the rename sheet. The
/// app's bridge keeps it in step with `AppModel`.
@Model
public final class WorkflowsModel {
    public static let shared = WorkflowsModel()

    public var query: String = ""
    /// The library holds no saved workflow.
    public var libraryEmpty: Bool = true

    // Rename (a saved workflow or a folder)
    public var renameShown: Bool = false
    public var renameTitle: String = ""
    public var renameDraft: String = ""

    public init() {}
}

/// One row of the panel: the OPEN section's title, an open workflow, the divider under them, a folder of the library
/// or a saved workflow.
@Model
public final class WorkflowRowItem {
    /// "header", "open:" and a tab's id, "divider", "folder:" or "wf:" and a path.
    public var id: String = ""
    /// "header", "open", "divider", "folder" or "workflow".
    public var kind: String = "workflow"
    public var name: String = ""
    /// How deep in the library's folders.
    public var depth: Int = 0
    /// A folder shows what is in it.
    public var expanded: Bool = false
    /// The open workflow in front, or the saved one it is.
    public var selected: Bool = false
    /// An open workflow that is running now.
    public var running: Bool = false
    /// An open workflow with changes not saved.
    public var dirty: Bool = false
    /// An open workflow saved to a file (its menu says Save, not Save…, and has Reveal in Finder).
    public var saved: Bool = false
    /// A saved workflow open in a tab.
    public var isOpen: Bool = false
    /// An open workflow's menu: whether another is open to close.
    public var canCloseOthers: Bool = false
    /// The tooltip: an open workflow's file, or "Not saved yet".
    public var help: String = ""

    public init(id: String) {
        self.id = id
    }
}

/// What the panel asks main to do. Library items are named by their path, open workflows by their tab's id.
public enum WorkflowsAction: Equatable, Sendable {
    /// A folder in the library (nil: at its top).
    case newFolder(String?)
    case openLibraryFolder
    case refresh
    /// The OPEN section's +: the preset gallery.
    case newFromPreset
    case activate(String)
    case close(String)
    case closeOthers(String)
    case save(String)
    case duplicateTab(String)
    case revealTab(String)
    case toggleFolder(String)
    case open(String)
    case rename(String)
    case confirmRename
    case duplicate(String)
    /// A workflow or folder moved into a folder (its path), by a drag or the menu.
    case move(String, to: String)
    case reveal(String)
    case trash(String)
    /// Files dropped from Finder (or dragged in the panel) on the library's top.
    case moveToTop([URL])
}

/// The panel's rows and the way back to main. Thread-safe: the tree reads it on its own thread.
public final class WorkflowsStore: @unchecked Sendable {
    public static let shared = WorkflowsStore()

    public let model: WorkflowsModel
    private let lock = NSLock()
    private var ids: [String] = []
    private var items: [String: WorkflowRowItem] = [:]
    /// The library's folders, for a workflow's Move to menu: (title, path).
    private var folders: [(String, String)] = []
    private var root: String = ""
    private let observers = ModelObservers()
    private var perform: @MainActor @Sendable (WorkflowsAction) -> Void = { _ in }

    public init(model: WorkflowsModel = .shared) {
        self.model = model
    }

    public var changes: ModelObservers { self.observers }

    public var rows: [ModelsRowID] { self.lock.withLock { self.ids.map(ModelsRowID.init) } }

    public func item(_ id: String) -> WorkflowRowItem? { self.lock.withLock { self.items[id] } }

    public var allItems: [WorkflowRowItem] { self.lock.withLock { self.ids.compactMap { self.items[$0] } } }

    /// The rows, in order; an item no row holds any more is dropped.
    public func setRows(_ new: [WorkflowRowItem]) {
        let ids = new.map(\.id)
        let changed: Bool = self.lock.withLock {
            self.items = Dictionary(new.map { ($0.id, $0) }) { a, _ in a }
            let changed = self.ids != ids
            self.ids = ids
            return changed
        }
        if changed { self.observers.notify() }
    }

    /// The library's top folder and its folders below, for the Move to menu.
    public var libraryRoot: String { self.lock.withLock { self.root } }
    public var folderChoices: [(title: String, path: String)] { self.lock.withLock { self.folders.map { ($0.0, $0.1) } } }

    public func setFolders(root: String, _ folders: [(String, String)]) {
        self.lock.withLock {
            self.root = root
            self.folders = folders
        }
    }

    public func setActions(perform: @escaping @MainActor @Sendable (WorkflowsAction) -> Void) {
        self.lock.withLock { self.perform = perform }
    }

    public func request(_ action: WorkflowsAction) {
        let perform = self.lock.withLock { self.perform }
        DispatchQueue.main.async { perform(action) }
    }
}
