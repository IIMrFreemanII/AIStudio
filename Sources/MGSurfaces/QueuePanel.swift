import Foundation
import MetalGraphicsLib
import ReactiveUI

/// The sidebar's Queue panel, drawn by MetalGraphics (docs/metalgraphics-migration-plan.md, phase 3): pending,
/// running and finished jobs, each with its workflow, and one row per XY plot. Rows drag to reorder. The app's bridge
/// keeps `QueueModel` and the rows' items; the buttons ask main through the store.
@Component
public final class QueuePanel: SingleChildElement {
    @Bindable let model: QueueModel
    let store: QueueStore
    /// One row: the list, a component of its own, is built in a list's row closure.
    @State var list: [ModelsRowID] = [ModelsRowID("queue")]

    public init(store: QueueStore = .shared) {
        self.model = store.model
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text("Queue").font(Theme.current.typography.headline)
                Spacer()
                if self.model.hasFinished {
                    Button("Clear Finished") { self.store.request(.clearFinished) }
                        .buttonStyle(.borderless)
                        .font(Theme.current.typography.footnote)
                }
                if self.model.hasPending {
                    Button("Cancel All", role: .destructive) { self.store.request(.cancelAll) }
                        .buttonStyle(.borderless)
                        .font(Theme.current.typography.footnote)
                }
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 36, maxHeight: 36)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if self.model.isEmpty {
                        Text("Nothing queued. Press ⌘↩ to run the current workflow; results are in Assets › Output.")
                            .font(Theme.current.typography.callout)
                            .foregroundColor(.secondaryLabel)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                    }
                    VList(alignment: .leading, spacing: 0, items: self.list) { _ in
                        QueueRows(store: self.store)
                    }
                }
                .padding(.vertical, 6)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The queue's rows, refreshed from the store by hand (a list over a store's array), dragged to reorder.
@Component
public final class QueueRows: SingleChildElement {
    let store: QueueStore
    @State var rows: [ModelsRowID] = []

    public init(store: QueueStore) {
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VList(alignment: .leading, spacing: 0, items: self.rows) { row in
            QueueRowView(store: self.store, item: self.store.item(row.id) ?? QueueRowItem(id: row.id))
        }
        .onMove(perform: self.move)
    }

    /// A row dropped elsewhere: main moves the queue, and the rows follow it (or stay, with an XY plot queued).
    func move(_ source: IndexSet, _ destination: Int) {
        self.store.request(.move(source, destination))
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

/// A job or an XY plot: how it stands, its title and workflow, its progress or what it came to, and Cancel, Stop or
/// Remove.
@Component
public final class QueueRowView: SingleChildElement {
    @Bindable let item: QueueRowItem
    let store: QueueStore

    public init(store: QueueStore, item: QueueRowItem) {
        self.item = item
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        HStack(alignment: .top, spacing: 8) {
            if self.item.state == "running" {
                AnimatedIcon(.spinner, trigger: .none, loop: true).foregroundColor(.accent).iconSize(14)
            } else if self.item.state == "done" {
                AnimatedIcon(.checkmark, trigger: .none).foregroundColor(.success).iconSize(14)
            } else if self.item.state == "failed" {
                AnimatedIcon(.error, trigger: .none).foregroundColor(.destructive).iconSize(14)
            } else if self.item.state == "cancelled" {
                AnimatedIcon(.stepperMinus, trigger: .none).foregroundColor(.secondaryLabel).iconSize(14)
            } else {
                AnimatedIcon(.clock, trigger: .none).foregroundColor(.secondaryLabel).iconSize(14)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(self.item.title).font(Theme.current.typography.callout).lineLimit(1)
                if !self.item.subtitle.isEmpty {
                    Text(self.item.subtitle)
                        .font(Theme.current.typography.footnote)
                        .foregroundColor(.secondaryLabel)
                        .lineLimit(1)
                }
                if self.item.showsProgress {
                    ProgressView(value: self.item.progress)
                }
                Text(self.item.detail)
                    .font(Theme.current.typography.footnote)
                    .foregroundColor(self.item.state == "failed" ? .destructive : .secondaryLabel)
                    .lineLimit(2)
            }
            Spacer()
            Button(action: self.buttonTapped) { Image(icon: .xmark) }
                .buttonStyle(.borderless)
                .help(QueueRowView.buttonHelp(plot: self.item.isPlot, state: self.item.state))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    func buttonTapped() {
        self.store.request(.rowButton(self.item.id))
    }

    /// What the row's button does, as its tooltip says: Cancel a running job, Stop a plot with cells left, Remove the
    /// rest.
    static func buttonHelp(plot: Bool, state: String) -> String {
        if plot { return state == "done" ? "Remove" : "Stop the plot (finished cells are still saved as a grid)" }
        return state == "running" ? "Cancel" : "Remove"
    }
}
