import Foundation
import MetalGraphicsLib
import ReactiveUI

/// The workflow editor's canvas, drawn by MetalGraphics (docs/metalgraphics-migration-plan.md, phase 4): the front
/// tab's current level on the library's `NodeGraph`, with the subgraph breadcrumbs above it, the zoom bar under it,
/// the menus a right click opens and the node search. Every change goes to the app as an `EditorAction`, one undo
/// step each; the selection and the viewport are written to the model, which the bridge writes to the tab.
@Component
public final class GraphCanvas: SingleChildElement {
    @Bindable let model: EditorModel
    let store: EditorStore
    /// The mask editor and the XY plot: sheets on the window, presented by this tree.
    @Bindable let mask: MaskModel
    @Bindable let plot: PlotModel
    let sheets: SheetsStore
    /// The node graph's label: what the `graph.*` commands find it by.
    public static let label = "Workflow"
    /// AIStudio's grid: the dots' spacing and what a drag snaps to.
    public static let grid: Float = 24

    public init(store: EditorStore = .shared, sheets: SheetsStore = .shared) {
        self.model = store.model
        self.store = store
        self.mask = sheets.mask
        self.plot = sheets.plot
        self.sheets = sheets
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        ZStack(alignment: .topLeading) {
            NodeGraph(
                GraphCanvas.label, nodes: self.model.nodes, links: self.model.links, groups: self.model.groups,
                selection: $model.selection, viewport: $model.viewport, wireStyle: self.model.wireStyle,
                minimap: self.model.minimap, hiddenWireTypes: self.model.hiddenWireTypes, grid: GraphCanvas.grid,
                snaps: self.model.snaps, onEdit: self.edited, menu: self.menuItems
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.placed)
            .dropDestination(for: ExternalItem.self, action: self.dropped)
            .onKeyPress(keys: [KeyEquivalent("c"), KeyEquivalent("x"), KeyEquivalent("v"), .escape], phases: [.down], action: self.key)
            VStack(alignment: .leading, spacing: 8) {
                if !self.model.breadcrumbs.isEmpty {
                    HStack(spacing: 6) {
                        Button(action: { self.store.request(.exitSubgraph(to: nil)) }) { Image(icon: .chevronLeft) }
                            .buttonStyle(.borderless)
                            .help("Back (Esc)")
                        Button("Graph") { self.store.request(.exitSubgraph(to: 0)) }.buttonStyle(.borderless)
                        Text(self.model.breadcrumbs.map { "› \($0)" }.joined(separator: " "))
                            .font(Theme.current.typography.callout)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .glass(.floatingPanel, in: .capsule)
                }
                if self.model.nodes.isEmpty {
                    Text("Double-click or press ⌘K to add a node.")
                        .font(Theme.current.typography.callout)
                        .foregroundColor(.secondaryLabel)
                        .padding(8)
                        .glass(.floatingPanel, in: .rect(cornerRadius: 10))
                }
            }
            .padding(12)
            VStack(alignment: .leading, spacing: 0) {
                Spacer()
                HStack(spacing: 6) {
                    Button(action: { self.store.request(.zoom(by: 1 / 1.2)) }) { Image(icon: .minus) }
                        .buttonStyle(.borderless)
                        .help("Zoom out")
                    Text("\(Int((self.model.viewport.zoom * 100).rounded()))%")
                        .font(Theme.current.typography.subheadline)
                        .frame(width: 44)
                    Button(action: { self.store.request(.zoom(by: 1.2)) }) { Image(icon: .plus) }
                        .buttonStyle(.borderless)
                        .help("Zoom in")
                    Button("Fit") { self.store.request(.fit) }
                        .buttonStyle(.borderless)
                        .help("Fit graph to window")
                    Button(action: { self.store.request(.arrange(selectionOnly: self.model.selection.nodes.count > 1)) }) {
                        Image(icon: .layers)
                    }
                    .buttonStyle(.borderless)
                    .help("Arrange graph (⇧⌘L)")
                    Button(action: { self.store.request(.toggleMinimap) }) { Image(icon: .photo) }
                        .buttonStyle(.borderless)
                        .help("Show or hide the minimap")
                    Button(action: { self.store.request(.addNode(at: nil)) }) { Image(icon: .nodes) }
                        .buttonStyle(.borderless)
                        .help("Add node (⌘K or double-click)")
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .glass(.floatingPanel, in: .capsule)
            }
            .padding(12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(isPresented: $model.paletteShown) { NodePaletteSheet(store: self.store) }
        .sheet(isPresented: $mask.shown) { MaskEditorPanel(store: self.sheets) }
        .sheet(isPresented: $plot.shown) { PlotPanel(store: self.sheets) }
        .presentationWindow(.attached)
    }

    /// ⌘C, ⌘X and ⌘V copy, cut and paste the selected cards; Escape, with nothing selected, leaves the subgraph.
    /// The graph's own keys (Delete, F, ⌘A…) come first.
    func key(_ press: KeyPress) -> KeyPress.Result {
        let modifiers = press.modifiers.intersection([.command, .control, .option, .shift])
        if press.key == .escape {
            guard modifiers.isEmpty, !self.model.breadcrumbs.isEmpty, self.model.selection.isEmpty else { return .ignored }
            self.store.request(.exitSubgraph(to: nil))
            return .handled
        }
        guard modifiers == [.command] else { return .ignored }
        switch press.characters.lowercased() {
        case "c": self.store.request(.copy)
        case "x": self.store.request(.cut)
        case "v": self.store.request(.paste(at: nil))
        default: return .ignored
        }
        return .handled
    }

    func edited(_ edit: NodeGraphEdit) {
        self.store.request(.edit(edit))
    }

    /// Files from Finder or the Assets panel become Load nodes (or the file of the Load node they land on); a Node
    /// Library row becomes its node, where it drops.
    func placed(_ frame: SIMD4<Float>) {
        self.model.origin = SIMD2(frame.x, frame.y)
        self.model.size = SIMD2(frame.z, frame.w)
    }

    func dropped(_ items: [ExternalItem], _ location: SIMD2<Float>) -> Bool {
        let point = self.model.viewport.toGraph(location)
        let onto = NodeGraphGeometry.node(at: point, in: self.model.nodes).map { self.model.nodes[$0].id }
        var files: [URL] = []
        var handled = false
        for item in items {
            switch item {
            case .file(let url): files.append(url)
            case .text(let text) where text.hasPrefix(NodeLibraryStore.dragPrefix):
                self.store.request(.dropNode(String(text.dropFirst(NodeLibraryStore.dragPrefix.count)), at: point))
                handled = true
            default: break
            }
        }
        if !files.isEmpty {
            self.store.request(.dropFiles(files, at: point, onto: onto))
            handled = true
        }
        return handled
    }

    /// A right click's menu for what is under the pointer, as the SwiftUI editor had it.
    func menuItems(_ target: NodeGraphMenuTarget, _ point: SIMD2<Float>) -> [UIElement] {
        EditorMenus.items(for: target, at: point, model: self.model, store: self.store)
    }
}

/// The canvas's menus, built from the model each time one opens; every item asks the app on main.
public enum EditorMenus {
    public static func items(
        for target: NodeGraphMenuTarget, at point: SIMD2<Float>, model: EditorModel, store: EditorStore
    ) -> [UIElement] {
        switch target {
        case .canvas:
            var addOns: [UIElement] = []
            for (i, entry) in model.addOns.enumerated() {
                addOns.append(MenuItem(entry.title, disabled: !entry.enabled) { store.request(.addOn(i)) })
            }
            return [
                MenuItem("Add Node…", shortcut: "⌘K") { store.request(.addNode(at: point)) },
                Submenu("Add to Workflow") { addOns },
                MenuItem("Paste", shortcut: "⌘V") { store.request(.paste(at: point)) },
                MenuSeparator(),
                MenuItem("Arrange Graph", shortcut: "⇧⌘L") { store.request(.arrange(selectionOnly: false)) },
                MenuItem("Fit Graph to Window") { store.request(.fit) },
            ]
        case .node(let id):
            var items: [UIElement] = []
            let selected = model.selection.nodes
            let multi = selected.count > 1 && selected.contains(id)
            let node = model.nodes.first { $0.id == id }
            if model.subgraphs.contains(id) {
                items.append(MenuItem("Open Subgraph") { store.request(.openSubgraph(id)) })
                items.append(MenuItem("Expand Subgraph", shortcut: "⇧⌘G") { store.request(.expandSubgraph(id)) })
                items.append(MenuSeparator())
            }
            if let node, node.content.collapses {
                items.append(MenuItem(node.content.isCollapsed ? "Expand Node" : "Collapse Node", shortcut: "⌥C") {
                    store.request(.toggleCollapse)
                })
            }
            items.append(MenuItem("Copy", shortcut: "⌘C") { store.request(.copy) })
            items.append(MenuItem("Duplicate", shortcut: "⌘D") { store.request(.duplicate) })
            if multi {
                items.append(MenuItem("Arrange Selection", shortcut: "⇧⌘L") { store.request(.arrange(selectionOnly: true)) })
                var align: [UIElement] = []
                for mode in EditorStore.alignModes {
                    align.append(MenuItem(mode.title, disabled: selected.count < mode.minimum) { store.request(.align(mode.title)) })
                    if mode.dividerAfter { align.append(MenuSeparator()) }
                }
                items.append(Submenu("Align") { align })
            }
            items.append(MenuItem("Group Selection", shortcut: "⌘G") { store.request(.groupSelection) })
            items.append(MenuItem("Collapse to Subgraph", shortcut: "⌥⌘G") { store.request(.collapseToSubgraph) })
            items.append(MenuSeparator())
            items.append(MenuItem("Delete", shortcut: "⌫", role: .destructive) { store.request(.deleteSelection) })
            return items
        case .link(let link):
            return [
                MenuItem("Insert Reroute") { store.request(.insertReroute(link, at: point)) },
                MenuSeparator(),
                MenuItem("Delete Wire", shortcut: "⌫", role: .destructive) { store.request(.deleteWire(link)) },
            ]
        case .group(let id):
            let current = model.groups.first { $0.id == id }.map { GraphCards.groupColor($0.hue) }
            var colors: [UIElement] = []
            for color in EditorStore.groupColors {
                colors.append(MenuItem(color.capitalized, checked: color == current) { store.request(.groupColor(id, color: color)) })
            }
            return [
                Submenu("Color") { colors },
                MenuSeparator(),
                MenuItem("Delete Group") { store.request(.deleteGroup(id, withNodes: false)) },
                MenuItem("Delete Group and Its Nodes", role: .destructive) { store.request(.deleteGroup(id, withNodes: true)) },
            ]
        }
    }
}

/// The node search: a search field and the matching node types; with a wire pending, only those that can join it,
/// naming the socket that would. Return takes the first; Escape closes it.
@Component
public final class NodePaletteSheet: SingleChildElement {
    @Bindable let model: EditorModel
    let store: EditorStore
    @State var list: [ModelsRowID] = [ModelsRowID("palette")]

    public init(store: EditorStore) {
        self.model = store.model
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                if let wire = self.model.paletteWire {
                    Text(wire)
                        .font(Theme.current.typography.footnote)
                        .foregroundColor(.secondaryLabel)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .glass(.floatingPanel, in: .capsule)
                }
                TextField("", text: $model.paletteQuery, prompt: self.model.palettePrompt)
                    .focused(self.model.paletteShown)
                    .onSubmit { self.submit() }
                    .leadingIcon(.magnifier)
                    .frame(maxWidth: .infinity)
            }
            .padding(12)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if self.model.paletteNoMatches {
                        Text("No nodes match.")
                            .font(Theme.current.typography.callout)
                            .foregroundColor(.secondaryLabel)
                            .padding(12)
                    }
                    VList(alignment: .leading, spacing: 0, items: self.list) { _ in
                        PaletteRows(store: self.store)
                    }
                }
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            HStack(spacing: 8) {
                Spacer()
                Button("Cancel") { self.store.request(.dismissPalette) }.buttonStyle(.bordered)
            }
            .padding(10)
        }
        .frame(width: 420, height: 360)
    }

    func submit() {
        guard let first = self.store.shown.first else { return }
        self.store.request(.choose(first.id))
    }
}

/// The node search's rows, refreshed from the store by hand.
@Component
public final class PaletteRows: SingleChildElement {
    let store: EditorStore
    @State var rows: [ModelsRowID] = []

    public init(store: EditorStore) {
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VList(alignment: .leading, spacing: 0, items: self.rows) { row in
            PaletteRow(store: self.store, item: self.store.item(row.id) ?? PaletteItem(id: row.id))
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

/// A node type in the search: its badge, its name, the socket it would join, its category. A click adds it.
@Component
public final class PaletteRow: SingleChildElement {
    @Bindable let item: PaletteItem
    let store: EditorStore

    public init(store: EditorStore, item: PaletteItem) {
        self.item = item
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        ListRow(spacing: 8, action: { self.chosen() }) {
            KindBadge(String(self.item.displayName.prefix(1)), color: .hue(NodeLibraryStore.hue(self.item.category)))
            Text(self.item.displayName).lineLimit(1)
            Text(self.item.socket)
                .font(Theme.current.typography.subheadline)
                .foregroundColor(.secondaryLabel)
                .lineLimit(1)
            Spacer()
            Text(self.item.category)
                .font(Theme.current.typography.subheadline)
                .foregroundColor(.secondaryLabel)
        }
    }

    func chosen() {
        self.store.request(.choose(self.item.id))
    }
}
