import Foundation
import MetalGraphicsLib
import ReactiveUI

/// What the sidebar's Servers panel shows beyond its rows: the header's refresh, the empty texts, and the server
/// editor sheet. The app's bridge keeps it in step with the connection store; the tree writes the editor's fields.
@Model
public final class ServersModel {
    public static let shared = ServersModel()

    /// Every server (and the language models) being checked: the refresh button waits.
    public var refreshing: Bool = false
    public var hasMacServers: Bool = false
    public var hasGPUServers: Bool = false
    /// The panel's tab: "servers", or "languageModels" (MGChat's, only while a GPU server is saved).
    public var tab: String = "servers"
    /// The tab switch's frame in the window (x, y, width, height): the Studio agent's `servers-tabs` anchor.
    public var tabsFrame: SIMD4<Float> = .zero

    // The editor sheet: a new server or one saved (its id), what is typed, and what the bridge worked out from it.
    public var editorShown: Bool = false
    public var editorID: String = ""
    public var editorIsNew: Bool = true
    /// "aistudio" (another Mac) or "gpu".
    public var editorKind: String = "aistudio"
    public var editorName: String = ""
    public var editorURL: String = ""
    /// Typed only: the bridge never puts a saved token here.
    public var editorToken: String = ""
    public var editorURLValid: Bool = false
    public var editorInsecure: Bool = false
    public var editorTesting: Bool = false
    /// What Test found ("" before it runs), and whether it connected.
    public var editorResult: String = ""
    public var editorOK: Bool = false

    public init() {}
}

/// One server's row: This Mac, a Mac running `aistudio-cli serve`, or a GPU server.
@Model
public final class ServerItem {
    public var id: String = ""
    public var name: String = ""
    /// The address, or This Mac's line.
    public var detail: String = ""
    public var gpu: Bool = false
    /// The active tab runs here (Mac rows only).
    public var isTarget: Bool = false
    /// "none" (This Mac), "unknown", "checking", "online" or "offline".
    public var status: String = "unknown"
    /// A Mac server online: "M2 Max · 64 GB · 3 models".
    public var info: String = ""
    /// Offline: why.
    public var failure: String = ""
    /// Plain http to a public address.
    public var insecure: Bool = false
    /// A GPU server online: "4 functions · L40S–H100 · from $1.95/h", its functions one a line, and how it bills.
    public var gpuSummary: String = ""
    public var gpuTasks: String = ""
    public var gpuRunner: String = ""
    public var tasksOpen: Bool = false
    public var hasDashboard: Bool = false

    public init(id: String) {
        self.id = id
    }
}

public enum ServersList: Sendable {
    case mac, gpu
}

/// What the panel asks main to do.
public enum ServersAction: Equatable, Sendable {
    /// The header's refresh: every server and the language models.
    case refreshAll
    /// The header's +: the editor, empty.
    case add
    /// Run the active tab on this server ("local" for This Mac).
    case target(String)
    case check(String)
    case dashboard(String)
    case edit(String)
    case remove(String)
    // The editor's buttons.
    case test, save
}

/// The panel's rows, by list, and the way back to main. Thread-safe: the tree reads it on its own thread.
public final class ServersStore: @unchecked Sendable {
    public static let shared = ServersStore()

    public let model: ServersModel
    private let lock = NSLock()
    private var lists: [ServersList: [String]] = [:]
    private var items: [String: ServerItem] = [:]
    private var observers: [ServersList: ModelObservers] = [.mac: ModelObservers(), .gpu: ModelObservers()]
    private var perform: @MainActor @Sendable (ServersAction) -> Void = { _ in }

    public init(model: ServersModel = .shared) {
        self.model = model
    }

    public func changes(_ list: ServersList) -> ModelObservers { self.observers[list]! }

    public func rows(_ list: ServersList) -> [ModelsRowID] {
        self.lock.withLock { (self.lists[list] ?? []).map(ModelsRowID.init) }
    }

    public func item(_ id: String) -> ServerItem? { self.lock.withLock { self.items[id] } }

    public func items(_ list: ServersList) -> [ServerItem] {
        self.lock.withLock { (self.lists[list] ?? []).compactMap { self.items[$0] } }
    }

    /// The list's items, in order; an item no list holds any more is dropped.
    public func setServers(_ list: ServersList, _ new: [ServerItem]) {
        let ids = new.map(\.id)
        let changed: Bool = self.lock.withLock {
            for item in new { self.items[item.id] = item }
            let changed = self.lists[list] != ids
            self.lists[list] = ids
            let kept = Set(self.lists.values.joined())
            self.items = self.items.filter { kept.contains($0.key) }
            return changed
        }
        if changed { self.observers[list]!.notify() }
    }

    public func setActions(perform: @escaping @MainActor @Sendable (ServersAction) -> Void) {
        self.lock.withLock { self.perform = perform }
    }

    public func request(_ action: ServersAction) {
        let perform = self.lock.withLock { self.perform }
        DispatchQueue.main.async { perform(action) }
    }
}
