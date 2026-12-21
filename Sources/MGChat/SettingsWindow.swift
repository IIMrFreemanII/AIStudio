import Foundation
import MetalGraphicsLib
import MGSurfaces
import ReactiveUI

/// A tab of the Settings window.
public enum SettingsTab: String, CaseIterable, Sendable {
    case general, agent
}

/// The Settings window's own state: the tab it shows. A `@Model`, so the window's tree binds it and `settings.open
/// {tab}` sets it from main.
@Model
public final class SettingsWindowModel {
    public static let shared = SettingsWindowModel()

    /// `SettingsTab`'s raw value: "general" or "agent".
    public var tab: String = SettingsTab.general.rawValue

    public init() {}
}

/// What the Settings window tells main: it opened or closed (the Coding Agent tab reads the MCP servers' status while
/// it is on screen).
public enum SettingsWindowAction: Equatable, Sendable {
    case opened, closed
}

/// The Settings window's store: its model, the two tabs' stores, and the way back to main.
public final class SettingsWindowStore: @unchecked Sendable {
    public static let shared = SettingsWindowStore()

    public let model: SettingsWindowModel
    public let general: SettingsStore
    public let agent: AgentSettingsStore
    private let lock = NSLock()
    private var perform: @MainActor @Sendable (SettingsWindowAction) -> Void = { _ in }
    /// A tab chosen from main (`settings.open {tab}`) that the next window opens on, over the one its storage holds.
    private var chosen: SettingsTab?

    public init(model: SettingsWindowModel = .shared, general: SettingsStore = .shared, agent: AgentSettingsStore = .shared) {
        self.model = model
        self.general = general
        self.agent = agent
    }

    public func setActions(_ perform: @escaping @MainActor @Sendable (SettingsWindowAction) -> Void) {
        self.lock.withLock { self.perform = perform }
    }

    /// From a tree, on its window thread (or from main): runs on main.
    public func request(_ action: SettingsWindowAction) {
        let perform = self.lock.withLock { self.perform }
        DispatchQueue.main.async { perform(action) }
    }

    /// Shows `tab`: in the open window now, else in the next one to open. From any thread.
    public func select(_ tab: SettingsTab) {
        self.lock.withLock { self.chosen = tab }
        self.model.tab = tab.rawValue
    }

    /// The tab a new window opens on: the one chosen from main, if any, else `restored`.
    func opening(restored: SettingsTab) -> SettingsTab {
        self.lock.withLock {
            defer { self.chosen = nil }
            return self.chosen ?? restored
        }
    }
}

/// The Settings window, one tree (docs/metalgraphics-migration-plan.md, phase 6.2): a segmented tab bar over General
/// (MGSurfaces' `SettingsPanel`) and Coding Agent (`AgentSettingsPanel`). The tab shown is kept in the window's scene
/// storage, so the window reopens on it. Host-agnostic: whatever hosts the window hands it its `WindowScene`.
@Component
public final class SettingsWindow: SingleChildElement {
    /// The scene storage key of the tab shown.
    public static let tabKey = "Settings.tab"

    @Bindable let model: SettingsWindowModel
    let store: SettingsWindowStore
    let scene: WindowScene
    @State var generalSlot: [AgentSettingsSlot] = [AgentSettingsSlot("general")]
    @State var agentSlot: [AgentSettingsSlot] = [AgentSettingsSlot("agent")]

    public init(scene: WindowScene, store: SettingsWindowStore = .shared) {
        self.model = store.model
        self.store = store
        self.scene = scene
        let tab = store.opening(restored: scene.storage.value(SettingsWindow.tabKey, default: SettingsTab.general))
        store.model.tab = tab.rawValue
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 0) {
            Picker("", selection: $model.tab) {
                Text("General").tag("general")
                Text("Coding Agent").tag("agent")
            }
            .pickerStyle(.segmented)
            .accessibilityLabel("Settings tab")
            .fixedSize()
            .frame(maxWidth: .infinity)
            .padding(10)
            Divider()
            // Each tab's panel is built when its tab comes to the front: the one place every choice of a tab passes
            // through, so it is saved here.
            if self.model.tab == "agent" {
                VList(spacing: 0, items: self.agentSlot) { _ in
                    self.shown(.agent)
                    return AgentSettingsPanel(store: self.store.agent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VList(spacing: 0, items: self.generalSlot) { _ in
                    self.shown(.general)
                    return SettingsPanel(store: self.store.general)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.groupedBackground)
    }

    private func shown(_ tab: SettingsTab) {
        self.scene.storage.set(tab, for: SettingsWindow.tabKey)
    }

    public override func onMount(_ context: UIContext) { self.store.request(.opened) }

    public override func onUnmount(_ context: UIContext) { self.store.request(.closed) }
}
