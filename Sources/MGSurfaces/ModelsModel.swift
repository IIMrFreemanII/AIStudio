import Foundation
import MetalGraphicsLib
import ReactiveUI

/// What the Models window shows (docs/metalgraphics-migration-plan.md, phase 3): a `@Model` the window's tree binds,
/// kept by the app's bridge on main from `ModelStore` and the link library. Each value is a plain copy; the app owns the
/// truth. The window's sheets and its dialog are here too, so the bridge (and automation) can present them.
@Model
public final class ModelsModel {
    public static let shared = ModelsModel()

    /// Where catalog downloads go, and where the LoRAs on this Mac are kept.
    public var modelsDirectory: String = ""
    public var loraFolder: String = ""

    // The Hugging Face token and the Civitai API key: saved or not, and what is typed (Save sends it; the app clears it).
    public var hfTokenSaved: Bool = false
    public var hfTokenDraft: String = ""
    public var civitaiSaved: Bool = false
    public var civitaiDraft: String = ""

    // The download sheet: the entry, "checking" (the file list), "ready" or "failed", and what it shows.
    public var downloadShown: Bool = false
    public var downloadID: String = ""
    public var downloadTitle: String = ""
    public var downloadState: String = "checking"
    /// A line per part: "Files: 12 from huggingface.co/org/repo".
    public var downloadFiles: String = ""
    public var downloadSize: String = ""
    public var downloadFree: String = ""
    public var downloadFits: Bool = true
    /// "Apache 2.0, FLUX.1 [dev] Non-Commercial License": what accepting means.
    public var downloadLicenses: String = ""
    public var downloadAccepted: Bool = false
    public var downloadError: String = ""

    // Moving a catalog download to the Trash: the dialog.
    public var trashShown: Bool = false
    public var trashID: String = ""
    public var trashTitle: String = ""
    public var trashMessage: String = ""

    // Renaming a library item: the sheet.
    public var renameShown: Bool = false
    public var renameID: String = ""
    public var renameDraft: String = ""

    public init() {}
}

/// A catalog entry's row: what it is and where its download stands.
@Model
public final class ModelsCatalogItem {
    public var id: String = ""
    public var name: String = ""
    public var notes: String = ""
    /// `CatalogEntry.Kind`: "image", "video", "music", "speech" or "sound".
    public var kind: String = "image"
    public var gated: Bool = false
    public var supported: Bool = true
    /// "notInstalled", "checking", "downloading", "installed" or "failed".
    public var state: String = "notInstalled"
    /// "Installed · about 20.5 GB": the quiet line under the notes, before the license.
    public var details: String = ""
    public var license: String = ""
    public var progress: Double = 0
    public var progressText: String = ""
    public var failure: String = ""
    /// An image model, which Use makes the workflow's.
    public var isImage: Bool = false
    /// Unfinished files from an earlier download: Resume… instead of Download….
    public var resumable: Bool = false

    public init(id: String) {
        self.id = id
    }
}

/// One command of a library item's menu, as the app works it out: `action` is what the bridge runs
/// (`ModelsStore.requestLibrary`). A family entry goes in the Family submenu.
public struct LibraryMenuEntry: Equatable, Sendable {
    public enum Kind: Equatable, Sendable { case item, separator, family }
    public var kind: Kind
    public var title: String
    public var action: String
    public var enabled: Bool
    public var checked: Bool
    public var destructive: Bool

    public init(_ title: String, _ action: String, enabled: Bool = true, checked: Bool = false, destructive: Bool = false,
                kind: Kind = .item) {
        self.kind = kind
        self.title = title
        self.action = action
        self.enabled = enabled
        self.checked = checked
        self.destructive = destructive
    }

    public static let separator = LibraryMenuEntry("", "", kind: .separator)
}

/// A library item's row: a model from a link or a LoRA.
@Model
public final class ModelsLibraryItem {
    public var id: String = ""
    public var title: String = ""
    /// The family's name ("FLUX.1", "Any").
    public var family: String = ""
    public var size: String = ""
    /// Where it is: "Mac ✓ · Studio GPU ↓ Downloading 41 %".
    public var places: String = ""
    public var triggerWords: String = ""
    /// The thumbnail's file, "" when none; read when the row is made.
    public var thumbnail: String = ""
    public var menu: [LibraryMenuEntry] = []

    public init(id: String) {
        self.id = id
    }
}

/// A model folder added by hand.
@Model
public final class ModelsFolderItem {
    public var path: String = ""
    public var name: String = ""
    /// The class it was recognized as, or why not.
    public var detail: String = ""
    /// A class the app runs: Use for Images.
    public var usable: Bool = false

    public init(path: String) {
        self.path = path
    }
}

/// A row of one of the window's lists: the item's id (a catalog id, a library id or a folder's path).
public struct ModelsRowID: Identifiable, Equatable, Sendable {
    public let id: String
    public init(_ id: String) { self.id = id }
}

/// The window's lists.
public enum ModelsList: Sendable {
    case catalog, linkModels, loras, folders
}

/// What the Models window asks the app to do on main.
public enum ModelsAction: Equatable, Sendable {
    case openModelsFolder
    /// Download… or Resume…: the sheet, after the file list.
    case download(String)
    case startDownload
    case stop(String)
    case use(String)
    case showInFinder(String)
    /// Delete…: the dialog.
    case trash(String)
    case confirmTrash
    case openLicense(String)
    /// Add from Link… in a section: "lora" or "model".
    case addFromLink(String)
    case addFile
    case addFolder
    case removeFolder(String)
    case useFolder(String)
    case rename
    case saveHFToken, removeHFToken, saveCivitaiKey, removeCivitaiKey
}

/// The Models window's store: the model, the lists' items (each list a `@State` mirror, subscribed by hand), and the
/// way back to main.
public final class ModelsStore: @unchecked Sendable {
    public static let shared = ModelsStore()

    public let model: ModelsModel
    private let lock = NSLock()
    private var lists: [ModelsList: [String]] = [:]
    private var catalog: [String: ModelsCatalogItem] = [:]
    private var library: [String: ModelsLibraryItem] = [:]
    private var folders: [String: ModelsFolderItem] = [:]
    private var observers: [ModelsList: ModelObservers] = [
        .catalog: ModelObservers(), .linkModels: ModelObservers(), .loras: ModelObservers(), .folders: ModelObservers(),
    ]
    private var perform: @MainActor @Sendable (ModelsAction) -> Void = { _ in }
    private var libraryAction: @MainActor @Sendable (String, String) -> Void = { _, _ in }

    public init(model: ModelsModel = .shared) {
        self.model = model
    }

    /// Notified when a list's rows change (not when an item does: its row reads it).
    public func changes(_ list: ModelsList) -> ModelObservers { self.observers[list]! }

    public func rows(_ list: ModelsList) -> [ModelsRowID] {
        self.lock.withLock { (self.lists[list] ?? []).map(ModelsRowID.init) }
    }

    public func catalogItem(_ id: String) -> ModelsCatalogItem? { self.lock.withLock { self.catalog[id] } }
    public func libraryItem(_ id: String) -> ModelsLibraryItem? { self.lock.withLock { self.library[id] } }
    public func folderItem(_ path: String) -> ModelsFolderItem? { self.lock.withLock { self.folders[path] } }

    public var catalogItems: [ModelsCatalogItem] { self.lock.withLock { (self.lists[.catalog] ?? []).compactMap { self.catalog[$0] } } }
    public func libraryItems(_ list: ModelsList) -> [ModelsLibraryItem] {
        self.lock.withLock { (self.lists[list] ?? []).compactMap { self.library[$0] } }
    }
    public var folderItems: [ModelsFolderItem] { self.lock.withLock { (self.lists[.folders] ?? []).compactMap { self.folders[$0] } } }

    /// From the app's bridge, on main: the items of the catalog, in order. Items kept by id keep their rows.
    public func setCatalog(_ items: [ModelsCatalogItem]) {
        self.set(.catalog, items.map(\.id)) { for item in items { self.catalog[item.id] = item } }
    }

    public func setLibrary(_ list: ModelsList, _ items: [ModelsLibraryItem]) {
        self.set(list, items.map(\.id)) { for item in items { self.library[item.id] = item } }
    }

    public func setFolders(_ items: [ModelsFolderItem]) {
        self.set(.folders, items.map(\.path)) {
            self.folders = [:]
            for item in items { self.folders[item.path] = item }
        }
    }

    private func set(_ list: ModelsList, _ ids: [String], _ store: () -> Void) {
        let changed: Bool = self.lock.withLock {
            store()
            let changed = self.lists[list] != ids
            self.lists[list] = ids
            return changed
        }
        if changed { self.observers[list]!.notify() }
    }

    public func setActions(
        perform: @escaping @MainActor @Sendable (ModelsAction) -> Void,
        library: @escaping @MainActor @Sendable (String, String) -> Void
    ) {
        self.lock.withLock {
            self.perform = perform
            self.libraryAction = library
        }
    }

    /// From a tree, on its window thread: runs on main.
    public func request(_ action: ModelsAction) {
        let perform = self.lock.withLock { self.perform }
        DispatchQueue.main.async { perform(action) }
    }

    /// A library item's menu command (`LibraryMenuEntry.action`).
    public func requestLibrary(_ id: String, _ action: String) {
        let run = self.lock.withLock { self.libraryAction }
        DispatchQueue.main.async { run(id, action) }
    }
}
