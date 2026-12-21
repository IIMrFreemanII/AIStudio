import AppKit
import Foundation
import MetalGraphicsLib
import MGChat
import MGSurfaces
import ReactiveUI

// 3D Objects, drawn by MetalGraphics (docs/metalgraphics-migration-plan.md, phase 5.8): the sidebar's 3D Objects
// panel and the open object's workspace in the window's centre (the agent's chat, the viewer with its tools, the
// object's panel, the cost sheet). The truth stays in the app's `Objects3DModel` and `Object3DDocument` on main; its
// bridge mirrors what these show into the models below, reads back what their fields write, and does what their
// buttons ask (`Objects3DAction`) through the model's own calls, as the SwiftUI views did. The viewer's pictures are
// MGSurfaces' viewports ("object", "object-compare").

/// The 3D Objects panel: whether there is any object, and Move to Trash's question.
@Model
public final class Objects3DPanelModel {
    public var empty: Bool = true
    public var trashTitle: String = ""
    public var trashShown: Bool = false

    public init() {}
}

/// A saved object in the panel: open ones are marked, the one in front selected.
@Model
public final class Object3DRowItem {
    public var id: String = ""
    public var name: String = ""
    /// "3 versions", "No model yet".
    public var detail: String = ""
    public var open: Bool = false
    public var active: Bool = false

    public init(id: String) { self.id = id }
}

/// A picture tile: a reference, a concept, a side view, or a version's poster.
@Model
public final class Object3DTileItem {
    public var id: String = ""
    public var image: NSImage = NSImage()
    public var hasImage: Bool = false
    /// The chosen concept, the version shown.
    public var chosen: Bool = false
    /// Under the tile: a version's "v3" or a side's name; a second line (how a view was made).
    public var title: String = ""
    public var detail: String = ""
    /// A version's origin symbol (cube, paintbrush, slider, import).
    public var symbol: String = ""
    public var help: String = ""
    /// Its place in its list (the anchors count from 0), a version's number, a side's raw value.
    public var index: Int = 0
    public var key: String = ""

    public init(id: String) { self.id = id }
}

/// A pin on the shown version: its note (what needs fixing) and whether it is resolved.
@Model
public final class Object3DPinItem {
    public var id: String = ""
    public var note: String = ""
    public var resolved: Bool = false
    public var index: Int = 0
    /// The pin was just placed: its note takes the keyboard.
    public var focus: Bool = false

    public init(id: String) { self.id = id }
}

/// The object in front, as its workspace shows it. Fields a control writes (the name, the brief, the forms' fields,
/// the pins' notes, the bars' pickers) come back to the bridge; the rest it computes.
@Model
public final class Object3DWorkspaceModel {
    // The shell
    public var shown: Bool = false
    public var objectID: String = ""
    public var name: String = ""
    public var renaming: Bool = false
    public var draftName: String = ""
    /// The agent's column: its chat (`ChatSurfaceStore`'s id, "" while it has none) and whether it is hidden.
    public var chatID: String = ""
    public var chatHidden: Bool = false
    /// Ask over: jobs estimated under it run without a cost sheet.
    public var askOverTitle: String = ""
    public var askOverChoices: [MovieChoice] = []
    public var busy: Bool = false
    public var jobShown: Bool = false
    public var jobTitle: String = ""
    public var jobDetail: String = ""
    public var error: String = ""
    /// The object's cost sheet is up.
    public var gateShown: Bool = false

    // The viewer
    /// A full-window viewer covers the workspace: its viewports stop drawing.
    public var covered: Bool = false
    /// The object has a version: the tools and the viewer show; else the empty state.
    public var hasVersion: Bool = false
    /// The shown version's GLB is on disk.
    public var hasModel: Bool = true
    /// The empty state's Make 3D (a picture to model from).
    public var canMake: Bool = false
    /// `Model3DViewMode`'s raw value.
    public var viewMode: String = "textured"
    public var pinMode: Bool = false
    public var guideMode: Bool = false
    public var detailMode: Bool = false
    public var retopoMode: Bool = false
    /// The chip over the viewer: "v3", or "v3 · Quad remesh…" while comparing.
    public var versionChip: String = ""
    /// Compare: the other version (its chip and whether its model is there), and the menu.
    public var compareShown: Bool = false
    public var compareChip: String = ""
    public var compareHasModel: Bool = true
    public var compareTitle: String = "Compare"
    public var compareChoices: [MovieChoice] = []
    /// "v3 · Quad remesh · 4,800 quads · 32 × 120 × 28 cm · ray tracing 12/64".
    public var caption: String = ""

    // The guide loops' bar
    public var guideText: String = ""
    public var guidePoints: Int = 0
    public var findingLoops: Bool = false
    public var guideCount: Int = 0
    public var confirmClearGuides: Bool = false
    // The detail stamps' bar
    public var detailText: String = ""
    public var detailCount: Int = 0
    /// "more" or "less".
    public var detailMore: String = "more"
    /// "0.05", "0.08", "0.15".
    public var detailSize: String = "0.08"
    public var confirmClearDetail: Bool = false

    // The Adjust form
    public var adjustShown: Bool = false
    /// The size in centimetres as typed, along `adjustAxis`.
    public var adjustSize: String = ""
    /// height, width, depth, longest.
    public var adjustAxis: String = "height"
    public var adjustRotate: [Double] = [0, 0, 0]
    /// keep, bottom, center, ground.
    public var adjustPivot: String = "keep"
    public var adjustFaces: String = ""
    public var adjustFacesHint: String = ""
    public var adjustSummary: String = ""
    public var adjustCanApply: Bool = false

    // The Quads form
    public var quadsShown: Bool = false
    public var quadsTarget: String = "5000"
    /// off, auto, x, y, z.
    public var quadsSymmetry: String = "off"
    public var quadsSharpEdges: Bool = true
    public var quadsHardSurface: Bool = false
    public var quadsSupportLoops: Bool = false
    public var quadsTriangles: Bool = false
    public var quadsNormalMap: Bool = true
    public var quadsCharacterLoops: Bool = false
    /// "0", "0.4", "0.8".
    public var quadsAdaptive: String = "0"
    /// field, patches.
    public var quadsLayout: String = "field"
    public var quadsGuides: String = ""
    public var quadsStamps: String = ""
    public var quadsCanRemesh: Bool = true

    // The Make 3D / Redo Texture form, from the empty state's button, the concepts' Make 3D… or Redo Texture…, and
    // Make Views
    public var makeEmptyShown: Bool = false
    public var makeShown: Bool = false
    public var retextureShown: Bool = false
    public var makeFaces: String = "40000"
    public var makeTexture: Bool = true
    /// "2048" or "4096".
    public var makeTextureSize: String = "2048"
    public var multiView: Bool = false
    public var sideViewCount: Int = 0
    public var multiViewHint: String = ""
    public var hasPicture: Bool = false
    public var makeViewsShown: Bool = false
    /// qwen, h3-image, mv-adapter.
    public var viewsMethod: String = "qwen"
    public var viewsMethodTitle: String = ""
    public var viewsLeft: Bool = true
    public var viewsBack: Bool = true
    public var viewsRight: Bool = true
    public var viewsFront: Bool = false
    public var canMakeViews: Bool = false

    // The retopology bar
    /// "start" (Edit These Quads, Auto Remesh First, Start Empty), "loading", or "editing".
    public var retopoState: String = "start"
    public var retopoHasQuads: Bool = false
    public var retopoStatus: String = ""
    /// vertices, faces.
    public var retopoSelect: String = "vertices"
    /// draw, strokes, select, relax, loopCut.
    public var retopoTool: String = "select"
    /// strip, contour, fill, bridge.
    public var retopoStroke: String = "strip"
    public var retopoSymmetryTitle: String = "Symmetry: Off"
    public var retopoXray: Bool = false
    public var retopoPicks: Int = 0
    public var retopoContourOpen: Bool = false
    public var retopoStripWidth: Double = 30
    public var retopoContourCount: Int = 8
    public var retopoBridgeSegments: Int = 1
    public var retopoBrushRadius: Double = 60
    public var retopoBrushStrength: Double = 0.5
    public var retopoLoopSelected: Bool = false
    public var retopoSlide: Double = 0
    public var retopoCanMerge: Bool = false
    public var retopoSelected: Int = 0
    public var retopoCanUndo: Bool = false
    public var retopoCanRedo: Bool = false
    public var retopoCanSave: Bool = false
    public var retopoEdits: Int = 0
    public var confirmDiscard: Bool = false

    // The object's panel
    public var brief: String = ""
    public var spent: String = ""
    public var referencesEmpty: Bool = true
    public var conceptsEmpty: Bool = true
    public var hasViewSource: Bool = false
    /// Properties: (title, value) rows.
    public var properties: [MovieChoice] = []
    public var pinsEmpty: Bool = true
    public var askFixShown: Bool = false
    public var askFixEnabled: Bool = false
    /// The panel's tile widths: three references or concepts across, four views.
    public var tileSize: Float = 84
    public var viewTileSize: Float = 62

    public init() {}
}

/// What the panel and the workspace ask the app for.
public enum Objects3DAction: Sendable, Equatable {
    // The panel
    case newObject
    case revealFolder
    case open(String)
    case close(String)
    case reveal(String)
    case trash(String)
    case confirmTrash
    // The shell
    case toggleChat
    case rename
    case askOver(String)
    case stopJob
    case dismissError
    case runGate
    case cancelGate
    // The viewer's tools
    case viewMode(String)
    case lighting(String)
    case toggle(String)
    case pivot(String)
    case compare(Int)
    case export(String)
    case addPicture
    case importGLB
    /// "empty", "make" or "retexture".
    case openMake(String)
    case make
    case openAdjust
    case adjustRotate(Int, Double)
    case adjustAxis(String)
    case applyAdjust
    case openQuads
    case remesh
    case drawLoops
    case paintDetail
    // The bars
    case guide(String)
    case detail(String)
    case retopo(String)
    // The object's panel
    case addReferences
    case addConcepts
    case picture(String, String)
    case chooseConcept(String)
    case view(String, String)
    case openMakeViews
    case makeViews
    case setMultiView(Bool)
    case showVersion(Int)
    case versionMenu(Int, String)
    case pin(String, String)
    case askFixPins
    case fieldsChanged
}

/// The 3D Objects studio's models, lists and items, and the way back to main. Thread-safe.
public final class Objects3DStore: @unchecked Sendable {
    public static let shared = Objects3DStore()

    public let panel = Objects3DPanelModel()
    public let workspace = Object3DWorkspaceModel()
    /// The object's cost sheet (a `CostGatePanel` of its own over the workspace).
    public let gate = SheetsStore()
    private let lock = NSLock()
    private var lists: [String: [String]] = [:]
    private var items: [String: AnyObject] = [:]
    private var observers: [String: ModelObservers] = [:]
    private var frames: [String: SIMD4<Float>] = [:]
    private var perform: @MainActor @Sendable (Objects3DAction) -> Void = { _ in }

    public init() {}

    /// Told when the list changes ("objects", "references", "concepts", "views", "versions", "pins", "frames").
    public func changes(_ list: String) -> ModelObservers {
        self.lock.withLock {
            if let o = self.observers[list] { return o }
            let o = ModelObservers()
            self.observers[list] = o
            return o
        }
    }

    public func rows(_ list: String) -> [ModelsRowID] { self.lock.withLock { (self.lists[list] ?? []).map(ModelsRowID.init) } }
    public func ids(_ list: String) -> [String] { self.lock.withLock { self.lists[list] ?? [] } }
    public func item<T: AnyObject>(_ id: String, as type: T.Type = T.self) -> T? { self.lock.withLock { self.items[id] as? T } }

    /// Items not in a list's order (made before their list is set), by id.
    public func setItems(_ new: [(String, AnyObject)]) {
        self.lock.withLock { for (id, item) in new { self.items[id] = item } }
    }

    /// The list's rows, in order; `items` are kept by their id.
    public func setList(_ list: String, _ ids: [String], items: [(String, AnyObject)] = []) {
        let changed: Bool = self.lock.withLock {
            for (id, item) in items { self.items[id] = item }
            let changed = self.lists[list] != ids
            self.lists[list] = ids
            return changed
        }
        if changed { self.changes(list).notify() }
    }

    // MARK: Frames

    /// Where a control is in the window (x, y, width, height), by its Studio agent anchor's name; nil when it went.
    public func place(_ name: String, _ frame: SIMD4<Float>?) {
        let changed: Bool = self.lock.withLock {
            let was = self.frames[name] != nil
            self.frames[name] = frame
            return was != (frame != nil)
        }
        if changed { self.changes("frames").notify() }
    }

    public func frame(_ name: String) -> SIMD4<Float>? { self.lock.withLock { self.frames[name] } }
    public var frameNames: [String] { self.lock.withLock { Array(self.frames.keys) } }

    // MARK: Actions

    public func setActions(perform: @escaping @MainActor @Sendable (Objects3DAction) -> Void) {
        self.lock.withLock { self.perform = perform }
    }

    public func request(_ action: Objects3DAction) {
        let perform = self.lock.withLock { self.perform }
        DispatchQueue.main.async { perform(action) }
    }
}

/// A list of the 3D objects store's, refreshed from it by hand; `make` builds a row by its id.
@Component
public final class Object3DRows: SingleChildElement {
    let store: Objects3DStore
    let list: String
    let spacing: Float
    let make: (String) -> UIElement
    @State var rows: [ModelsRowID] = []

    public init(store: Objects3DStore, list: String, spacing: Float = 6, make: @escaping (String) -> UIElement) {
        self.store = store
        self.list = list
        self.spacing = spacing
        self.make = make
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VList(alignment: .leading, spacing: self.spacing, items: self.rows) { row in self.make(row.id) }
    }

    public override func onMount(_ context: UIContext) {
        self.store.changes(self.list).add(self, token: 0)
        self.refresh()
    }

    public override func onUnmount(_ context: UIContext) { self.store.changes(self.list).remove(self) }
    public override func __modelDidChange(_ token: Int, _ animated: Bool) { self.refresh() }

    private func refresh() {
        let rows = self.store.rows(self.list)
        if rows != self.rows { self.rows = rows }
    }
}

/// The same, across: a row of tiles (a list's tiles wrap into rows by the bridge: ids "row:a|b|c").
@Component
public final class Object3DRowsAcross: SingleChildElement {
    let store: Objects3DStore
    let list: String
    let spacing: Float
    let make: (String) -> UIElement
    @State var rows: [ModelsRowID] = []

    public init(store: Objects3DStore, list: String, spacing: Float = 6, make: @escaping (String) -> UIElement) {
        self.store = store
        self.list = list
        self.spacing = spacing
        self.make = make
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        HList(alignment: .top, spacing: self.spacing, items: self.rows) { row in self.make(row.id) }
    }

    public override func onMount(_ context: UIContext) {
        self.store.changes(self.list).add(self, token: 0)
        self.refresh()
    }

    public override func onUnmount(_ context: UIContext) { self.store.changes(self.list).remove(self) }
    public override func __modelDidChange(_ token: Int, _ animated: Bool) { self.refresh() }

    private func refresh() {
        let rows = self.store.rows(self.list)
        if rows != self.rows { self.rows = rows }
    }
}

/// The 3D objects studio's sizes: the SwiftUI workspace's numbers, named.
public enum Object3DMetrics {
    public static let chatWidth: Float = 340
    public static let panelWidth: Float = 300
    public static let headerHeight: Float = 34
    public static let panelInset: Float = 14
    public static let tileSpacing: Float = 6
    public static let versionTile: Float = 72
    public static let labelWidth: Float = 64
}
