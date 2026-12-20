import Foundation
import GraphRuntime
import MetalGraphicsLib
import MGSurfaces
import Observation

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// Keeps the sidebar's Node Library (`NodeLibraryModel` and its rows) in step with the app's node registry, on main,
/// filters it by the search, and adds what the library asks for (the pattern `ServersBridge` follows).
@MainActor
package final class NodeLibraryBridge {
    /// The bridge of the window's model, made when the window hands its model over.
    package static var current: NodeLibraryBridge?

    private weak var model: AppModel?
    private let store: NodeLibraryStore
    private var library: NodeLibraryModel { self.store.model }
    private var mirroring = false
    private var watcher: ModelWatcher?
    private var schemas: [NodeSchema] = []
    private var cells: [String: NodeLibraryItem] = [:]

    package init(model: AppModel, store: NodeLibraryStore = .shared) {
        self.model = model
        self.store = store
        store.setActions(perform: { [weak self] action in _ = self?.perform(action) })
        let watcher = ModelWatcher { [weak self] in self?.treeChanged() }
        store.model.__observers(named: "*").add(watcher, token: 0)
        self.watcher = watcher
        self.mirror()
    }

    /// The node types, again when the registry changes (remote nodes come and go with the GPU servers).
    package func mirror() {
        guard let model else { return }
        let schemas = withObservationTracking { model.schemas } onChange: { [weak self] in
            Task { @MainActor in self?.mirror() }
        }
        self.schemas = schemas
        self.filter()
    }

    private func filter() {
        let q = self.library.query.trimmingCharacters(in: .whitespaces).lowercased()
        let matches = self.schemas.filter {
            q.isEmpty || $0.displayName.lowercased().contains(q) || $0.type.lowercased().contains(q)
                || $0.category.lowercased().contains(q)
        }
        let items = matches.map { s -> NodeLibraryItem in
            let item = self.cells[s.type] ?? NodeLibraryItem(id: s.type)
            self.cells[s.type] = item
            put(item, \.displayName, s.displayName)
            put(item, \.category, s.category)
            return item
        }
        self.mirroring = true
        self.store.setItems(items)
        put(self.library, \.noMatches, matches.isEmpty)
        self.mirroring = false
    }

    /// The tree wrote: the search typed.
    private func treeChanged() {
        guard !self.mirroring else { return }
        self.filter()
    }

    /// Types into the search, as its field does (automation's path).
    package func search(_ query: String) {
        self.library.query = query
        self.filter()
    }

    /// Adds what a click asked for, at the centre of the graph (the graph editor places it). False for an unknown type.
    @discardableResult package func perform(_ action: NodeLibraryAction) -> Bool {
        guard let model else { return false }
        switch action {
        case .add(let type):
            guard self.schemas.contains(where: { $0.type == type }) else { return false }
            model.nodeAddRequest = NodeAddRequest(type: type)
        }
        return true
    }
}
