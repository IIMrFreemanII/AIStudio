import AIStudioLibrary
import Foundation
import MGSurfaces
import Observation

/// Keeps `TabsStore` in step with `AppModel`'s tabs, on main, and carries the trees' requests back to the model
/// (the migration plan's state bridge). One per model.
@MainActor
package final class TabsBridge {
    private weak var model: AppModel?
    private let store: TabsStore

    package init(model: AppModel, store: TabsStore = .shared) {
        self.model = model
        self.store = store
        store.setActions(TabsStore.Actions(
            newTab: { [weak model] in model?.newTab() },
            select: { [weak model] id in
                guard let model, model.tabs.contains(where: { $0.id == id }) else { return }
                model.activeTabID = id
            }
        ))
        self.update()
    }

    /// Copies the tabs now, and again on the next change to anything it read.
    private func update() {
        guard let model else { return }
        let tabs = withObservationTracking {
            model.tabs.map { TabSummary(id: $0.id, name: $0.name, isDirty: $0.isDirty, isActive: $0.id == model.activeTabID) }
        } onChange: { [weak self] in
            Task { @MainActor in self?.update() }
        }
        self.store.set(tabs)
    }

    /// The app model's bridge, made by `Bridges.install` at launch.
    package static var current: TabsBridge?
}
