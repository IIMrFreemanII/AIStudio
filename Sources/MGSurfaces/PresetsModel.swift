import AppKit
import Foundation
import MetalGraphicsLib
import ReactiveUI

/// What the Presets panel, the gallery (⌘N) and the Save as Preset sheet show beyond the presets themselves: which
/// sheet is up, the gallery's search, and the sheet's fields. The app's bridge keeps it in step with `AppModel`.
@Model
public final class PresetsModel {
    public static let shared = PresetsModel()

    /// The gallery (File › New Workflow from Preset…, ⌘N) shows.
    public var galleryShown: Bool = false
    /// What the gallery's search field holds; the bridge filters the cards by it.
    public var query: String = ""
    /// No preset matches the search.
    public var noMatches: Bool = false

    /// The Save as Preset sheet shows.
    public var saveShown: Bool = false
    public var saveName: String = ""
    /// A `Preset.Category` raw value.
    public var saveCategory: String = "image"
    public var saveSummary: String = ""
    /// Where presets are saved, for the sheet's note.
    public var presetsFolder: String = ""

    public init() {}
}

/// One preset: a row of the panel and a card of the gallery.
@Model
public final class PresetItem {
    public var id: String = ""
    public var name: String = ""
    /// The model's display name, e.g. "FLUX.1 [dev]".
    public var modelName: String = ""
    public var summary: String = ""
    /// A `Preset.Category` raw value: its hue.
    public var category: String = "image"
    /// Its models are on this Mac, and the server it needs is set up.
    public var available: Bool = true
    /// What it lacks, as the gallery's button says it: "Get Model…" or "Add GPU Server…".
    public var missingLabel: String = "Get Model…"
    /// Only a GPU server is missing (the panel's button then says Add, not Get).
    public var needsServer: Bool = false
    public var isBuiltIn: Bool = true
    public var hasThumbnail: Bool = false
    /// The card's picture, when the preset has one (a user preset's latest result).
    public var thumbnail: NSImage = NSImage()

    public init(id: String) {
        self.id = id
    }
}

/// What the panel, the gallery and the sheet ask main to do.
public enum PresetsAction: Equatable, Sendable {
    /// A preset in a new tab (an available one).
    case open(String)
    /// What a preset lacks: the Models window, or the Servers panel for a GPU server.
    case getModel(String)
    /// One of your presets, deleted.
    case delete(String)
    case showGallery
    case showSave
    /// The gallery's Blank Text to Image.
    case blank
    /// The gallery's Open Workflow…
    case openWorkflow
    /// The sheet's Save Preset.
    case save
}

/// The panel's and the gallery's rows and the way back to main. Thread-safe: the trees read it on their own threads.
///
/// The panel's rows are a category's title ("h:" and the category) or a preset (its id). The gallery's are a title,
/// or a row of up to `galleryColumns` cards ("c:", the category and the row's index).
public final class PresetsStore: @unchecked Sendable {
    public static let shared = PresetsStore()
    /// Cards across the gallery's 820-point width, as SwiftUI's adaptive 190–230 grid made it.
    public static let galleryColumns = 3

    public let model: PresetsModel
    private let lock = NSLock()
    private var panelIDs: [String] = []
    private var galleryIDs: [String] = []
    private var cardRows: [String: [String]] = [:]
    private var items: [String: PresetItem] = [:]
    private let panelObservers = ModelObservers()
    private let galleryObservers = ModelObservers()
    private var perform: @MainActor @Sendable (PresetsAction) -> Void = { _ in }

    public init(model: PresetsModel = .shared) {
        self.model = model
    }

    public var panelChanges: ModelObservers { self.panelObservers }
    public var galleryChanges: ModelObservers { self.galleryObservers }

    public var panelRows: [ModelsRowID] { self.lock.withLock { self.panelIDs.map(ModelsRowID.init) } }
    public var galleryRows: [ModelsRowID] { self.lock.withLock { self.galleryIDs.map(ModelsRowID.init) } }

    /// The cards of a gallery row, by preset id.
    public func cards(_ row: String) -> [ModelsRowID] {
        self.lock.withLock { (self.cardRows[row] ?? []).map(ModelsRowID.init) }
    }

    public func item(_ id: String) -> PresetItem? { self.lock.withLock { self.items[id] } }

    public var allItems: [PresetItem] { self.lock.withLock { self.panelIDs.compactMap { self.items[$0] } } }

    /// The presets, in the panel's order, grouped by `categories` (raw values, in order); an item no row holds any
    /// more is dropped.
    public func setPresets(_ new: [PresetItem], categories: [String]) {
        var ids: [String] = []
        for c in categories {
            let inside = new.filter { $0.category == c }
            guard !inside.isEmpty else { continue }
            ids.append("h:" + c)
            ids += inside.map(\.id)
        }
        let changed: Bool = self.lock.withLock {
            self.items = Dictionary(new.map { ($0.id, $0) }) { a, _ in a }
            let changed = self.panelIDs != ids
            self.panelIDs = ids
            return changed
        }
        if changed { self.panelObservers.notify() }
    }

    /// The gallery's cards: `matches` (ids) grouped by `categories`, in rows of `galleryColumns`.
    public func setGallery(_ matches: [String], categories: [String]) {
        var ids: [String] = []
        var rows: [String: [String]] = [:]
        let changed: Bool = self.lock.withLock {
            for c in categories {
                let inside = matches.filter { self.items[$0]?.category == c }
                guard !inside.isEmpty else { continue }
                ids.append("h:" + c)
                for (i, start) in stride(from: 0, to: inside.count, by: Self.galleryColumns).enumerated() {
                    let id = "c:\(c):\(i)"
                    ids.append(id)
                    rows[id] = Array(inside[start..<min(start + Self.galleryColumns, inside.count)])
                }
            }
            let changed = self.galleryIDs != ids || self.cardRows != rows
            self.galleryIDs = ids
            self.cardRows = rows
            return changed
        }
        if changed { self.galleryObservers.notify() }
    }

    public func setActions(perform: @escaping @MainActor @Sendable (PresetsAction) -> Void) {
        self.lock.withLock { self.perform = perform }
    }

    public func request(_ action: PresetsAction) {
        let perform = self.lock.withLock { self.perform }
        DispatchQueue.main.async { perform(action) }
    }
}

/// A preset category's name and hue, as the app's SwiftUI views had them.
public enum PresetCategoryStyle {
    public static let order = ["image", "video", "sound", "music", "speech", "model3d"]

    public static func title(_ category: String) -> String {
        switch category {
        case "image": "Image"
        case "video": "Video"
        case "sound": "Sound"
        case "music": "Music"
        case "speech": "Speech"
        case "model3d": "3D"
        default: category.capitalized
        }
    }

    public static func hue(_ category: String) -> ThemeHue {
        switch category {
        case "image": .blue
        case "video": .red
        case "sound": .teal
        case "music": .pink
        case "speech": .indigo
        case "model3d": .yellow
        default: .gray
        }
    }

    /// The letter on a preset's badge: its category's first.
    public static func letter(_ category: String) -> String {
        category == "model3d" ? "3" : String(self.title(category).prefix(1))
    }
}
