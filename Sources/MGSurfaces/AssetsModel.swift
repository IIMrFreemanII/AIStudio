import AppKit
import Foundation
import MetalGraphicsLib
import ReactiveUI

/// What the sidebar's Assets panel shows beyond its files: the tab, each tab's search and filters, the empty texts and
/// the rename sheet. The app's bridge keeps it in step with `AppModel` and `AppDefaults`.
@Model
public final class AssetsModel {
    public static let shared = AssetsModel()

    /// "input" (files to use in workflows) or "output" (everything generated).
    public var tab: String = "input"

    // Input
    public var inputQuery: String = ""
    /// "all", or an `AssetKind` raw value.
    public var inputFilter: String = "all"
    /// The input folder has no files at all.
    public var inputEmpty: Bool = true
    /// The input folder, for the empty text.
    public var inputFolder: String = ""

    // Output
    public var outputQuery: String = ""
    public var favoritesOnly: Bool = false
    public var gridLayout: Bool = false
    /// The workflow the list shows; "" for all of them.
    public var workflow: String = ""
    /// The output folder has no results at all.
    public var outputEmpty: Bool = true
    /// Results exist, but none matches the search and filters.
    public var outputNoMatch: Bool = false

    // Rename (an input file)
    public var renameShown: Bool = false
    public var renameTitle: String = ""
    public var renameDraft: String = ""

    public init() {}
}

/// One file of either tab: an input asset or a result.
@Model
public final class AssetCell {
    /// Its path: the id the store and the commands use.
    public var id: String = ""
    /// "image", "mask", "video", "audio" or "model3d".
    public var kind: String = "image"
    /// An input asset's path in the input folder; a result's prompt, or its file name.
    public var title: String = ""
    /// A result's workflow and when it was made.
    public var detail: String = ""
    /// Shown in the results pane now.
    public var selected: Bool = false
    /// The image the shown one is compared with (⌘-click): a result only.
    public var compared: Bool = false
    public var favorite: Bool = false
    public var hasThumbnail: Bool = false
    public var thumbnail: NSImage = NSImage()
    /// A sound's waveform, for its thumbnail.
    public var peaks: [Float] = []
    /// An input asset's menu: what its Add to Workflow item adds, and whether the workflow takes it as a reference
    /// image or a first frame now.
    public var loadTitle: String = ""
    public var canReference: Bool = false
    public var canFirstFrame: Bool = false
    /// A result's menu: whether Compare with Shown Image can run (an image is shown, and it is another).
    public var canCompare: Bool = false

    public init(id: String) {
        self.id = id
    }
}

/// Which tab's files.
public enum AssetsList: Sendable {
    case input, output
}

/// What the panel asks main to do. Files are named by their path.
public enum AssetsAction: Equatable, Sendable {
    case importFiles
    /// Files dropped from Finder on the input grid.
    case importURLs([URL])
    case openInputFolder
    case refreshInput
    case openOutputFolder
    case refreshOutput
    /// A click on an input file (`viewer`: a double click).
    case showInput(String, viewer: Bool)
    case addToWorkflow(String)
    case useAsReference(String)
    case useAsFirstFrame(String)
    case rename(String)
    case confirmRename
    case revealInput(String)
    case trashInput(String)
    /// A click on a result: `compare` with ⌘ held, `viewer` on a double click.
    case showOutput(String, viewer: Bool, compare: Bool)
    case restoreGraph(String)
    case copyToInput(String)
    case toggleFavorite(String)
    case revealOutput(String)
    case trashOutput(String)
    /// The workflow the Output list shows ("" for all).
    case setWorkflow(String)
    /// A cell came into view: its thumbnail, once.
    case thumbnail(String)
}

/// The panel's files and the way back to main. Thread-safe: the tree reads it on its own thread.
///
/// Each tab keeps the ids that pass its search and filters. A grid's rows are runs of `columns` of them, as many as
/// fit the panel's width (`setWidth`); a row is named "r", the column count and its first index, so a change of width
/// makes new rows.
public final class AssetsStore: @unchecked Sendable {
    public static let shared = AssetsStore()
    /// A grid cell's side and the gap between cells: input files, results.
    public static let inputCell: Float = 112
    public static let outputCell: Float = 72
    public static let inputSpacing: Float = 8
    public static let outputSpacing: Float = 6

    public let model: AssetsModel
    private let lock = NSLock()
    private var ids: [AssetsList: [String]] = [.input: [], .output: []]
    private var columns: [AssetsList: Int] = [.input: 2, .output: 3]
    private var items: [String: AssetCell] = [:]
    private var known: [AssetsList: Set<String>] = [:]
    private let inputObservers = ModelObservers()
    private let outputObservers = ModelObservers()
    private var workflows: [String] = []
    private var perform: @MainActor @Sendable (AssetsAction) -> Void = { _ in }

    public init(model: AssetsModel = .shared) {
        self.model = model
    }

    public func changes(_ list: AssetsList) -> ModelObservers {
        list == .input ? self.inputObservers : self.outputObservers
    }

    /// The files the tab shows, in order.
    public func cells(_ list: AssetsList) -> [ModelsRowID] {
        self.lock.withLock { (self.ids[list] ?? []).map(ModelsRowID.init) }
    }

    public func item(_ id: String) -> AssetCell? { self.lock.withLock { self.items[id] } }

    public func allItems(_ list: AssetsList) -> [AssetCell] {
        self.lock.withLock { (self.ids[list] ?? []).compactMap { self.items[$0] } }
    }

    /// The grid's rows.
    public func rows(_ list: AssetsList) -> [ModelsRowID] {
        self.lock.withLock {
            let n = self.columns[list] ?? 1
            let count = self.ids[list]?.count ?? 0
            return stride(from: 0, to: count, by: n).map { ModelsRowID("r\(n):\($0)") }
        }
    }

    /// The cells of a grid row.
    public func row(_ list: AssetsList, _ row: String) -> [ModelsRowID] {
        let parts = row.dropFirst().split(separator: ":").compactMap { Int($0) }
        guard parts.count == 2 else { return [] }
        return self.lock.withLock {
            let ids = self.ids[list] ?? []
            let start = min(parts[1], ids.count), end = min(parts[1] + parts[0], ids.count)
            return ids[start..<end].map(ModelsRowID.init)
        }
    }

    public func columnCount(_ list: AssetsList) -> Int { self.lock.withLock { self.columns[list] ?? 1 } }

    /// The width the grid has: as many columns as fit.
    public func setWidth(_ list: AssetsList, _ width: Float) {
        let cell = list == .input ? Self.inputCell : Self.outputCell
        let gap = list == .input ? Self.inputSpacing : Self.outputSpacing
        let n = max(1, Int((width + gap) / (cell + gap)))
        let changed: Bool = self.lock.withLock {
            guard self.columns[list] != n else { return false }
            self.columns[list] = n
            return true
        }
        if changed { self.changes(list).notify() }
    }

    /// A tab's files: `all` of them, kept by id so a file keeps its thumbnail while a search hides it, and the ids
    /// of those `shown`, in order. An item neither tab holds is dropped.
    public func setCells(_ list: AssetsList, all: [AssetCell], shown: [String]) {
        let changed: Bool = self.lock.withLock {
            self.known[list] = Set(all.map(\.id))
            for item in all { self.items[item.id] = item }
            let kept = (self.known[.input] ?? []).union(self.known[.output] ?? [])
            self.items = self.items.filter { kept.contains($0.key) }
            let changed = self.ids[list] != shown
            self.ids[list] = shown
            return changed
        }
        if changed { self.changes(list).notify() }
    }

    /// The workflows the Output list can show, for its menu.
    public var workflowNames: [String] { self.lock.withLock { self.workflows } }

    public func setWorkflows(_ names: [String]) {
        self.lock.withLock { self.workflows = names }
    }

    public func setActions(perform: @escaping @MainActor @Sendable (AssetsAction) -> Void) {
        self.lock.withLock { self.perform = perform }
    }

    public func request(_ action: AssetsAction) {
        let perform = self.lock.withLock { self.perform }
        DispatchQueue.main.async { perform(action) }
    }
}
