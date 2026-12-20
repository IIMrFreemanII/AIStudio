import Foundation
import MetalGraphicsLib
import ReactiveUI

/// The workflow editor's canvas as the tree sees it (docs/metalgraphics-migration-plan.md, phase 4): the front tab's
/// current level as cards, wires and groups, its selection and viewport, and the editor's settings. `EditorBridge`
/// mirrors the tab into it on main; what the canvas changes comes back as actions (edits) or as writes to `selection`
/// and `viewport`, which the bridge hears and writes to the tab.
@Model
public final class EditorModel {
    public var nodes: [NodeGraphNode] = []
    public var links: [NodeGraphLink] = []
    public var groups: [NodeGraphGroup] = []
    public var selection: NodeGraphSelection = .empty
    public var viewport: NodeGraphViewport = NodeGraphViewport(offset: SIMD2(40, 60), zoom: 0.9)
    public var wireStyle: NodeWireStyle = .rightAngle
    public var minimap: Bool = true
    /// A dragged card snaps to the grid (View ▸ Snap to Grid).
    public var snaps: Bool = true
    /// Wire types hidden unless a card they join is selected: `["MODEL"]` while Model Wires is off.
    public var hiddenWireTypes: Set<String> = []
    /// Inside a subgraph: the instances entered, outermost first (the breadcrumbs).
    public var breadcrumbs: [String] = []
    /// The cards that are subgraph instances, for the card menu's Open and Expand.
    public var subgraphs: Set<String> = []
    /// What Workflow ▸ Add to Workflow offers now, for the canvas menu.
    public var addOns: [EditorMenuEntry] = []
    /// The canvas's size, written by the tree: what a fit frames.
    public var size: SIMD2<Float> = .zero
    /// The canvas's top left in its window: where its points are in the window's view.
    public var origin: SIMD2<Float> = .zero
    /// The run in progress, over the canvas ("Running Sampler 12/20"), or nil.
    public var runStatus: String? = nil
    /// The last error, under the canvas, or nil.
    public var error: String? = nil

    // The node search (⌘K, a double click, a wire dropped on the canvas).
    public var paletteShown: Bool = false
    public var paletteQuery: String = ""
    /// The wire it would connect, "IMAGE" and whether the new node takes it (true) or feeds it; nil for a plain search.
    public var paletteWire: String? = nil
    public var paletteTakes: Bool = true
    public var paletteNoMatches: Bool = false
    public var palettePrompt: String = "Search nodes"

    public init() {}
}

/// One row of a menu the bridge describes and the tree builds: Add to Workflow's add-ons.
public struct EditorMenuEntry: Hashable, Sendable {
    public var title: String
    public var enabled: Bool

    public init(title: String, enabled: Bool) {
        self.title = title
        self.enabled = enabled
    }
}

/// A row of the node search: a node type, and the socket it would connect by.
@Model
public final class PaletteItem: Identifiable {
    public let id: String
    public var displayName: String = ""
    public var category: String = ""
    /// The socket a pending wire would join: "→ image", or "image →".
    public var socket: String = ""

    public init(id: String) { self.id = id }
}

/// What the canvas asks the app to do: its graph's edits, and the menus' and bars' commands.
public enum EditorAction: Sendable, Equatable {
    case edit(NodeGraphEdit)
    // The canvas's menus.
    case openSubgraph(String)
    case expandSubgraph(String)
    case toggleCollapse
    case copy
    case cut
    case duplicate
    case arrange(selectionOnly: Bool)
    case align(String)
    case groupSelection
    case collapseToSubgraph
    case deleteSelection
    case insertReroute(NodeGraphLink, at: SIMD2<Float>)
    case deleteWire(NodeGraphLink)
    case groupColor(String, color: String)
    case deleteGroup(String, withNodes: Bool)
    case addNode(at: SIMD2<Float>?)
    case addOn(Int)
    case paste(at: SIMD2<Float>?)
    // Drops.
    case dropFiles([URL], at: SIMD2<Float>, onto: String?)
    case dropNode(String, at: SIMD2<Float>)
    // The bars.
    case exitSubgraph(to: Int?)
    case fit
    case zoom(by: Float)
    case toggleMinimap
    // The node search.
    case choose(String)
    case dismissPalette
}

/// The canvas's model and its line to the app: the tree's actions go to main. Thread-safe.
public final class EditorStore: @unchecked Sendable {
    public static let shared = EditorStore()

    public let model: EditorModel
    private let lock = NSLock()
    private var ids: [String] = []
    private var items: [String: PaletteItem] = [:]
    private let observers = ModelObservers()
    private var perform: @MainActor @Sendable (EditorAction) -> Void = { _ in }

    /// Align's modes, in the app's order, with how many cards each needs and whether a separator follows it.
    public static let alignModes: [(title: String, minimum: Int, dividerAfter: Bool)] = [
        ("Left", 2, false), ("Center", 2, false), ("Right", 2, true), ("Top", 2, false), ("Middle", 2, false),
        ("Bottom", 2, true), ("Distribute Horizontally", 3, false), ("Distribute Vertically", 3, false),
    ]
    /// The colours a group can take, by name, in the app's order.
    public static let groupColors = ["blue", "green", "yellow", "red", "purple", "gray"]

    public init(model: EditorModel = EditorModel()) {
        self.model = model
    }

    /// Told when the node search's rows change.
    public var changes: ModelObservers { self.observers }
    public var rows: [ModelsRowID] { self.lock.withLock { self.ids.map(ModelsRowID.init) } }
    public func item(_ id: String) -> PaletteItem? { self.lock.withLock { self.items[id] } }
    public var shown: [PaletteItem] { self.lock.withLock { self.ids.compactMap { self.items[$0] } } }

    /// The node search's rows, in order.
    public func setPalette(_ new: [PaletteItem]) {
        let ids = new.map(\.id)
        let changed: Bool = self.lock.withLock {
            for item in new { self.items[item.id] = item }
            let changed = self.ids != ids
            self.ids = ids
            return changed
        }
        if changed { self.observers.notify() }
    }

    public func setActions(perform: @escaping @MainActor @Sendable (EditorAction) -> Void) {
        self.lock.withLock { self.perform = perform }
    }

    /// From any thread: runs on main.
    public func request(_ action: EditorAction) {
        let perform = self.lock.withLock { self.perform }
        DispatchQueue.main.async { perform(action) }
    }
}
