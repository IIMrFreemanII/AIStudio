import Foundation
import MetalGraphicsLib
import ReactiveUI

/// What the sidebar's Node Library shows beyond its rows: the search, and whether nothing matches it.
@Model
public final class NodeLibraryModel {
    public static let shared = NodeLibraryModel()

    public var query: String = ""
    public var noMatches: Bool = false

    public init() {}
}

/// A node type in the library.
@Model
public final class NodeLibraryItem {
    /// The node's type, e.g. "TextEncode".
    public var id: String = ""
    public var displayName: String = ""
    /// Its category, e.g. "conditioning": its badge's hue.
    public var category: String = ""

    public init(id: String) {
        self.id = id
    }
}

/// What the library asks main to do.
public enum NodeLibraryAction: Equatable, Sendable {
    /// A click on a node: added at the centre of the graph.
    case add(String)
}

/// The library's rows and the way back to main. Thread-safe: the tree reads it on its own thread. A row is a
/// category's title ("h:" and the category) or a node type.
public final class NodeLibraryStore: @unchecked Sendable {
    public static let shared = NodeLibraryStore()
    /// What a node row carries when it is dragged: the graph editor adds the node where it drops.
    public static let dragPrefix = "aistudio-node:"

    public let model: NodeLibraryModel
    private let lock = NSLock()
    private var ids: [String] = []
    private var items: [String: NodeLibraryItem] = [:]
    private let observers = ModelObservers()
    private var perform: @MainActor @Sendable (NodeLibraryAction) -> Void = { _ in }

    public init(model: NodeLibraryModel = .shared) {
        self.model = model
    }

    public var changes: ModelObservers { self.observers }
    public var rows: [ModelsRowID] { self.lock.withLock { self.ids.map(ModelsRowID.init) } }
    public func item(_ id: String) -> NodeLibraryItem? { self.lock.withLock { self.items[id] } }

    /// The types the search shows, each under its category's title, in order.
    public var shown: [NodeLibraryItem] {
        self.lock.withLock { self.ids.filter { !$0.hasPrefix("h:") }.compactMap { self.items[$0] } }
    }

    /// The rows: `items` grouped by category, the categories sorted.
    public func setItems(_ new: [NodeLibraryItem]) {
        var ids: [String] = []
        for category in Set(new.map(\.category)).sorted() {
            ids.append("h:" + category)
            ids += new.filter { $0.category == category }.map(\.id)
        }
        let changed: Bool = self.lock.withLock {
            for item in new { self.items[item.id] = item }
            let changed = self.ids != ids
            self.ids = ids
            return changed
        }
        if changed { self.observers.notify() }
    }

    public func setActions(perform: @escaping @MainActor @Sendable (NodeLibraryAction) -> Void) {
        self.lock.withLock { self.perform = perform }
    }

    public func request(_ action: NodeLibraryAction) {
        let perform = self.lock.withLock { self.perform }
        DispatchQueue.main.async { perform(action) }
    }

    /// A category's hue, as the app's node cards have it.
    public static func hue(_ category: String) -> ThemeHue {
        switch category {
        case "loaders", "subgraph": .purple
        case "conditioning": .orange
        case "latent": .pink
        case "sampling": .indigo
        case "image": .blue
        case "utils": .brown
        case "video": .red
        case "audio": .teal
        case "3d": .yellow
        default: .gray
        }
    }
}

/// The sidebar's Node Library, drawn by MetalGraphics (docs/metalgraphics-migration-plan.md, phase 3): every node
/// type by category, searchable. A click adds the node at the centre of the graph; a drag carries it onto the graph
/// editor (an AppKit drag once it leaves the panel), which adds it where it drops.
@Component
public final class NodeLibraryPanel: SingleChildElement {
    @Bindable let model: NodeLibraryModel
    let store: NodeLibraryStore
    @State var list: [ModelsRowID] = [ModelsRowID("nodes")]

    public init(store: NodeLibraryStore = .shared) {
        self.model = store.model
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 0) {
            Text("Node Library")
                .font(Theme.current.typography.headline)
                .padding(.horizontal, 12)
                .frame(maxWidth: .infinity, minHeight: 36, maxHeight: 36, alignment: .leading)
            TextField("", text: $model.query, prompt: "Search nodes")
                .leadingIcon(.magnifier)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if self.model.noMatches {
                        Text("No nodes match.")
                            .font(Theme.current.typography.callout)
                            .foregroundColor(.secondaryLabel)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 6)
                    }
                    VList(alignment: .leading, spacing: 0, items: self.list) { _ in
                        NodeLibraryRows(store: self.store)
                    }
                }
                .padding(.bottom, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The library's rows, refreshed from the store by hand.
@Component
public final class NodeLibraryRows: SingleChildElement {
    let store: NodeLibraryStore
    @State var rows: [ModelsRowID] = []

    public init(store: NodeLibraryStore) {
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VList(alignment: .leading, spacing: 0, items: self.rows) { row in
            NodeLibraryRows.row(self.store, row.id)
        }
    }

    static func row(_ store: NodeLibraryStore, _ id: String) -> UIElement {
        if id.hasPrefix("h:") { return SidebarTitle(String(id.dropFirst(2)).capitalized) }
        return NodeLibraryRow(store: store, item: store.item(id) ?? NodeLibraryItem(id: id))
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

/// A node type: its badge and name. A click adds it (on the release, so a press that becomes a drag adds nothing
/// there); a drag carries it onto the graph.
@Component
public final class NodeLibraryRow: SingleChildElement {
    @Bindable let item: NodeLibraryItem
    let store: NodeLibraryStore

    public init(store: NodeLibraryStore, item: NodeLibraryItem) {
        self.item = item
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        ListRow(spacing: 8, action: {}) {
            KindBadge(String(self.item.displayName.prefix(1)), color: .hue(NodeLibraryStore.hue(self.item.category)))
            Text(self.item.displayName).lineLimit(1)
            Spacer()
        }
        .draggable(NodeLibraryStore.dragPrefix + self.item.id)
        .onTapGesture { self.tapped() }
        .help("Click to add at the centre of the graph, or drag onto it")
    }

    func tapped() {
        self.store.request(.add(self.item.id))
    }
}
