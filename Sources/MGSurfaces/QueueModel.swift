import Foundation
import MetalGraphicsLib
import ReactiveUI

/// What the sidebar's Queue panel shows beyond its rows: the header's buttons and the empty text. The app's bridge
/// keeps it in step with the queue.
@Model
public final class QueueModel {
    public static let shared = QueueModel()

    public var isEmpty: Bool = true
    /// Clear Finished shows.
    public var hasFinished: Bool = false
    /// Cancel All shows.
    public var hasPending: Bool = false

    public init() {}
}

/// One row: a job, or one row for all the cells of an XY plot.
@Model
public final class QueueRowItem {
    /// The job's id, or "plot-" and the plot's.
    public var id: String = ""
    public var isPlot: Bool = false
    public var title: String = ""
    /// The workflow, and where it runs when that isn't this Mac.
    public var subtitle: String = ""
    /// "pending", "running", "done", "failed" or "cancelled" (a plot: "pending", "running" or "done").
    public var state: String = "pending"
    /// The line under it: the step, the time and seed, why it failed, how many cells are done.
    public var detail: String = ""
    public var showsProgress: Bool = false
    public var progress: Double = 0

    public init(id: String) {
        self.id = id
    }
}

/// What the panel asks main to do.
public enum QueueAction: Equatable, Sendable {
    case clearFinished
    case cancelAll
    /// A row's button: Cancel (the running job), Remove (any other), or for a plot Stop (cells left) or Remove.
    case rowButton(String)
    /// A row dragged: SwiftUI's `move(fromOffsets:toOffset:)` arguments.
    case move(IndexSet, Int)
}

/// The panel's rows and the way back to main. Thread-safe: the tree reads it on its own thread.
public final class QueueStore: @unchecked Sendable {
    public static let shared = QueueStore()

    public let model: QueueModel
    private let lock = NSLock()
    private var ids: [String] = []
    private var items: [String: QueueRowItem] = [:]
    private let observers = ModelObservers()
    private var perform: @MainActor @Sendable (QueueAction) -> Void = { _ in }

    public init(model: QueueModel = .shared) {
        self.model = model
    }

    public var changes: ModelObservers { self.observers }

    public var rows: [ModelsRowID] { self.lock.withLock { self.ids.map(ModelsRowID.init) } }

    public func item(_ id: String) -> QueueRowItem? { self.lock.withLock { self.items[id] } }

    public var allItems: [QueueRowItem] { self.lock.withLock { self.ids.compactMap { self.items[$0] } } }

    /// The rows, in order; an item no row holds any more is dropped.
    public func setRows(_ new: [QueueRowItem]) {
        let ids = new.map(\.id)
        let changed: Bool = self.lock.withLock {
            self.items = Dictionary(new.map { ($0.id, $0) }) { a, _ in a }
            let changed = self.ids != ids
            self.ids = ids
            return changed
        }
        if changed { self.observers.notify() }
    }

    public func setActions(perform: @escaping @MainActor @Sendable (QueueAction) -> Void) {
        self.lock.withLock { self.perform = perform }
    }

    public func request(_ action: QueueAction) {
        let perform = self.lock.withLock { self.perform }
        DispatchQueue.main.async { perform(action) }
    }
}
