import MetalGraphicsLib

/// One open workflow tab, as the MetalGraphics surfaces see it.
public struct TabSummary: Identifiable, Equatable, Sendable {
    public let id: UUID
    public var name: String
    public var isDirty: Bool
    public var isActive: Bool

    public init(id: UUID, name: String, isDirty: Bool, isActive: Bool) {
        self.id = id
        self.name = name
        self.isDirty = isDirty
        self.isActive = isActive
    }
}

/// The open tabs for MetalGraphics trees, which run on their own window threads and cannot read the main-actor
/// `AppModel` (the migration plan's state bridge, §1). The app's bridge writes it from main; trees subscribe to
/// `changes`. What a tree asks for (a new tab, another tab in front) goes back to main through `actions`.
public final class TabsStore: @unchecked Sendable {
    public static let shared = TabsStore()

    /// What a tree can ask the app to do, run on main. Set by the app's bridge.
    public struct Actions: Sendable {
        public var newTab: @MainActor @Sendable () -> Void
        public var select: @MainActor @Sendable (UUID) -> Void

        public init(newTab: @escaping @MainActor @Sendable () -> Void, select: @escaping @MainActor @Sendable (UUID) -> Void) {
            self.newTab = newTab
            self.select = select
        }

        public static let none = Actions(newTab: {}, select: { _ in })
    }

    public let changes = ModelObservers()
    private let lock = NSLock()
    private var stored: [TabSummary] = []
    private var storedRevision = 0
    private var storedActions = Actions.none

    public init() {}

    public var tabs: [TabSummary] { self.lock.withLock { self.stored } }
    /// Advanced by every change, for `aistudio.inspect`.
    public var revision: Int { self.lock.withLock { self.storedRevision } }

    /// From the app's bridge, on main. Notifies only when something changed.
    public func set(_ tabs: [TabSummary]) {
        let changed = self.lock.withLock { () -> Bool in
            guard tabs != self.stored else { return false }
            self.stored = tabs
            self.storedRevision += 1
            return true
        }
        if changed { self.changes.notify() }
    }

    public func setActions(_ actions: Actions) {
        self.lock.withLock { self.storedActions = actions }
    }

    /// From a tree, on its window thread: runs on main.
    public func requestNewTab() {
        let action = self.lock.withLock { self.storedActions.newTab }
        DispatchQueue.main.async { action() }
    }

    public func requestSelect(_ id: UUID) {
        let action = self.lock.withLock { self.storedActions.select }
        DispatchQueue.main.async { action(id) }
    }
}
