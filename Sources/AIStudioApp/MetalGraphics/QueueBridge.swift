import AIStudioLibrary
import Foundation
import GraphRuntime
import MetalGraphicsLib
import MGSurfaces
import Observation

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// Keeps the sidebar's Queue panel (`QueueModel` and its rows) in step with `AppModel.queue`, on main, and does what
/// the panel's buttons and drags ask (the pattern `ModelsBridge` follows). The truth stays in the app's queue.
@MainActor
package final class QueueBridge {
    /// The bridge of the window's model, made when the window hands its model over.
    package static var current: QueueBridge?

    private weak var model: AppModel?
    private let store: QueueStore
    private var queueModel: QueueModel { self.store.model }
    private var mirrorPending = false

    package init(model: AppModel, store: QueueStore = .shared) {
        self.model = model
        self.store = store
        store.setActions(perform: { [weak self] action in _ = self?.perform(action) })
        self.mirror()
    }

    // MARK: Into the model

    /// What the panel shows, again on the next change to the queue.
    package func mirror() {
        guard let model else { return }
        let queue = withObservationTracking {
            // Read here so a server renamed renames the rows that run there.
            _ = model.connections.connections
            return model.queue
        } onChange: { [weak self] in
            Task { @MainActor in self?.scheduleMirror() }
        }
        self.apply(queue, model)
    }

    /// A job reports each step: one mirror per main-queue turn.
    private func scheduleMirror() {
        guard !self.mirrorPending else { return }
        self.mirrorPending = true
        DispatchQueue.main.async {
            self.mirrorPending = false
            self.mirror()
        }
    }

    private func apply(_ queue: [QueueItem], _ model: AppModel) {
        let m = self.queueModel
        put(m, \.isEmpty, queue.isEmpty)
        put(m, \.hasFinished, queue.contains(where: \.isFinished))
        put(m, \.hasPending, queue.contains { $0.status == .pending })

        var seen = Set<UUID>()
        let rows = queue.compactMap { job -> QueueRowItem? in
            guard let group = job.groupID else {
                let item = self.store.item(job.id.uuidString) ?? QueueRowItem(id: job.id.uuidString)
                Self.fill(item, job, server: job.backendID == BackendID.local ? "" : model.backendName(job.backendID))
                return item
            }
            guard seen.insert(group).inserted else { return nil }
            let id = "plot-" + group.uuidString
            let item = self.store.item(id) ?? QueueRowItem(id: id)
            Self.fillPlot(item, group, model)
            return item
        }
        self.store.setRows(rows)
    }

    private static func fill(_ item: QueueRowItem, _ job: QueueItem, server: String) {
        put(item, \.isPlot, false)
        put(item, \.title, job.title)
        put(item, \.subtitle, [job.workflow, server.isEmpty ? "" : "on \(server)"].filter { !$0.isEmpty }.joined(separator: " · "))
        var state = "pending", detail = "", progress = 0.0, shows = false
        switch job.status {
        case .running(let step, let total) where total > 0:
            state = "running"
            shows = true
            progress = Double(step) / Double(total)
            detail = ["Step \(step) of \(total)", job.statusText].compactMap { $0 }.joined(separator: " · ")
        case .running:
            state = "running"
            detail = job.statusText ?? "Running…"
        case .done(let seconds):
            state = "done"
            detail = String(format: "%.1fs", seconds) + (job.seed.map { " · seed \($0)" } ?? "")
                + (job.statusText.map { " · \($0)" } ?? "")
        case .failed(let message):
            state = "failed"
            detail = message
        case .cancelled:
            state = "cancelled"
            detail = "Cancelled"
        case .pending:
            detail = job.seed.map { "Waiting · seed \($0)" } ?? "Waiting"
        }
        put(item, \.state, state)
        put(item, \.detail, detail)
        put(item, \.showsProgress, shows)
        put(item, \.progress, progress)
    }

    private static func fillPlot(_ item: QueueRowItem, _ group: UUID, _ model: AppModel) {
        let spec = model.plots[group]?.spec
        let axes = [spec?.x.input, spec?.y?.input].compactMap { $0 }.joined(separator: " × ")
        let p = model.plotProgress(group)
        put(item, \.isPlot, true)
        put(item, \.title, "XY plot" + (axes.isEmpty ? "" : " · \(axes)"))
        put(item, \.subtitle, "")
        put(item, \.state, p.running ? "running" : p.done == p.total ? "done" : "pending")
        put(item, \.detail, "\(p.done) of \(p.total) images")
        put(item, \.showsProgress, true)
        put(item, \.progress, Double(p.done) / Double(max(p.total, 1)))
    }

    // MARK: Out of the model: what the panel asks

    /// Does what a button or a drag asked. False when it can't now (nothing finished or waiting, an unknown row, a
    /// move with an XY plot queued or out of range).
    @discardableResult package func perform(_ action: QueueAction) -> Bool {
        guard let model else { return false }
        switch action {
        case .clearFinished:
            guard model.queue.contains(where: \.isFinished) else { return false }
            model.clearFinished()
        case .cancelAll:
            guard model.queue.contains(where: { $0.status == .pending }) else { return false }
            model.cancelAll()
        case .rowButton(let id):
            if id.hasPrefix("plot-") {
                guard let group = UUID(uuidString: String(id.dropFirst(5))),
                      model.queue.contains(where: { $0.groupID == group }) else { return false }
                let p = model.plotProgress(group)
                if p.done < p.total { model.cancelPlot(group) } else { model.queue.removeAll { $0.groupID == group } }
            } else {
                guard let uuid = UUID(uuidString: id), let job = model.queue.first(where: { $0.id == uuid }) else {
                    return false
                }
                if case .running = job.status { model.cancelCurrent() } else { model.removeFromQueue(uuid) }
            }
        case .move(let source, let destination):
            // Rows map to the queue's items one to one only without XY plots.
            guard !model.queue.contains(where: { $0.groupID != nil }), !source.isEmpty,
                  source.allSatisfy({ model.queue.indices.contains($0) }),
                  (0...model.queue.count).contains(destination) else { return false }
            model.movePending(from: source, to: destination)
        }
        return true
    }
}

extension QueueItem {
    /// A job as automation and the smoke check queue it, with its status set: nothing runs it until the queue
    /// processes, which only queuing through the app does.
    package init(title: String, workflow: String = "", seed: Int? = nil, status: Status) {
        self.init(graph: Graph(), title: title, seed: seed)
        self.workflow = workflow
        self.status = status
    }
}
