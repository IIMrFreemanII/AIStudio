import AppKit
import Foundation
import MetalGraphicsLib
import MGChat
import MGSurfaces
import ReactiveUI

// A Prompt Engine run, drawn by MetalGraphics (docs/metalgraphics-migration-plan.md, phase 5.9): its status, checklist,
// result and tries. The prompt chat's bar (5.4) and the Studio agent's prompt card (5.10) show it; until they move,
// their SwiftUI shows PromptStudio's `PromptEngineRunView`. The app fills the models from a `PromptEngineRecord`.

/// A run: what it is doing, what it cost, its checklist and its result.
@Model
public final class PromptEngineRunModel {
    public var running: Bool = false
    /// "Judging try 2…", "Done"; "Waiting" before it starts.
    public var status: String = "Waiting"
    /// "Spent $0.07".
    public var spent: String = ""
    /// What went to drafts and what to the language model.
    public var spentHelp: String = ""
    public var error: String = ""
    /// What the drafts are judged against, as chips: laid out in rows by width (`ChipRows`), fixed for the row's id.
    public var hasChecklist: Bool = false
    // The result
    public var hasResult: Bool = false
    public var hasBest: Bool = false
    /// "Result: try 2 on SDXL", or "No result".
    public var resultTitle: String = ""
    public var resultNotes: String = ""
    public var copied: Bool = false
    /// "Use in Node", or "" where the result has nowhere to go.
    public var useTitle: String = ""

    public init() {}
}

/// One try: its picture (in its shape), settings and what the engine thought of it.
@Model
public final class EngineTryItem {
    public var id: String = ""
    /// "Try 2".
    public var title: String = ""
    /// "pass", "needsWork", or "" while it is being checked.
    public var verdict: String = ""
    /// The run chose it.
    public var chosen: Bool = false
    /// "SDXL · seed 1099 · 1 LoRA · $0.012".
    public var detail: String = ""
    public var issues: [String] = []
    /// "Next: weight the framing…", or "".
    public var next: String = ""
    public var prompt: String = ""
    public var negative: String = ""
    public var showPrompt: Bool = false
    public var image: NSImage = NSImage()
    public var hasImage: Bool = false
    public var isVideo: Bool = false
    public var thumbWidth: Float = 120
    public var thumbHeight: Float = 170
    /// The buttons under it (a prompt chat's Copy Prompt, Open as Workflow, Animate).
    public var actions: [EngineTryButton] = []

    public init(id: String) { self.id = id }

    /// The picture's box, in the try's shape: "landscape", "square" or "portrait".
    public func setShape(_ aspect: String) {
        switch aspect {
        case "landscape": (self.thumbWidth, self.thumbHeight) = (200, 125)
        case "square": (self.thumbWidth, self.thumbHeight) = (150, 150)
        default: (self.thumbWidth, self.thumbHeight) = (120, 170)
        }
    }
}

/// A button under a try.
public struct EngineTryButton: Equatable, Sendable {
    public var title: String
    public var disabled: Bool

    public init(title: String, disabled: Bool = false) {
        self.title = title
        self.disabled = disabled
    }
}

/// What a run's card asks main to do; tries are named by their id.
public enum PromptEngineAction: Equatable, Sendable {
    case copyPrompt
    case openAsWorkflow
    case use
    /// A click on a try's picture: the picture or the clip opens.
    case openTry(String)
    /// A button under a try, by its title.
    case tryAction(String, String)
}

/// A run's model, its lists ("checklist" rows, "tries") and the way back to main. Thread-safe, as the other stores.
public final class PromptEngineStore: @unchecked Sendable {
    public let run: PromptEngineRunModel
    /// The checklist's rows of chips and the tries, by id.
    public let lists = CharactersStore()

    private let lock = NSLock()
    private var perform: @MainActor @Sendable (PromptEngineAction) -> Void = { _ in }

    public init(run: PromptEngineRunModel = PromptEngineRunModel()) {
        self.run = run
    }

    public func setActions(perform: @escaping @MainActor @Sendable (PromptEngineAction) -> Void) {
        self.lock.withLock { self.perform = perform }
    }

    public func request(_ action: PromptEngineAction) {
        let perform = self.lock.withLock { self.perform }
        DispatchQueue.main.async { perform(action) }
    }

    /// The checklist as rows of chips no wider than `width`; a row's id holds its chips.
    public func setChecklist(_ items: [String], width: Double) {
        let rows = ChipRows.rows(items.enumerated().map { (i, label) in ("\(i)#" + label, ChipRows.chipWidth(label)) },
                                 width: width, spacing: 6)
        self.lists.setList("checklist", rows.map { "checks:" + $0.joined(separator: "\u{1F}") })
    }

    /// A checklist row's chips, as `setChecklist` wrote them.
    public static func chips(of row: String) -> [String] {
        guard row.hasPrefix("checks:") else { return [] }
        return row.dropFirst(7).split(separator: "\u{1F}").map(String.init)
    }
}

/// One run: status and cost, the error, the checklist, the result and the tries, newest first.
@Component
public final class PromptEngineRunView: SingleChildElement {
    @Bindable let run: PromptEngineRunModel
    let store: PromptEngineStore
    @State var slot: [ModelsRowID] = [ModelsRowID("slot")]

    public init(store: PromptEngineStore) {
        self.run = store.run
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                if self.run.running {
                    AnimatedIcon(.spinner, trigger: .none, loop: true).foregroundColor(.secondaryLabel).iconSize(12)
                }
                Text(self.run.status).font(Theme.current.typography.callout).lineLimit(2)
                Spacer()
                Text(self.run.spent)
                    .font(Theme.current.typography.footnote)
                    .foregroundColor(.secondaryLabel)
                    .help(self.run.spentHelp)
            }
            if !self.run.error.isEmpty {
                Text(self.run.error).font(Theme.current.typography.callout).foregroundColor(.destructive)
            }
            if self.run.hasChecklist {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Checklist").font(Theme.current.typography.callout).foregroundColor(.secondaryLabel)
                    VList(alignment: .leading, spacing: 0, items: self.slot) { _ in
                        CharacterRows(store: self.store.lists, list: "checklist") { row in PromptEngineRunView.checklistRow(row) }
                    }
                }
            }
            if self.run.hasResult {
                VStack(alignment: .leading, spacing: 8) {
                    Text(self.run.resultTitle).font(Theme.current.typography.headline)
                    if !self.run.resultNotes.isEmpty {
                        Text(self.run.resultNotes).font(Theme.current.typography.callout).foregroundColor(.secondaryLabel)
                    }
                    if self.run.hasBest {
                        HStack(spacing: 8) {
                            Button(self.run.copied ? "Copied" : "Copy Prompt") { self.store.request(.copyPrompt) }
                                .buttonStyle(.bordered)
                                .accessibilityLabel("Copy Prompt")
                                .help("Copy the chosen try's prompt")
                            Button("Open as Workflow") { self.store.request(.openAsWorkflow) }
                                .buttonStyle(.bordered)
                                .help("A new workflow tab with this model, prompt, LoRAs and seed.")
                            Spacer()
                            if !self.run.useTitle.isEmpty {
                                Button(self.run.useTitle) { self.store.request(.use) }
                                    .buttonStyle(.borderedProminent)
                                    .help("Use the chosen try's prompt")
                            }
                        }
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.card, in: .rect(cornerRadius: Theme.current.radii.lg))
                .border(.border, width: 0.5, in: .rect(cornerRadius: Theme.current.radii.lg))
            }
            VList(alignment: .leading, spacing: 0, items: self.slot) { _ in
                CharacterRows(store: self.store.lists, list: "tries") { id in PromptEngineRunView.tryCard(self.store, id) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    static func checklistRow(_ row: String) -> UIElement {
        CharacterCellRow(cells: PromptEngineStore.chips(of: row), spacing: 6) { chip in
            EngineChecklistChip(label: String(chip.drop { $0 != "#" }.dropFirst()))
        }
    }

    static func tryCard(_ store: PromptEngineStore, _ id: String) -> UIElement {
        guard let item: EngineTryItem = store.lists.item(id) else { return EmptyElement() }
        return PromptEngineTryCard(store: store, item: item)
    }
}

/// One draft: its picture (a click opens it), settings, and what the engine thought of it; its prompt on demand, and
/// the buttons its chat gives it.
@Component
public final class PromptEngineTryCard: SingleChildElement {
    @Bindable let item: EngineTryItem
    let store: PromptEngineStore
    @State var actions: [ModelsRowID]
    @State var issues: [ModelsRowID]

    public init(store: PromptEngineStore, item: EngineTryItem) {
        self.item = item
        self.store = store
        self.actions = item.actions.map { ModelsRowID($0.title) }
        self.issues = item.issues.enumerated().map { ModelsRowID("\($0)#" + $1) }
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        HStack(alignment: .top, spacing: 12) {
            Button(action: self.open) {
                ZStack {
                    if self.item.hasImage {
                        Image(nsImage: self.item.image).resizable().scaledToFit()
                    }
                }
                .frame(width: self.item.thumbWidth, height: self.item.thumbHeight)
                .background(.fill)
                .clipShape(.rect(cornerRadius: Theme.current.radii.md))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(self.item.isVideo ? "Open the clip" : "Open the picture")
            .help(self.item.isVideo ? "Open the clip" : "Open the picture")
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text(self.item.title).font(Theme.current.typography.headline)
                    if self.item.verdict == "pass" {
                        Text("Passed").font(Theme.current.typography.footnote).foregroundColor(.success)
                    } else if self.item.verdict == "needsWork" {
                        Text("Needs work").font(Theme.current.typography.footnote).foregroundColor(.warning)
                    } else {
                        Text("Checking…").font(Theme.current.typography.footnote).foregroundColor(.tertiaryLabel)
                    }
                    if self.item.chosen {
                        Text("Chosen").font(Theme.current.typography.footnote).foregroundColor(.accent)
                    }
                }
                Text(self.item.detail).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
                VList(alignment: .leading, spacing: 4, items: self.issues) { issue in
                    HStack(spacing: 4) {
                        Image(nsImage: ChatIcons.symbol("xmark.circle")).renderingMode(.template).foregroundColor(.label)
                        Text(String(issue.id.drop { $0 != "#" }.dropFirst())).font(Theme.current.typography.footnote)
                    }
                }
                if !self.item.next.isEmpty {
                    Text(self.item.next).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
                }
                Button(self.item.showPrompt ? "Hide Prompt" : "Show Prompt") { self.item.showPrompt.toggle() }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(self.item.showPrompt ? "Hide Prompt" : "Show Prompt")
                    .help("The prompt this try was drawn with")
                if self.item.showPrompt {
                    Text(self.item.prompt).font(Theme.current.typography.footnote)
                    if !self.item.negative.isEmpty {
                        Text("Negative: " + self.item.negative).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
                    }
                }
                HList(alignment: .top, spacing: 8, items: self.actions) { a in
                    PromptEngineTryCard.actionButton(self.store, self.item, a.id)
                }
            }
            Spacer()
        }
        .padding(10)
        .padding(.bottom, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.card, in: .rect(cornerRadius: Theme.current.radii.lg))
        .border(self.item.chosen ? .accent : .border, width: self.item.chosen ? 1 : 0.5, in: .rect(cornerRadius: Theme.current.radii.lg))
    }

    func open() { self.store.request(.openTry(self.item.id)) }

    static func actionButton(_ store: PromptEngineStore, _ item: EngineTryItem, _ title: String) -> UIElement {
        EngineTryActionButton(store: store, tryID: item.id, title: title,
                              disabled: item.actions.first { $0.title == title }?.disabled ?? false)
    }
}

/// A checklist item, as a chip.
@Component
public final class EngineChecklistChip: SingleChildElement {
    let label: String

    public init(label: String) {
        self.label = label
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        Text(self.label)
            .font(Theme.current.typography.footnote)
            .lineLimit(1)
            .padding(.horizontal, 10)
            .frame(height: 24)
            .background(.fill, in: .capsule)
    }
}

/// A button under a try: its chat does what its title says.
@Component
public final class EngineTryActionButton: SingleChildElement {
    let store: PromptEngineStore
    let tryID: String
    let title: String
    let isOff: Bool

    public init(store: PromptEngineStore, tryID: String, title: String, disabled: Bool) {
        self.store = store
        self.tryID = tryID
        self.title = title
        self.isOff = disabled
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        Button(self.title, action: self.run)
            .buttonStyle(.bordered)
            .disabled(self.isOff)
            .help(self.title)
    }

    func run() { self.store.request(.tryAction(self.tryID, self.title)) }
}
