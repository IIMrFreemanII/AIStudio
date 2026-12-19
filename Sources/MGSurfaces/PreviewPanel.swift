import MetalGraphicsLib
import ReactiveUI

/// The first surface drawn by MetalGraphics (phase 1 of docs/metalgraphics-migration-plan.md): the open workflow tabs,
/// read through `TabsStore`, with New Tab and a click to bring a tab in front. Shown in the rail's MetalGraphics
/// Preview panel, which is off unless `MetalGraphicsPreview.isEnabled`.
@Component
public final class PreviewPanel: SingleChildElement {
    let store: TabsStore  // a plain `let`: subscribed by hand (a list over a store's array)
    @State var rows: [PreviewRow] = []
    @State var summary: String = ""

    public init(store: TabsStore) {
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: Theme.current.spacing.sm) {
            PaneHeader("MetalGraphics Preview", detail: self.summary)
            Text("This panel is drawn by MetalGraphics, the UI library AIStudio is moving to.")
                .foregroundColor(.secondaryLabel)
                .padding(Inset(vertical: 0, horizontal: Theme.current.spacing.md))
            Button("New Tab") { self.store.requestNewTab() }
                .buttonStyle(.borderedProminent)
                .padding(Inset(vertical: 0, horizontal: Theme.current.spacing.md))
            VList(alignment: .leading, spacing: 0, items: self.rows) { row in
                ListRow(row.tab.name, detail: row.tab.isDirty ? "Edited" : nil, selected: row.tab.isActive) {
                    self.store.requestSelect(row.tab.id)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    public override func onMount(_ context: UIContext) {
        self.store.changes.add(self, token: 0)
        self.refresh()
    }

    public override func onUnmount(_ context: UIContext) {
        self.store.changes.remove(self)
    }

    public override func __modelDidChange(_ token: Int, _ animated: Bool) {
        self.refresh()
    }

    private func refresh() {
        let tabs = self.store.tabs
        let rows = tabs.map(PreviewRow.init)
        if rows != self.rows { self.rows = rows }
        let summary = tabs.count == 1 ? "1 tab" : "\(tabs.count) tabs"
        if summary != self.summary { self.summary = summary }
    }
}

/// A row's item: its id changes with what the row shows, so a renamed, edited or newly active tab gets a new row
/// (a list keeps each row's element by id).
public struct PreviewRow: Identifiable, Equatable, Sendable {
    public let tab: TabSummary
    public var id: String { "\(self.tab.id)|\(self.tab.name)|\(self.tab.isDirty)|\(self.tab.isActive)" }
}
