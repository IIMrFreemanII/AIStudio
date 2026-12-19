import Foundation
import MGSurfaces
import Observation

/// The MetalGraphics surfaces while they are being built (docs/metalgraphics-migration-plan.md): off for users, on with
/// `--metalgraphics-preview`, `AISTUDIO_METALGRAPHICS_PREVIEW=1`, the `metalGraphicsPreview` default, in a session
/// MetalGraphics automation launched, and in `--smoke-metalgraphics`.
package enum MetalGraphicsPreview {
    package nonisolated static var isEnabled: Bool {
        let env = ProcessInfo.processInfo.environment
        let args = CommandLine.arguments
        return args.contains("--metalgraphics-preview") || args.contains("--smoke-metalgraphics")
            || env["AISTUDIO_METALGRAPHICS_PREVIEW"] == "1"
            || env["METALGRAPHICS_AUTOMATION_MODE"] != nil
            || UserDefaults.standard.bool(forKey: "metalGraphicsPreview")
    }

    /// Whether MetalGraphics automation (its MCP server) launched this process: such a run is isolated like a smoke
    /// test (a throwaway library, no restored tabs).
    package nonisolated static var isAutomationLaunch: Bool {
        ProcessInfo.processInfo.environment["METALGRAPHICS_AUTOMATION_MODE"] != nil
    }

    /// Where the windows' `@AppStorage` lives: in a session automation launched, the session's own preferences suite
    /// (`METALGRAPHICS_DEFAULTS_SUITE`, removed when the session closes), so the run neither reads nor changes the
    /// user's layout. It starts with the MetalGraphics Preview panel open: automation finds the app by its
    /// MetalGraphics windows. Otherwise the user's defaults.
    @MainActor package static let appStorage: UserDefaults = {
        guard isAutomationLaunch, let name = ProcessInfo.processInfo.environment["METALGRAPHICS_DEFAULTS_SUITE"],
              let suite = UserDefaults(suiteName: name) else { return .standard }
        if suite.object(forKey: "sidebarPanel") == nil {
            suite.set(SidebarPanel.metalGraphics.rawValue, forKey: "sidebarPanel")
            suite.set(true, forKey: "sidebarOpen")
        }
        return suite
    }()
}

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

    /// The bridge of the window's model, made when the window hands its model over.
    package static var current: TabsBridge?
}
