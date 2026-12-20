import AppKit
import Foundation
import MetalGraphicsLib
import ReactiveUI

/// Add from Link and Add LoRA File (docs/metalgraphics-migration-plan.md, phase 4.7b): one sheet for the main window
/// (the inspector's LoRA and cloud model rows) and the Models window, each tree presenting it while its flag is set.
/// A link is looked up (a Civitai page or a Hugging Face link), then named, given a family, and installed on this Mac
/// and the GPU servers picked. The app's bridge does the looking up and the adding.

@Model
public final class LibraryAddModel {
    /// The sheet is up on the main window, or on the Models window.
    public var mainShown: Bool = false
    public var modelsShown: Bool = false
    /// "Add from Link" or "Add LoRA File".
    public var title: String = "Add from Link"
    /// A file from disk is added (no link to look up).
    public var isFile: Bool = false
    public var fileName: String = ""
    public var fileSize: String = ""
    /// The link typed.
    public var link: String = ""
    /// `idle`, `looking`, `failed` or `found`.
    public var lookup: String = "idle"
    /// Why a lookup failed.
    public var failure: String = ""
    /// What the link points at: its title, a line of facts, its base model and trigger words, and a sample picture.
    public var cardTitle: String = ""
    public var cardDetail: String = ""
    public var cardBase: String = ""
    public var cardTrigger: String = ""
    public var hasCardPicture: Bool = false
    public var cardPicture: NSImage = NSImage()
    /// "Already in your library as …", when the link's file is.
    public var existingNote: String = ""
    /// The name and family chosen; `family` is a family's id, empty for none.
    public var name: String = ""
    public var family: String = ""
    public var familyTitle: String = "None"
    /// The families, as (id, title), for the menu.
    public var families: [LibraryFamily] = []
    /// What stops an install, or is needed first: shown in warning colour under the targets.
    public var warning: String = ""
    /// The details (name, family, targets) show: a file, or a link found.
    public var showDetails: Bool = false
    public var addTitle: String = "Add"
    public var canAdd: Bool = false

    public init() {}
}

public struct LibraryFamily: Equatable, Sendable {
    public var id: String
    public var title: String
    public init(id: String, title: String) {
        self.id = id
        self.title = title
    }
}

/// Where it installs: this Mac or a GPU server, on or off, and what it says about it.
@Model
public final class LibraryTarget: Identifiable {
    public let id: String
    public var name: String = ""
    public var on: Bool = false
    /// Off when it can't take this item (a model family it doesn't run) or is fixed (a file is on this Mac).
    public var enabled: Bool = true
    /// "can download", "already there", "needs your Hugging Face token"…
    public var note: String = ""
    /// `ok`, `warning`, `plain`, or `checking` (a spinner).
    public var tone: String = "plain"

    public init(id: String) { self.id = id }
}

public enum LibraryAddAction: Equatable, Sendable {
    case lookUp
    case add
    case cancel
    case family(String)
}

/// The sheet's model, its targets and the way back to main. Thread-safe.
public final class LibraryAddStore: @unchecked Sendable {
    public static let shared = LibraryAddStore()

    public let model = LibraryAddModel()
    private let lock = NSLock()
    private var targetIDs: [String] = []
    private var targets: [String: LibraryTarget] = [:]
    private let observers = ModelObservers()
    private var perform: @MainActor @Sendable (LibraryAddAction) -> Void = { _ in }

    public init() {}

    public var changes: ModelObservers { self.observers }
    public var targetRows: [ModelsRowID] { self.lock.withLock { self.targetIDs.map(ModelsRowID.init) } }
    public func target(_ id: String) -> LibraryTarget? { self.lock.withLock { self.targets[id] } }

    public func setTargets(_ new: [LibraryTarget]) {
        let ids = new.map(\.id)
        let changed: Bool = self.lock.withLock {
            self.targets = Dictionary(new.map { ($0.id, $0) }) { a, _ in a }
            let changed = self.targetIDs != ids
            self.targetIDs = ids
            return changed
        }
        if changed { self.observers.notify() }
    }

    public func setActions(perform: @escaping @MainActor @Sendable (LibraryAddAction) -> Void) {
        self.lock.withLock { self.perform = perform }
    }

    public func request(_ action: LibraryAddAction) {
        let perform = self.lock.withLock { self.perform }
        DispatchQueue.main.async { perform(action) }
    }
}

/// The sheet, 520 points wide.
@Component
public final class LibraryAddPanel: SingleChildElement {
    @Bindable let model: LibraryAddModel
    let store: LibraryAddStore
    @State var slot: [ModelsRowID] = [ModelsRowID("slot")]

    public init(store: LibraryAddStore = .shared) {
        self.model = store.model
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 14) {
            Text(self.model.title).font(Theme.current.typography.headline)
            if self.model.isFile {
                HStack(spacing: 8) {
                    Text("File").foregroundColor(.secondaryLabel).frame(width: 60, alignment: .leading)
                    Text(self.model.fileName).lineLimit(1)
                }
                HStack(spacing: 8) {
                    Text("Size").foregroundColor(.secondaryLabel).frame(width: 60, alignment: .leading)
                    Text(self.model.fileSize)
                }
            } else {
                TextField("", text: $model.link, prompt: "Civitai model page or Hugging Face link")
                    .onSubmit(self.lookUp)
                    .frame(width: 460)
                if self.model.lookup == "looking" {
                    HStack(spacing: 6) {
                        AnimatedIcon(.spinner, trigger: .none, loop: true).foregroundColor(.secondaryLabel).iconSize(12)
                        Text("Looking up the link…").font(Theme.current.typography.subheadline).foregroundColor(.secondaryLabel)
                    }
                }
                if self.model.lookup == "failed" {
                    Text(self.model.failure)
                        .font(Theme.current.typography.subheadline)
                        .foregroundColor(.warning)
                        .lineLimit(4)
                }
                if self.model.lookup == "found" {
                    HStack(alignment: .top, spacing: 10) {
                        if self.model.hasCardPicture {
                            Image(nsImage: self.model.cardPicture)
                                .resizable()
                                .scaledToFill()
                                .frame(width: 64, height: 64)
                                .cornerRadius(Theme.current.radii.md)
                                .clipped()
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            Text(self.model.cardTitle).font(Theme.current.typography.headline).lineLimit(2)
                            Text(self.model.cardDetail)
                                .font(Theme.current.typography.subheadline)
                                .foregroundColor(.secondaryLabel)
                                .lineLimit(2)
                            if !self.model.cardBase.isEmpty {
                                Text(self.model.cardBase).font(Theme.current.typography.subheadline).foregroundColor(.secondaryLabel)
                            }
                            if !self.model.cardTrigger.isEmpty {
                                Text(self.model.cardTrigger).font(Theme.current.typography.subheadline).lineLimit(3)
                            }
                        }
                    }
                    if !self.model.existingNote.isEmpty {
                        Text(self.model.existingNote)
                            .font(Theme.current.typography.subheadline)
                            .foregroundColor(.secondaryLabel)
                            .lineLimit(3)
                    }
                }
            }
            if self.model.showDetails {
                HStack(spacing: 8) {
                    Text("Name").foregroundColor(.secondaryLabel).frame(width: 60, alignment: .leading)
                    TextField("", text: $model.name, prompt: "Name").frame(width: 300)
                }
                HStack(spacing: 8) {
                    Text("Family").foregroundColor(.secondaryLabel).frame(width: 60, alignment: .leading)
                    Menu(self.model.familyTitle, items: self.familyEntries).help("The model family it fits")
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("Install on").font(Theme.current.typography.subheadline).foregroundColor(.secondaryLabel)
                    VList(alignment: .leading, spacing: 0, items: self.slot) { _ in LibraryTargets(store: self.store) }
                    if !self.model.warning.isEmpty {
                        Text(self.model.warning)
                            .font(Theme.current.typography.subheadline)
                            .foregroundColor(.warning)
                            .lineLimit(8)
                    }
                }
            }
            HStack(spacing: 8) {
                Spacer()
                Button("Cancel") { self.store.request(.cancel) }
                    .buttonStyle(.bordered)
                if !self.model.isFile && self.model.lookup != "found" {
                    Button("Look Up") { self.lookUp() }
                        .buttonStyle(.borderedProminent)
                        .disabled(self.model.link.trimmingCharacters(in: .whitespaces).isEmpty || self.model.lookup == "looking")
                }
                if self.model.showDetails {
                    Button(self.model.addTitle) { self.store.request(.add) }
                        .buttonStyle(.borderedProminent)
                        .disabled(!self.model.canAdd || self.model.name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        .padding(20)
        .frame(width: 520, alignment: .leading)
    }

    func lookUp() {
        guard !self.model.link.trimmingCharacters(in: .whitespaces).isEmpty, self.model.lookup != "looking" else { return }
        self.store.request(.lookUp)
    }

    /// The family menu: none, then each family, the chosen one checked.
    func familyEntries() -> [UIElement] {
        let chosen = self.model.family
        var out: [UIElement] = []
        for f in self.model.families {
            let id = f.id
            out.append(MenuItem(f.title, checked: id == chosen) { [store] in store.request(.family(id)) })
        }
        return out
    }
}

/// The targets, refreshed from the store by hand.
@Component
public final class LibraryTargets: SingleChildElement {
    let store: LibraryAddStore
    @State var rows: [ModelsRowID] = []

    public init(store: LibraryAddStore) {
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VList(alignment: .leading, spacing: 4, items: self.rows) { r in
            LibraryTargetRow(target: self.store.target(r.id) ?? LibraryTarget(id: r.id))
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
        let rows = self.store.targetRows
        if rows != self.rows { self.rows = rows }
    }
}

/// One target: its switch, and what it says about the item.
@Component
public final class LibraryTargetRow: SingleChildElement {
    @Bindable let target: LibraryTarget

    public init(target: LibraryTarget) {
        self.target = target
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        HStack(spacing: 6) {
            Toggle(self.target.name, isOn: $target.on).disabled(!self.target.enabled).frame(width: 200)
            if self.target.tone == "checking" {
                AnimatedIcon(.spinner, trigger: .none, loop: true).foregroundColor(.secondaryLabel).iconSize(11)
            }
            Text(self.target.note)
                .font(Theme.current.typography.subheadline)
                .foregroundColor(LibraryTargetRow.color(self.target.tone))
                .lineLimit(2)
        }
    }

    static func color(_ tone: String) -> float4 {
        switch tone {
        case "ok": .success
        case "warning": .warning
        default: .secondaryLabel
        }
    }
}
