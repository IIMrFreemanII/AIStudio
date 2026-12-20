import AIStudioLibrary
import AppKit
import Foundation
import GraphRuntime
import MetalGraphicsLib
import MGSurfaces
import Observation

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// Keeps the MetalGraphics workflow canvas (`EditorModel`) in step with the front tab, on main
/// (docs/metalgraphics-migration-plan.md, phase 4): the current level as cards (`GraphCards`), the run's states and
/// previews, the selection, the viewport and the editor's settings. Each edit the canvas makes is applied through
/// `mutateEditor`, one undo step, as the SwiftUI editor's gestures were; its menus and the node search ask for the
/// app's own commands.
@MainActor
package final class EditorBridge {
    package static var current: EditorBridge?

    private weak var model: AppModel?
    private let store: EditorStore
    private var editor: EditorModel { self.store.model }
    private var mirroring = false
    private var mirrorPending = false
    private var watcher: ModelWatcher?
    private var defaultsObserver: NSObjectProtocol?
    /// The level shown last, as cards: what edits are read against.
    package private(set) var cards = GraphCards()
    /// The tab and level shown last: a change of either takes that tab's viewport, or fits.
    private var shown: (tab: UUID, path: [String])?
    private var fitPending = true
    /// Result images as textures, made once per image.
    private var textures: [String: (image: CGImage, texture: BitmapTexture)] = [:]
    private var live: (image: CGImage, texture: BitmapTexture)?
    private var paletteCells: [String: PaletteItem] = [:]
    private var lastQuery = ""
    /// The canvas's AppKit view, for the Studio agent's anchors: kept here, as the view can be made before the bridge.
    package static weak var canvasView: NSView?
    private var canvasView: NSView? { Self.canvasView }
    private var anchorNames: Set<String> = []

    package init(model: AppModel, store: EditorStore = .shared) {
        self.model = model
        self.store = store
        store.setActions(perform: { [weak self] action in self?.perform(action) })
        let watcher = ModelWatcher { [weak self] in self?.treeChanged() }
        store.model.__observers(named: "*").add(watcher, token: 0)
        self.watcher = watcher
        self.defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: AppDefaults.shared, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.mirrorSettings() } }
        self.mirrorSettings()
        self.mirror()
    }

    // MARK: Mirror

    private func scheduleMirror() {
        guard !self.mirrorPending else { return }
        self.mirrorPending = true
        DispatchQueue.main.async {
            self.mirrorPending = false
            self.mirror()
        }
    }

    /// The front tab's level, run and selection into the model; again on any change to them.
    package func mirror() {
        guard let model else { return }
        let cards = withObservationTracking { () -> GraphCards in
            let doc = model.active
            _ = model.schemas
            let level = model.editorGraph
            var context = GraphCards.Context(schema: { model.schema(for: $0) }, resolvedType: { model.resolvedType($0, $1) })
            let prefix = model.nodeStatePrefix
            for node in level.nodes {
                let flat = prefix + node.id
                if let state = doc.nodeStates[flat] { context.states[node.id] = Self.state(state) }
                if let status = doc.nodeStatus[flat] { context.statuses[node.id] = status }
                if let schema = model.schema(for: node), GraphCards.resultTypes.contains(schema.type) {
                    context.results[node.id] = doc.nodeResults[flat].flatMap { self.texture(node.id, $0) }
                }
            }
            if let image = doc.previewImage, let flat = doc.previewNode, flat.hasPrefix(prefix),
               let texture = self.liveTexture(image) {
                context.live = (String(flat.dropFirst(prefix.count)), texture)
            }
            context.boundInputs = model.boundInputs
            context.exposedOutputs = model.exposedOutputs
            context.showModelWires = AppDefaults.shared.object(forKey: "showModelWires") as? Bool ?? false
            _ = doc.selection
            _ = doc.selectedGroup
            _ = model.showPalette
            _ = model.nodeAddRequest
            _ = model.assetAddRequest
            _ = model.studio.scrollRequest
            return GraphCards.make(level, context)
        } onChange: { [weak self] in
            Task { @MainActor in self?.scheduleMirror() }
        }
        self.cards = cards
        self.mirroring = true
        defer { self.mirroring = false }
        put(self.editor, \.nodes, cards.nodes)
        put(self.editor, \.links, cards.links)
        put(self.editor, \.groups, cards.groups)
        put(self.editor, \.subgraphs, cards.subgraphs)
        put(self.editor, \.breadcrumbs, model.editingTitles)
        let doc = model.active
        // A link stays selected while nothing else is.
        let link = doc.selection.isEmpty && doc.selectedGroup == nil ? self.editor.selection.link : nil
        put(self.editor, \.selection, NodeGraphSelection(
            nodes: doc.selection, link: link.flatMap { cards.links.contains($0) ? $0 : nil }, group: doc.selectedGroup
        ))
        put(self.editor, \.addOns, model.addOnEntries().map { EditorMenuEntry(title: $0.title, enabled: $0.enabled) })
        if self.shown?.tab != doc.id || self.shown?.path != doc.editingPath {
            self.shown = (doc.id, doc.editingPath)
            if let v = doc.viewport, doc.editingPath.isEmpty {
                put(self.editor, \.viewport, NodeGraphViewport(offset: SIMD2(Float(v.pan.width), Float(v.pan.height)), zoom: Float(v.zoom)))
                self.fitPending = false
            } else {
                self.fitPending = true
                self.fitIfSized()
            }
        }
        self.updateMinimap()
        self.takeRequests(model)
        self.updateAnchors()
    }

    /// The settings the canvas draws with: View ▸ Wire Style, Model Wires, Minimap and Snap to Grid.
    private func mirrorSettings() {
        let d = AppDefaults.shared
        let style = WireStyle(rawValue: d.string(forKey: "wireStyle") ?? "") ?? .rightAngle
        put(self.editor, \.wireStyle, NodeWireStyle(rawValue: style.rawValue) ?? .rightAngle)
        let modelWires = d.object(forKey: "showModelWires") as? Bool ?? false
        put(self.editor, \.hiddenWireTypes, modelWires ? [] : ["MODEL"])
        self.minimapSetting = d.object(forKey: "showMinimap") as? Bool ?? true
        self.updateMinimap()
        put(self.editor, \.snaps, d.object(forKey: "snapToGrid") as? Bool ?? true)
        // A model input names its source while its wire is hidden: the cards change too.
        if modelWires != self.lastModelWires {
            self.lastModelWires = modelWires
            self.mirror()
        }
    }
    private var lastModelWires: Bool?
    private var minimapSetting = true

    /// The minimap while it is on and the level does not fit in view already, as the SwiftUI editor showed it.
    private func updateMinimap() {
        var shown = self.minimapSetting
        if shown, self.editor.size.min() > 0, let bounds = NodeGraphGeometry.bounds(of: self.editor.nodes, groups: self.editor.groups) {
            let v = self.editor.viewport
            let low = v.toGraph(.zero), high = v.toGraph(self.editor.size)
            shown = !(bounds.min.x >= low.x && bounds.min.y >= low.y && bounds.max.x <= high.x && bounds.max.y <= high.y)
        }
        let was = self.mirroring
        self.mirroring = true
        put(self.editor, \.minimap, shown)
        self.mirroring = was
    }

    /// What the menus, the Node Library, the Assets panel and the Studio agent ask the editor for.
    private func takeRequests(_ model: AppModel) {
        if let request = model.nodeAddRequest {
            model.nodeAddRequest = nil
            model.addNode(type: request.type, at: self.centrePoint(), undoManager: model.activeUndoManager)
        }
        if let url = model.assetAddRequest {
            model.assetAddRequest = nil
            model.addLoadNode(for: url, at: self.centrePoint())
        }
        if model.showPalette, !self.editor.paletteShown {
            self.openPalette(at: model.paletteLocation, wire: model.pendingWire)
        }
        if let request = model.studio.scrollRequest, request.id != self.lastScroll,
           request.target.hasPrefix("graph-node:") {
            self.lastScroll = request.id
            let id = String(request.target.dropFirst("graph-node:".count))
            if let node = self.cards.nodes.first(where: { $0.id == id }) {
                self.centre(on: node.position + node.size * 0.5)
            }
        }
    }
    private var lastScroll: UUID?

    /// The tree wrote: the selection, the viewport, its size, or the node search's query.
    private func treeChanged() {
        guard !self.mirroring, let model else { return }
        let doc = model.active
        let selection = self.editor.selection
        if doc.selection != selection.nodes { doc.selection = selection.nodes }
        if doc.selectedGroup != selection.group { doc.selectedGroup = selection.group }
        let v = self.editor.viewport
        if doc.editingPath.isEmpty {
            doc.viewport = (CGFloat(v.zoom), CGSize(width: CGFloat(v.offset.x), height: CGFloat(v.offset.y)))
            if self.editor.size.x > 0 { doc.viewportSize = CGSize(width: CGFloat(self.editor.size.x), height: CGFloat(self.editor.size.y)) }
        }
        self.fitIfSized()
        self.updateMinimap()
        if self.editor.paletteQuery != self.lastQuery { self.filterPalette() }
        if !self.editor.paletteShown, model.showPalette {
            // Closed by Escape or a click outside.
            model.showPalette = false
            model.pendingWire = nil
            model.paletteLocation = nil
        }
    }

    // MARK: Viewport

    private func fitIfSized() {
        guard self.fitPending, self.editor.size.x > 300, self.editor.size.y > 200 else { return }
        self.fitPending = false
        self.fit()
    }

    /// Frames the level in the canvas, as the SwiftUI editor's Fit did.
    package func fit() {
        guard self.editor.size.min() > 0,
              let bounds = NodeGraphGeometry.bounds(of: self.editor.nodes, groups: self.editor.groups) else { return }
        self.setViewport(NodeGraphViewport.fitting(bounds, in: self.editor.size))
    }

    package func zoom(by factor: Float) {
        let v = self.editor.viewport
        self.setViewport(v.zoomed(to: v.zoom * factor, around: self.editor.size * 0.5))
    }

    package func centre(on point: SIMD2<Float>) {
        self.setViewport(self.editor.viewport.centred(on: point, in: self.editor.size))
    }

    private func setViewport(_ v: NodeGraphViewport) {
        self.editor.viewport = v
        self.treeChanged()
    }

    /// The graph point a little up and left of the canvas's middle: where a node added from a menu goes.
    private func centrePoint() -> GraphPoint {
        let size = self.editor.size.min() > 0 ? self.editor.size : SIMD2(800, 500)
        let g = self.editor.viewport.toGraph(size * 0.5 - SIMD2(120, 60))
        return GraphPoint(x: Double(g.x), y: Double(g.y))
    }

    // MARK: Edits

    /// What the canvas asks for, on main.
    package func perform(_ action: EditorAction) {
        guard let model else { return }
        let undo = model.activeUndoManager
        switch action {
        case .edit(let edit): self.apply(edit)
        case .openSubgraph(let id): model.enterSubgraph(id)
        case .expandSubgraph(let id): model.expandSubgraph(id, undoManager: undo)
        case .toggleCollapse: model.toggleCollapsed(model.selection, undoManager: undo)
        case .copy: model.copySelection()
        case .cut: model.cutSelection(undoManager: undo)
        case .duplicate: model.duplicateSelection(undoManager: undo)
        case .arrange(let only): model.arrange(selectionOnly: only, undoManager: undo)
        case .align(let title):
            if let mode = AlignMode.allCases.first(where: { $0.title == title }) { model.alignSelection(mode, undoManager: undo) }
        case .groupSelection: model.groupSelection(undoManager: undo)
        case .collapseToSubgraph: model.collapseSelection(undoManager: undo)
        case .deleteSelection: model.deleteSelection(undoManager: undo)
        case .insertReroute(let link, let at):
            if let input = self.inputName(link) {
                model.insertReroute(into: link.toNode, input: input, at: GraphPoint(x: Double(at.x), y: Double(at.y)), undoManager: undo)
            }
        case .deleteWire(let link):
            if let input = self.inputName(link) { model.disconnect(node: link.toNode, input: input, undoManager: undo) }
            self.editor.selection = .empty
        case .groupColor(let id, let color):
            model.updateGroup(id, actionName: "Group Color", undoManager: undo) { $0.color = color }
        case .deleteGroup(let id, let withNodes): model.deleteGroup(id, withNodes: withNodes, undoManager: undo)
        case .addNode(let at): self.openPalette(at: at.map { GraphPoint(x: Double($0.x), y: Double($0.y)) }, wire: nil)
        case .addOn(let i): model.runAddOn(i)
        case .paste(let at): model.paste(at: at.map { GraphPoint(x: Double($0.x), y: Double($0.y)) }, undoManager: undo)
        case .dropFiles(let urls, let at, let onto):
            model.dropFiles(urls, at: GraphPoint(x: Double(at.x), y: Double(at.y)), onto: onto,
                            forceAsInput: NSEvent.modifierFlags.contains(.option))
        case .dropNode(let type, let at):
            model.addNode(type: type, at: GraphPoint(x: Double(at.x), y: Double(at.y)), undoManager: undo)
        case .exitSubgraph(let level): model.exitSubgraph(to: level)
        case .fit: self.fit()
        case .zoom(let factor): self.zoom(by: factor)
        case .toggleMinimap:
            let on = AppDefaults.shared.object(forKey: "showMinimap") as? Bool ?? true
            AppDefaults.shared.set(!on, forKey: "showMinimap")
        case .choose(let type): self.choose(type)
        case .dismissPalette: self.closePalette()
        }
    }

    /// One edit of the graph, as the SwiftUI editor's gestures made it: one undo step.
    @discardableResult package func apply(_ edit: NodeGraphEdit) -> Bool {
        guard let model else { return false }
        let undo = model.activeUndoManager
        switch edit {
        case .move(let move):
            model.mutateEditor("Move", undoManager: undo) { g in
                for (id, p) in move.positions { g[id]?.position = GraphPoint(x: Double(p.x), y: Double(p.y)) }
            }
        case .connect(let link):
            return self.connect(link, replacing: nil)
        case .reconnect(let old, let new):
            return self.connect(new, replacing: old)
        case .disconnect(let link):
            guard let input = self.inputName(link) else { return false }
            model.disconnect(node: link.toNode, input: input, undoManager: undo)
        case .delete(let ids):
            model.selection = ids
            model.deleteSelection(undoManager: undo)
        case .dropWire(let port, let at):
            guard let wire = self.pendingWire(port, at: at) else { return false }
            self.openPalette(at: wire.point, wire: wire)
        case .activate(let id, let at):
            guard let id else {
                self.openPalette(at: GraphPoint(x: Double(at.x), y: Double(at.y)), wire: nil)
                return true
            }
            if self.cards.subgraphs.contains(id) {
                model.enterSubgraph(id)
            } else if let result = model.active.nodeResults[model.nodeStatePrefix + id] {
                model.show(result, in: model.active)
                model.openViewer(result)
            }
        case .group(let ids):
            model.selection = ids
            model.groupSelection(undoManager: undo)
        case .moveGroup(let move):
            model.mutateEditor("Move Group", undoManager: undo) { g in
                if let i = g.groups?.firstIndex(where: { $0.id == move.group }) {
                    g.groups![i].x = Double(move.position.x)
                    g.groups![i].y = Double(move.position.y)
                }
                for (id, p) in move.nodes.positions { g[id]?.position = GraphPoint(x: Double(p.x), y: Double(p.y)) }
            }
        case .resizeGroup(let id, let size, _):
            model.updateGroup(id, actionName: "Resize Group", undoManager: undo) { g in
                g.width = Double(size.x)
                g.height = Double(size.y)
            }
        case .deleteGroup(let id):
            model.deleteGroup(id, withNodes: false, undoManager: undo)
        case .collapse(let ids, let collapsed):
            model.mutateEditor(collapsed ? "Collapse" : "Expand", undoManager: undo) { g in
                for id in ids where g[id] != nil { g[id]?.collapsed = collapsed ? true : nil }
            }
        case .insertReroute(let link, let at):
            guard let input = self.inputName(link) else { return false }
            model.insertReroute(into: link.toNode, input: input, at: GraphPoint(x: Double(at.x), y: Double(at.y)), undoManager: undo)
        case .setValue(let id, let key, let value):
            guard let node = model.editorGraph[id] else { return false }
            if node.type == Graph.noteType, key == NodeGraphEdit.noteKey {
                model.setEditorLiteral(.string(value), node: id, input: "text", undoManager: undo)
                return true
            }
            guard let spec = self.cards.widgetSpecs[id]?[key], let literal = GraphCards.parse(value, spec) else {
                NSSound.beep()
                // Put the card's value back: the field showed what was typed.
                self.mirror()
                return false
            }
            model.setEditorLiteral(literal, node: id, input: key, undoManager: undo)
        }
        return true
    }

    /// A new wire or a moved one, unless it would close a cycle: one step.
    private func connect(_ link: NodeGraphLink, replacing old: NodeGraphLink?) -> Bool {
        guard let model, let input = self.inputName(link), let output = self.outputName(link) else { return false }
        var g = model.editorGraph
        if let old, let oldInput = self.inputName(old) { g[old.toNode]?.inputs[oldInput] = nil }
        g[link.toNode]?.inputs[input] = .link(node: link.fromNode, output: output)
        var check = model.graph
        if let def = model.editingDefID { check.subgraphs?[def]?.graph = g } else { check = g }
        if model.wouldCreateCycle(check) {
            NSSound.beep()
            return false
        }
        model.mutateEditor(old == nil ? "Connect" : "Reconnect", undoManager: model.activeUndoManager) { level in level = g }
        return true
    }

    func inputName(_ link: NodeGraphLink) -> String? {
        guard let names = self.cards.inputNames[link.toNode], names.indices.contains(link.input) else { return nil }
        return names[link.input]
    }

    func outputName(_ link: NodeGraphLink) -> String? {
        guard let names = self.cards.outputNames[link.fromNode], names.indices.contains(link.output) else { return nil }
        return names[link.output]
    }

    /// A wire dropped on the canvas, as the node search's pending wire.
    private func pendingWire(_ port: NodeGraphPort, at: SIMD2<Float>) -> AppModel.PendingWire? {
        guard let model, let node = model.editorGraph[port.node] else { return nil }
        let point = GraphPoint(x: Double(at.x), y: Double(at.y))
        if port.side == .output {
            guard let names = self.cards.outputNames[port.node], names.indices.contains(port.index) else { return nil }
            let name = names[port.index]
            let type = model.resolvedType(port.node, name) ?? model.schema(for: node)?.output(name)?.type ?? .any
            return AppModel.PendingWire(node: port.node, socket: name, type: type, fromOutput: true, point: point)
        }
        guard let names = self.cards.inputNames[port.node], names.indices.contains(port.index) else { return nil }
        let name = names[port.index]
        let type = model.schema(for: node)?.input(name)?.type ?? .any
        return AppModel.PendingWire(node: port.node, socket: name, type: type, fromOutput: false, point: point)
    }

    // MARK: Node search

    package func openPalette(at point: GraphPoint?, wire: AppModel.PendingWire?) {
        guard let model else { return }
        model.pendingWire = wire
        model.paletteLocation = point ?? wire?.point
        model.showPalette = true
        self.mirroring = true
        put(self.editor, \.paletteWire, wire.map { $0.type.rawValue.uppercased() })
        put(self.editor, \.paletteTakes, wire?.fromOutput ?? true)
        put(self.editor, \.palettePrompt, wire == nil ? "Search nodes" : (wire!.fromOutput ? "Connect to…" : "Feed from…"))
        put(self.editor, \.paletteQuery, "")
        self.mirroring = false
        self.lastQuery = "\u{0}"
        self.filterPalette()
        put(self.editor, \.paletteShown, true)
    }

    /// The node types the query finds; with a wire pending, only those that can join it.
    private func filterPalette() {
        guard let model else { return }
        let q = self.editor.paletteQuery.lowercased()
        self.lastQuery = self.editor.paletteQuery
        let wire = model.pendingWire
        var items: [PaletteItem] = []
        for s in model.schemas {
            guard q.isEmpty || s.displayName.lowercased().contains(q) || s.type.lowercased().contains(q)
                || s.category.lowercased().contains(q) else { continue }
            var socket = ""
            if let wire {
                guard s.type != Graph.rerouteType, let name = AppModel.compatibleSocket(s, for: wire) else { continue }
                socket = wire.fromOutput ? "→ \(name)" : "\(name) →"
            }
            let item = self.paletteCells[s.type] ?? PaletteItem(id: s.type)
            self.paletteCells[s.type] = item
            put(item, \.displayName, s.displayName)
            put(item, \.category, s.category)
            put(item, \.socket, socket)
            items.append(item)
        }
        self.store.setPalette(items)
        self.mirroring = true
        put(self.editor, \.paletteNoMatches, items.isEmpty)
        self.mirroring = false
    }

    /// A pick in the node search: added where it was asked for, connected to the pending wire.
    package func choose(_ type: String) {
        guard let model else { return }
        let undo = model.activeUndoManager
        if let wire = model.pendingWire {
            model.addNode(type: type, connecting: wire, undoManager: undo)
        } else {
            model.addNode(type: type, at: model.paletteLocation ?? self.centrePoint(), undoManager: undo)
        }
        self.closePalette()
    }

    package func closePalette() {
        guard let model else { return }
        model.paletteLocation = nil
        model.pendingWire = nil
        model.showPalette = false
        put(self.editor, \.paletteShown, false)
    }

    /// The node search's query, as typing it does (automation's path).
    package func searchPalette(_ query: String) {
        self.editor.paletteQuery = query
        self.filterPalette()
    }

    package var paletteTypes: [String] { self.store.shown.map(\.id) }

    // MARK: Previews and states

    static func state(_ s: NodeRunState) -> NodeCardState {
        switch s {
        case .pending: .queued
        case .running(let step, let total): .running(step: step, total: total)
        case .cached: .cached
        case .done(let seconds, _): .done(seconds: seconds)
        case .failed(let message): .failed(message)
        }
    }

    private func texture(_ id: String, _ result: NodeResult) -> BitmapTexture? {
        guard let image = result.image else { return nil }
        if let cached = self.textures[id], cached.image === image { return cached.texture }
        guard let texture = ImageManager.shared.texture(for: image) else { return nil }
        self.textures[id] = (image, texture)
        return texture
    }

    private func liveTexture(_ image: CGImage) -> BitmapTexture? {
        if let live = self.live, live.image === image { return live.texture }
        guard let texture = ImageManager.shared.texture(for: image) else { return nil }
        self.live = (image, texture)
        return texture
    }

    // MARK: The Studio agent's anchors

    /// `graph-node:<id>` for each card whose middle is on the canvas, and `graph-canvas`: what the Studio agent points
    /// at, as the SwiftUI editor's anchors were.
    private func updateAnchors() {
        var names: Set<String> = ["graph-canvas"]
        EditorAnchors.set("graph-canvas", frame: { [weak self] in self?.screenFrame(nil) }, window: { [weak self] in
            self?.canvasView?.window
        })
        for node in self.cards.nodes {
            let name = "graph-node:\(node.id)"
            names.insert(name)
            let id = node.id
            EditorAnchors.set(name, frame: { [weak self] in self?.screenFrame(id) }, window: { [weak self] in
                self?.canvasView?.window
            })
        }
        for gone in self.anchorNames.subtracting(names) { EditorAnchors.remove(gone) }
        self.anchorNames = names
    }

    /// Where on screen the wire out of `node`'s output `output` runs, `past` graph points from its socket: what a
    /// right click on it hits (the smoke checks' real events).
    package func screenPoint(wireFrom node: String, output: Int, past: Float) -> CGPoint? {
        guard let view = self.canvasView, let window = view.window,
              let card = self.editor.nodes.first(where: { $0.id == node }) else { return nil }
        let p = self.editor.viewport.toView(card.outputPoint(output) + SIMD2(past, 0)) + self.editor.origin
        let y = view.isFlipped ? CGFloat(p.y) : view.bounds.height - CGFloat(p.y)
        return window.convertPoint(toScreen: view.convert(CGPoint(x: CGFloat(p.x), y: y), to: nil))
    }

    /// Whether every card and group of the level is in view.
    package var levelInView: Bool {
        guard self.editor.size.min() > 0,
              let bounds = NodeGraphGeometry.bounds(of: self.editor.nodes, groups: self.editor.groups) else { return false }
        let v = self.editor.viewport
        let low = v.toGraph(.zero), high = v.toGraph(self.editor.size)
        return bounds.min.x >= low.x && bounds.min.y >= low.y && bounds.max.x <= high.x && bounds.max.y <= high.y
    }

    /// Moves the view far from the cards (a check that F brings them back).
    package func scrollAway() { self.centre(on: SIMD2(20_000, 20_000)) }

    /// A card's frame (or the canvas's, for nil) on screen; nil while its middle is off the canvas.
    private func screenFrame(_ id: String?) -> CGRect? {
        guard let view = self.canvasView, let window = view.window else { return nil }
        // The canvas's part of its window's view (all of it while it had a view of its own).
        let o = self.editor.origin, size = self.editor.size
        var rect = CGRect(x: CGFloat(o.x), y: view.isFlipped ? CGFloat(o.y) : view.bounds.height - CGFloat(o.y + size.y),
                          width: CGFloat(size.x), height: CGFloat(size.y))
        if let id {
            guard let node = self.editor.nodes.first(where: { $0.id == id }) else { return nil }
            let v = self.editor.viewport
            let local = v.toView(node.position)
            let card = node.size * v.zoom
            let middle = local + card * 0.5
            let inset = CGRect(origin: .zero, size: CGSize(width: CGFloat(size.x), height: CGFloat(size.y))).insetBy(dx: 16, dy: 16)
            guard inset.contains(CGPoint(x: CGFloat(middle.x), y: CGFloat(middle.y))) else { return nil }
            let origin = local + o
            let y = view.isFlipped ? CGFloat(origin.y) : view.bounds.height - CGFloat(origin.y + card.y)
            rect = CGRect(x: CGFloat(origin.x), y: y, width: CGFloat(card.x), height: CGFloat(card.y))
        }
        return window.convertToScreen(view.convert(rect, to: nil))
    }
}
