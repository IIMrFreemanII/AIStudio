import AppKit
import Foundation
import MetalGraphicsLib
import ReactiveUI

/// What a row of the inspector is (docs/metalgraphics-migration-plan.md, phase 4.4). The inspector is described by
/// `InspectorBridge` on main as rows of these kinds, so one panel draws a node's inputs, its extras (model, size,
/// prompt tools, mask, GPU server…), a group or the workflow.
public enum InspectorRowKind: String, Sendable {
    /// A section's title.
    case header
    /// A label and a value, read only; `tone` colours the value.
    case info
    /// A sentence under a section, in the secondary label colour.
    case note
    /// A single-line field, kept on Return or after a pause in typing.
    case text
    /// A multiline text editor, kept after a pause in typing.
    case multiline
    /// A number field: what is typed is read as the input's type.
    case number
    /// A number field with a Random button.
    case seed
    /// A path field with a Choose… button.
    case path
    case toggle
    /// A menu of `options`; an option whose value starts with `InspectorRowItem.actionPrefix` runs an action.
    case choice
    case stepper
    /// A row of buttons: `options` are their ids and titles.
    case buttons
    /// A picture with a title and lines beside it.
    case thumbnail
    /// A spinner and a line, with a Stop button (`options`).
    case status
}

/// One option of a choice row, or one button of a buttons row.
public struct InspectorOption: Hashable, Sendable {
    public var value: String
    public var title: String
    public var enabled: Bool
    public var destructive: Bool

    public init(_ value: String, _ title: String, enabled: Bool = true, destructive: Bool = false) {
        self.value = value
        self.title = title
        self.enabled = enabled
        self.destructive = destructive
    }
}

/// One row of the inspector, bound by its component. The tree writes `value`, `isOn` and `number` as the user edits;
/// a field advances `commits` on Return (the bridge also keeps typed text after a pause), and a button writes
/// `pressed`.
@Model
public final class InspectorRowItem: Identifiable {
    public let id: String
    public var kind: InspectorRowKind = .info
    public var label: String = ""
    public var value: String = ""
    public var prompt: String = ""
    /// 0 the label colour, 1 secondary, 2 warning, 3 destructive.
    public var tone: Int = 0
    public var options: [InspectorOption] = []
    public var enabled: Bool = true
    public var isOn: Bool = false
    public var number: Int = 0
    public var minimum: Int = 0
    public var maximum: Int = 100
    public var image: NSImage = NSImage()
    public var hasImage: Bool = false
    public var detail: String = ""
    /// Advanced by the tree when a field's text is done.
    public var commits: Int = 0
    /// Written by the tree: a button's id, then cleared by the bridge.
    public var pressed: String = ""

    /// A choice option that runs something rather than setting the value ("Add from Link…").
    public static let actionPrefix = "\u{1}"

    public init(id: String) { self.id = id }

    /// The selected option's title, for a choice row's button.
    public var selectedTitle: String {
        self.options.first { $0.value == self.value }?.title ?? (self.value.isEmpty ? "None" : self.value)
    }
}

/// The inspector's rows and the way back to main. Thread-safe: the tree reads it on its own thread.
public final class InspectorStore: @unchecked Sendable {
    public static let shared = InspectorStore()

    private let lock = NSLock()
    private var ids: [String] = []
    private var items: [String: InspectorRowItem] = [:]
    private let observers = ModelObservers()

    public init() {}

    public var changes: ModelObservers { self.observers }
    public var rows: [ModelsRowID] { self.lock.withLock { self.ids.map(ModelsRowID.init) } }
    public func item(_ id: String) -> InspectorRowItem? { self.lock.withLock { self.items[id] } }
    public var shown: [InspectorRowItem] { self.lock.withLock { self.ids.compactMap { self.items[$0] } } }

    /// The rows, in order. Items are kept by id, so a row keeps its field while the rest change.
    public func setRows(_ new: [InspectorRowItem]) {
        let ids = new.map(\.id)
        let changed: Bool = self.lock.withLock {
            for item in new { self.items[item.id] = item }
            let changed = self.ids != ids
            self.ids = ids
            return changed
        }
        if changed { self.observers.notify() }
    }
}

/// The inspector, drawn by MetalGraphics: the rows `InspectorBridge` describes, in a scroll view.
@Component
public final class InspectorPanel: SingleChildElement {
    let store: InspectorStore
    @State var list: [ModelsRowID] = [ModelsRowID("inspector")]

    public init(store: InspectorStore = .shared) {
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                VList(alignment: .leading, spacing: 0, items: self.list) { _ in
                    InspectorRows(store: self.store)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The inspector's rows, refreshed from the store by hand; each built for its kind.
@Component
public final class InspectorRows: SingleChildElement {
    let store: InspectorStore
    @State var rows: [ModelsRowID] = []

    public init(store: InspectorStore) {
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VList(alignment: .leading, spacing: 2, items: self.rows) { row in
            InspectorRows.row(self.store.item(row.id) ?? InspectorRowItem(id: row.id))
        }
    }

    static func row(_ item: InspectorRowItem) -> UIElement {
        switch item.kind {
        case .header: InspectorHeaderRow(item: item)
        case .info: InspectorInfoRow(item: item)
        case .note: InspectorNoteRow(item: item)
        case .text, .number: InspectorFieldRow(item: item)
        case .seed: InspectorSeedRow(item: item)
        case .path: InspectorPathRow(item: item)
        case .multiline: InspectorTextRow(item: item)
        case .toggle: InspectorToggleRow(item: item)
        case .choice: InspectorChoiceRow(item: item)
        case .stepper: InspectorStepperRow(item: item)
        case .buttons: InspectorButtonsRow(item: item)
        case .thumbnail: InspectorThumbnailRow(item: item)
        case .status: InspectorStatusRow(item: item)
        }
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

/// A section's title, with room above it.
@Component
public final class InspectorHeaderRow: SingleChildElement {
    @Bindable let item: InspectorRowItem

    public init(item: InspectorRowItem) {
        self.item = item
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        Text(self.item.label)
            .font(Theme.current.typography.headline)
            .padding(.top, 14)
            .padding(.bottom, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A label and a value.
@Component
public final class InspectorInfoRow: SingleChildElement {
    @Bindable let item: InspectorRowItem

    public init(item: InspectorRowItem) {
        self.item = item
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        HStack(spacing: 8) {
            Text(self.item.label).font(Theme.current.typography.callout).foregroundColor(.secondaryLabel).lineLimit(1)
            Spacer()
            Text(self.item.value).font(Theme.current.typography.callout).foregroundColor(InspectorInfoRow.color(self.item.tone)).lineLimit(2)
        }
        .frame(maxWidth: .infinity, minHeight: 24)
    }

    static func color(_ tone: Int) -> float4 {
        switch tone {
        case 1: .secondaryLabel
        case 2: .warning
        case 3: .destructive
        default: .label
        }
    }
}

/// A sentence in the secondary label colour, wrapped.
@Component
public final class InspectorNoteRow: SingleChildElement {
    @Bindable let item: InspectorRowItem

    public init(item: InspectorRowItem) {
        self.item = item
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        Text(self.item.value)
            .font(Theme.current.typography.subheadline)
            .foregroundColor(InspectorInfoRow.color(self.item.tone == 0 ? 1 : self.item.tone))
            .padding(.vertical, 2)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A label and a single-line field: the text is kept on Return, or after a pause in typing.
@Component
public final class InspectorFieldRow: SingleChildElement {
    @Bindable let item: InspectorRowItem

    public init(item: InspectorRowItem) {
        self.item = item
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        HStack(spacing: 8) {
            Text(self.item.label).font(Theme.current.typography.callout).foregroundColor(.secondaryLabel).lineLimit(1)
            Spacer()
            TextField("", text: $item.value, prompt: self.item.prompt)
                .onSubmit { self.commit() }
                .frame(width: 170)
        }
        .frame(maxWidth: .infinity, minHeight: 28)
    }

    func commit() { self.item.commits += 1 }

}

/// A seed: its field and Random.
@Component
public final class InspectorSeedRow: SingleChildElement {
    @Bindable let item: InspectorRowItem

    public init(item: InspectorRowItem) {
        self.item = item
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        HStack(spacing: 8) {
            Text(self.item.label).font(Theme.current.typography.callout).foregroundColor(.secondaryLabel).lineLimit(1)
            Spacer()
            TextField("", text: $item.value, prompt: self.item.prompt)
                .onSubmit { self.commit() }
                .frame(width: 110)
            Button("Random") { self.random() }
                .buttonStyle(.borderless)
                .help("A random seed")
        }
        .frame(maxWidth: .infinity, minHeight: 28)
    }

    func commit() { self.item.commits += 1 }


    func random() { self.item.pressed = "random" }
}

/// A path: its field and Choose….
@Component
public final class InspectorPathRow: SingleChildElement {
    @Bindable let item: InspectorRowItem

    public init(item: InspectorRowItem) {
        self.item = item
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        HStack(spacing: 8) {
            Text(self.item.label).font(Theme.current.typography.callout).foregroundColor(.secondaryLabel).lineLimit(1)
            Spacer()
            TextField("", text: $item.value, prompt: self.item.prompt)
                .onSubmit { self.commit() }
                .frame(width: 120)
            Button("Choose…") { self.choose() }.buttonStyle(.bordered)
        }
        .frame(maxWidth: .infinity, minHeight: 28)
    }

    func commit() { self.item.commits += 1 }


    func choose() { self.item.pressed = "choose" }
}

/// A label over a multiline editor, kept after a pause in typing.
@Component
public final class InspectorTextRow: SingleChildElement {
    @Bindable let item: InspectorRowItem

    public init(item: InspectorRowItem) {
        self.item = item
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 6) {
            Text(self.item.label)
                .font(Theme.current.typography.subheadline)
                .foregroundColor(.secondaryLabel)
            TextEditor(text: $item.value)
                .lineWrapping(.soft)
                .frame(maxWidth: .infinity, minHeight: 120, maxHeight: 120)
                .border(.separator, width: 0.5, in: .rect(cornerRadius: 6))
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

}

/// A switch.
@Component
public final class InspectorToggleRow: SingleChildElement {
    @Bindable let item: InspectorRowItem

    public init(item: InspectorRowItem) {
        self.item = item
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        Toggle(self.item.label, isOn: $item.isOn)
            .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
    }
}

/// A label and a menu of the options: the selected one's title on the button.
@Component
public final class InspectorChoiceRow: SingleChildElement {
    @Bindable let item: InspectorRowItem

    public init(item: InspectorRowItem) {
        self.item = item
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        HStack(spacing: 8) {
            Text(self.item.label).font(Theme.current.typography.callout).foregroundColor(.secondaryLabel).lineLimit(1)
            Spacer()
            Menu(self.item.selectedTitle, items: self.entries)
        }
        .frame(maxWidth: .infinity, minHeight: 28)
    }

    /// The options, the selected one checked; one that runs an action is set off by a separator.
    func entries() -> [UIElement] {
        var out: [UIElement] = []
        var actions = false
        for option in self.item.options {
            let isAction = option.value.hasPrefix(InspectorRowItem.actionPrefix)
            if isAction, !actions, !out.isEmpty {
                out.append(MenuSeparator())
                actions = true
            }
            let value = option.value
            out.append(MenuItem(option.title, checked: !isAction && value == self.item.value, disabled: !option.enabled) { [item] in
                if isAction { item.pressed = value } else { item.value = value }
            })
        }
        return out
    }
}

/// A count with − and +.
@Component
public final class InspectorStepperRow: SingleChildElement {
    @Bindable let item: InspectorRowItem

    public init(item: InspectorRowItem) {
        self.item = item
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        HStack(spacing: 8) {
            Text(self.item.label).font(Theme.current.typography.callout).foregroundColor(.secondaryLabel).lineLimit(1)
            Spacer()
            Text(self.item.value).font(Theme.current.typography.callout).foregroundColor(.secondaryLabel)
            Stepper("", value: $item.number, in: 1 ... 16)
                .accessibilityLabel(self.item.label)
        }
        .frame(maxWidth: .infinity, minHeight: 28)
    }
}

/// A row of buttons, after its label when it has one (an add-on's name).
@Component
public final class InspectorButtonsRow: SingleChildElement {
    let item: InspectorRowItem
    @State var buttons: [ModelsRowID] = []

    public init(item: InspectorRowItem) {
        self.item = item
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        HStack(spacing: 8) {
            Text(self.item.label).font(Theme.current.typography.callout).lineLimit(1)
            Spacer()
            HList(spacing: 6, items: self.buttons) { b in
                InspectorButtonsRow.button(self.item, b.id)
            }
        }
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
    }

    static func button(_ item: InspectorRowItem, _ id: String) -> UIElement {
        let option = item.options.first { $0.value == id } ?? InspectorOption(id, id)
        return Button(option.title, role: option.destructive ? .destructive : nil) { item.pressed = id }
            .buttonStyle(.bordered)
            .disabled(!option.enabled || !item.enabled)
            .font(Theme.current.typography.callout)
    }

    public override func onMount(_ context: UIContext) {
        self.item.__observers(named: "options").add(self, token: 1)
        self.refresh()
    }

    public override func onUnmount(_ context: UIContext) {
        self.item.__observers(named: "options").remove(self)
    }

    public override func __modelDidChange(_ token: Int, _ animated: Bool) {
        self.refresh()
    }

    private func refresh() {
        let ids = self.item.options.map { ModelsRowID($0.value) }
        if ids != self.buttons { self.buttons = ids }
    }
}

/// A picture, its title and the lines under it.
@Component
public final class InspectorThumbnailRow: SingleChildElement {
    @Bindable let item: InspectorRowItem

    public init(item: InspectorRowItem) {
        self.item = item
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        HStack(alignment: .top, spacing: 10) {
            Image(nsImage: self.item.image)
                .resizable()
                .scaledToFill()
                .frame(width: 72, height: 72)
                .clipShape(.rect(cornerRadius: 6))
            VStack(alignment: .leading, spacing: 3) {
                Text(self.item.label).lineLimit(1)
                Text(self.item.detail)
                    .font(Theme.current.typography.subheadline)
                    .foregroundColor(.secondaryLabel)
            }
            Spacer()
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A spinner, what is happening, and Stop.
@Component
public final class InspectorStatusRow: SingleChildElement {
    @Bindable let item: InspectorRowItem

    public init(item: InspectorRowItem) {
        self.item = item
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        HStack(spacing: 8) {
            AnimatedIcon(.spinner, trigger: .none, loop: true).foregroundColor(.accent).iconSize(14)
            Text(self.item.value).foregroundColor(.secondaryLabel).lineLimit(1)
            Spacer()
            Button("Stop") { self.stop() }.buttonStyle(.bordered)
        }
        .frame(maxWidth: .infinity, minHeight: 28)
    }

    func stop() { self.item.pressed = "stop" }
}
