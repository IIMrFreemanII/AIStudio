import AppKit
import Foundation
import MetalGraphicsLib
import ReactiveUI

/// The welcome page (docs/metalgraphics-migration-plan.md, phase 4.7b): in front when nothing else is open, and from
/// Window › Welcome or the rail's Home. An idea box for the Studio Agent, a start card per kind of work, what was used
/// lately in four columns, and a strip of what was made lately. The app's bridge fills the store and does what it
/// asks.

/// The page's state beyond its rows: the idea typed, and whether the Studio Agent can take it.
@Model
public final class WelcomeModel {
    /// What the idea box holds.
    public var idea: String = ""
    /// A language model is set for the Studio Agent: the box takes ideas.
    public var agentReady: Bool = false
    /// The line under the box: what happens next, that models are being looked for, or that one is needed.
    public var note: String = ""
    /// No language model on any server: the note offers Open Servers.
    public var needsServer: Bool = false
    /// The page's and the idea box's frames in the window (x, y, width, height): what the Studio agent points at.
    public var pageFrame: SIMD4<Float> = .zero
    public var askFrame: SIMD4<Float> = .zero

    public init() {}
}

/// A start card, a recent chat, movie, 3D object or workflow, or a picture or video in the strip.
@Model
public final class WelcomeItem: Identifiable {
    public let id: String
    public var title: String = ""
    /// A card's line about it; a recent's kind and age ("Prompt chat · 2 hours ago").
    public var detail: String = ""
    /// A card's or a recent's kind icon (shown without a picture).
    public var icon: NSImage = NSImage()
    public var hasPicture: Bool = false
    public var picture: NSImage = NSImage()
    /// A strip tile's badge: "video", "model3d" or none.
    public var badge: String = ""
    /// Its frame in the window.
    public var frame: SIMD4<Float> = .zero

    public init(id: String) { self.id = id }
}

public enum WelcomeAction: Sendable, Equatable {
    /// The idea box's words, to the Studio Agent.
    case ask(String)
    /// A start card: `character`, `movie`, `object3d` or `prompt`.
    case start(String)
    /// The Workflow card's menu.
    case blankWorkflow
    case presetGallery
    case openWorkflow
    /// A column's Show All: the sidebar on that panel (`chats`, `movies`, `objects`, `workflows`).
    case showAll(String)
    /// A recent, by its item id.
    case recent(String)
    /// A strip tile, by its item id: the viewer over the strip.
    case made(String)
    case openServers
}

/// The page's rows and the way back to main. Thread-safe.
public final class WelcomeStore: @unchecked Sendable {
    public static let shared = WelcomeStore()
    /// The start cards, in order.
    public static let startIDs = ["character", "movie", "object3d", "prompt", "workflow"]
    /// The recents' columns, by the sidebar panel Show All opens.
    public static let columnIDs = ["chats", "movies", "objects", "workflows"]

    public let model = WelcomeModel()
    private let lock = NSLock()
    private var items: [String: WelcomeItem] = [:]
    private var columns: [String: [String]] = [:]
    private var madeIDs: [String] = []
    private var loadedOnce = false
    private let observers = ModelObservers()
    private var perform: @MainActor @Sendable (WelcomeAction) -> Void = { _ in }

    public init() {
        for (id, title, detail, symbol) in Self.starts {
            let item = WelcomeItem(id: "start:" + id)
            item.title = title
            item.detail = detail
            item.icon = WelcomeIcons.symbol(symbol, size: 15)
            self.items[item.id] = item
        }
    }

    private static let starts: [(String, String, String, String)] = [
        ("character", "Character Chat", "Talk with a character you make, with photos and videos.", "person.2"),
        ("movie", "Movie", "From an idea to a short film, one approved step at a time.", "film"),
        ("object3d", "3D Object", "One object from a picture or a GLB: versions, pins and game-ready exports.", "cube"),
        ("prompt", "Prompt Chat", "An agent writes, drafts and judges prompts with you.", "wand.and.stars"),
        ("workflow", "Workflow", "A node graph: blank, from a preset, or one you saved.", "point.3.connected.trianglepath.dotted"),
    ]

    public var changes: ModelObservers { self.observers }
    public func item(_ id: String) -> WelcomeItem? { self.lock.withLock { self.items[id] } }
    public func column(_ key: String) -> [ModelsRowID] {
        self.lock.withLock { (self.columns[key] ?? []).map(ModelsRowID.init) }
    }
    public var made: [ModelsRowID] { self.lock.withLock { self.madeIDs.map(ModelsRowID.init) } }
    /// The recents were read once: an empty column says so (before, it shows nothing).
    public var loaded: Bool { self.lock.withLock { self.loadedOnce } }

    /// What was used and made lately, by column; items no row holds any more are dropped.
    public func setRecents(columns new: [String: [WelcomeItem]], made: [WelcomeItem]) {
        let columnIDs = new.mapValues { $0.map(\.id) }
        let madeIDs = made.map(\.id)
        let changed: Bool = self.lock.withLock {
            var keep = self.items.filter { $0.key.hasPrefix("start:") }
            for item in new.values.joined() { keep[item.id] = item }
            for item in made { keep[item.id] = item }
            self.items = keep
            let changed = self.columns != columnIDs || self.madeIDs != madeIDs || !self.loadedOnce
            self.columns = columnIDs
            self.madeIDs = madeIDs
            self.loadedOnce = true
            return changed
        }
        if changed { self.observers.notify() }
    }

    public func setActions(perform: @escaping @MainActor @Sendable (WelcomeAction) -> Void) {
        self.lock.withLock { self.perform = perform }
    }

    public func request(_ action: WelcomeAction) {
        let perform = self.lock.withLock { self.perform }
        DispatchQueue.main.async { perform(action) }
    }
}

/// The page's icons, SF Symbols as templates.
public enum WelcomeIcons {
    nonisolated(unsafe) public static let studio = symbol("sparkles", size: 18)
    nonisolated(unsafe) public static let send = symbol("arrow.up", size: 12, weight: .bold)
    nonisolated(unsafe) public static let chevron = symbol("chevron.down", size: 9, weight: .bold)
    nonisolated(unsafe) public static let play = symbol("play.fill", size: 9, weight: .bold)
    nonisolated(unsafe) public static let cube = symbol("cube", size: 9, weight: .bold)

    public static func symbol(_ name: String, size: CGFloat, weight: NSFont.Weight = .medium) -> NSImage {
        let config = NSImage.SymbolConfiguration(pointSize: size, weight: weight)
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config) ?? NSImage()
        image.isTemplate = true
        return image
    }
}

/// The page, scrolling, 880 points at most across.
@Component
public final class WelcomePage: SingleChildElement {
    @Bindable let model: WelcomeModel
    let store: WelcomeStore
    @State var starts: [ModelsRowID] = WelcomeStore.startIDs.map { ModelsRowID("start:" + $0) }
    @State var columns: [ModelsRowID] = WelcomeStore.columnIDs.map(ModelsRowID.init)
    @State var slot: [ModelsRowID] = [ModelsRowID("slot")]

    public init(store: WelcomeStore = .shared) {
        self.model = store.model
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        ScrollView {
            VStack(alignment: .leading, spacing: 32) {
                HStack(spacing: 12) {
                    Image(nsImage: WelcomeIcons.studio).renderingMode(.template).foregroundColor(.accent)
                        .frame(width: 40, height: 40)
                        .background(.role(.accent, alpha: 0.13), in: .capsule)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Welcome to AIStudio").font(Theme.current.typography.largeTitle)
                        Text("Pictures, videos, films and characters, made on your cloud GPU.")
                            .foregroundColor(.secondaryLabel)
                    }
                }
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        TextField("", text: $model.idea, prompt: "What do you want to make?")
                            .onSubmit(self.ask)
                            .disabled(!self.model.agentReady)
                            .frame(maxWidth: .infinity)
                            .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.askPlaced)
                        Button(action: self.ask) {
                            Image(nsImage: WelcomeIcons.send).renderingMode(.template).foregroundColor(.accentForeground)
                                .frame(width: 26, height: 26)
                                .background(.accent, in: .capsule)
                        }
                        .buttonStyle(.plain)
                        .disabled(!self.model.agentReady || self.model.idea.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityLabel("Ask the Studio Agent")
                        .help("Ask the Studio Agent (Return)")
                    }
                    HStack(spacing: 6) {
                        Text(self.model.note).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
                        if self.model.needsServer {
                            Button("Open Servers") { self.store.request(.openServers) }.buttonStyle(.borderless)
                        }
                    }
                }
                VStack(alignment: .leading, spacing: 12) {
                    Text("START").font(Theme.current.typography.footnote).foregroundColor(.tertiaryLabel)
                    HList(alignment: .top, spacing: 12, items: self.starts) { s in
                        WelcomeStartCard(item: self.store.item(s.id) ?? WelcomeItem(id: s.id), store: self.store)
                    }
                }
                VStack(alignment: .leading, spacing: 12) {
                    Text("RECENT").font(Theme.current.typography.footnote).foregroundColor(.tertiaryLabel)
                    HList(alignment: .top, spacing: 20, items: self.columns) { c in
                        WelcomeColumn(store: self.store, key: c.id)
                    }
                }
                VStack(alignment: .leading, spacing: 12) {
                    Text("RECENT GENERATIONS").font(Theme.current.typography.footnote).foregroundColor(.tertiaryLabel)
                    VList(spacing: 0, items: self.slot) { _ in WelcomeMadeStrip(store: self.store) }
                }
            }
            .frame(maxWidth: 880, alignment: .leading)
            .padding(.horizontal, 32)
            .padding(.top, 44)
            .padding(.bottom, 32)
            .frame(maxWidth: .infinity)
        }
        .background(.windowBackground)
        .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.pagePlaced)
    }

    /// Return or the arrow: the idea to the Studio Agent (main clears the box).
    func ask() {
        let text = self.model.idea.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, self.model.agentReady else { return }
        self.store.request(.ask(text))
    }

    func askPlaced(_ frame: SIMD4<Float>) { self.model.askFrame = frame }
    func pagePlaced(_ frame: SIMD4<Float>) { self.model.pageFrame = frame }
}

/// A start card: an icon tile, a title and a line about it, lit under the pointer. Workflow's opens a menu.
@Component
public final class WelcomeStartCard: SingleChildElement {
    @Bindable let item: WelcomeItem
    let store: WelcomeStore
    @State var hovered: Bool = false
    @State var menuShown: Bool = false

    public init(item: WelcomeItem, store: WelcomeStore) {
        self.item = item
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        Button(action: self.tapped) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Image(nsImage: self.item.icon).renderingMode(.template).foregroundColor(.accent)
                        .frame(width: 32, height: 32)
                        .background(.role(.accent, alpha: 0.13), in: .rect(cornerRadius: Theme.current.radii.md))
                    Spacer()
                    if self.item.id == "start:workflow" {
                        Image(nsImage: WelcomeIcons.chevron).renderingMode(.template).foregroundColor(.tertiaryLabel)
                    }
                }
                Text(self.item.title).font(Theme.current.typography.headline)
                Text(self.item.detail)
                    .font(Theme.current.typography.footnote)
                    .foregroundColor(.secondaryLabel)
                    .lineLimit(4)
            }
            .padding(12)
            .frame(maxWidth: .infinity, minHeight: 118, alignment: .topLeading)
            .background(self.hovered ? .hover : .card, in: .rect(cornerRadius: Theme.current.radii.lg))
            .border(.separator, width: 0.5, in: .rect(cornerRadius: Theme.current.radii.lg))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(self.item.title)
        .help(self.item.detail)
        .onHover { hovered, _ in self.hovered = hovered }
        .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.placed)
        .popover(isPresented: $menuShown) {
            VStack(alignment: .leading, spacing: 2) {
                Button("Blank Workflow") { self.choose(.blankWorkflow) }.buttonStyle(.borderless)
                Button("From a Preset…") { self.choose(.presetGallery) }.buttonStyle(.borderless)
                Divider()
                Button("Open…") { self.choose(.openWorkflow) }.buttonStyle(.borderless)
            }
            .padding(8)
        }
    }

    func tapped() {
        if self.item.id == "start:workflow" {
            self.menuShown = true
        } else {
            self.store.request(.start(String(self.item.id.dropFirst("start:".count))))
        }
    }

    func choose(_ action: WelcomeAction) {
        self.menuShown = false
        self.store.request(action)
    }

    func placed(_ frame: SIMD4<Float>) { self.item.frame = frame }
}

/// A column of recents with its Show All, refreshed from the store by hand.
@Component
public final class WelcomeColumn: SingleChildElement {
    let store: WelcomeStore
    let key: String
    let title: String
    let empty: String
    @State var rows: [ModelsRowID] = []
    /// Read, and nothing in it.
    @State var isEmpty: Bool = false

    public init(store: WelcomeStore, key: String) {
        self.store = store
        self.key = key
        switch key {
        case "chats": (self.title, self.empty) = ("Chats", "Character, prompt and coding chats show here.")
        case "movies": (self.title, self.empty) = ("Movies", "Films you start show here.")
        case "objects": (self.title, self.empty) = ("3D Objects", "Objects you model show here.")
        default: (self.title, self.empty) = ("Workflows", "Workflows you save or run show here.")
        }
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(self.title).font(Theme.current.typography.headline)
                Spacer()
                Button("Show All") { self.store.request(.showAll(self.key)) }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Show All " + self.title)
                    .help("The sidebar's " + self.title)
            }
            .padding(.bottom, 2)
            if self.isEmpty {
                Text(self.empty)
                    .font(Theme.current.typography.footnote)
                    .foregroundColor(.secondaryLabel)
                    .lineLimit(3)
                    .padding(.vertical, 6)
            }
            VList(alignment: .leading, spacing: 2, items: self.rows) { r in
                WelcomeRecentRow(item: self.store.item(r.id) ?? WelcomeItem(id: r.id), store: self.store)
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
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
        let rows = self.store.column(self.key)
        if rows != self.rows { self.rows = rows }
        let isEmpty = self.store.loaded && rows.isEmpty
        if isEmpty != self.isEmpty { self.isEmpty = isEmpty }
    }
}

/// A recent: its picture (or kind icon), title, and kind and age.
@Component
public final class WelcomeRecentRow: SingleChildElement {
    @Bindable let item: WelcomeItem
    let store: WelcomeStore
    @State var hovered: Bool = false

    public init(item: WelcomeItem, store: WelcomeStore) {
        self.item = item
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        Button(action: { self.store.request(.recent(self.item.id)) }) {
            HStack(spacing: 8) {
                ZStack {
                    EmptyElement().frame(width: 38, height: 38).background(.fill, in: .rect(cornerRadius: Theme.current.radii.md))
                    if self.item.hasPicture {
                        Image(nsImage: self.item.picture)
                            .resizable()
                            .scaledToFill()
                            .frame(width: 38, height: 38)
                            .cornerRadius(Theme.current.radii.md)
                    } else {
                        Image(nsImage: self.item.icon).renderingMode(.template).foregroundColor(.secondaryLabel)
                    }
                }
                .frame(width: 38, height: 38)
                .clipped()
                VStack(alignment: .leading, spacing: 1) {
                    Text(self.item.title).lineLimit(1)
                    Text(self.item.detail).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel).lineLimit(1)
                }
                Spacer()
            }
            .padding(4)
            .frame(maxWidth: .infinity)
            .background(.role(.hover, alpha: self.hovered ? 1 : 0), in: .rect(cornerRadius: Theme.current.radii.md))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(self.item.title)
        .help(self.item.detail)
        .onHover { hovered, _ in self.hovered = hovered }
        .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.placed)
    }

    func placed(_ frame: SIMD4<Float>) { self.item.frame = frame }
}

/// The strip of what was made lately, refreshed from the store by hand.
@Component
public final class WelcomeMadeStrip: SingleChildElement {
    let store: WelcomeStore
    @State var rows: [ModelsRowID] = []
    @State var isEmpty: Bool = false

    public init(store: WelcomeStore) {
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 0) {
            if self.isEmpty {
                Text("Pictures and videos you make in workflows, chats and movies show here.")
                    .font(Theme.current.typography.footnote)
                    .foregroundColor(.secondaryLabel)
            }
            if !self.rows.isEmpty {
                ScrollView(.horizontal) {
                    HList(spacing: 8, items: self.rows) { r in
                        WelcomeMadeTile(item: self.store.item(r.id) ?? WelcomeItem(id: r.id), store: self.store)
                    }
                    .padding(.bottom, 8)
                }
                .frame(height: 112)
            }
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
        let rows = self.store.made
        if rows != self.rows { self.rows = rows }
        let isEmpty = self.store.loaded && rows.isEmpty
        if isEmpty != self.isEmpty { self.isEmpty = isEmpty }
    }
}

/// A picture or video in the strip: its picture (a video's poster, with a play badge; a 3D model's, with a cube).
@Component
public final class WelcomeMadeTile: SingleChildElement {
    @Bindable let item: WelcomeItem
    let store: WelcomeStore
    @State var hovered: Bool = false

    public static let size: Float = 104

    public init(item: WelcomeItem, store: WelcomeStore) {
        self.item = item
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        Button(action: { self.store.request(.made(self.item.id)) }) {
            ZStack(alignment: .bottomLeading) {
                EmptyElement()
                    .frame(width: WelcomeMadeTile.size, height: WelcomeMadeTile.size)
                    .background(.fill, in: .rect(cornerRadius: Theme.current.radii.md))
                if self.item.hasPicture {
                    Image(nsImage: self.item.picture)
                        .resizable()
                        .scaledToFill()
                        .frame(width: WelcomeMadeTile.size, height: WelcomeMadeTile.size)
                        .cornerRadius(Theme.current.radii.md)
                }
                if self.item.badge == "video" {
                    Image(nsImage: WelcomeIcons.play).renderingMode(.template).foregroundColor(.accentForeground)
                        .frame(width: 20, height: 20)
                        .background(.scrim, in: .capsule)
                        .padding(6)
                }
                if self.item.badge == "model3d" {
                    Image(nsImage: WelcomeIcons.cube).renderingMode(.template).foregroundColor(.accentForeground)
                        .frame(width: 20, height: 20)
                        .background(.scrim, in: .capsule)
                        .padding(6)
                }
            }
            .frame(width: WelcomeMadeTile.size, height: WelcomeMadeTile.size)
            .clipped()
            .border(.separator, width: 0.5, in: .rect(cornerRadius: Theme.current.radii.md))
            .opacity(self.hovered ? 0.85 : 1)
            // On the picture, not the button: a hover wrapper outside it would hide the button's label.
            .onHover { hovered, _ in self.hovered = hovered }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(self.item.title)
        .help(self.item.title)
        .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.placed)
    }

    func placed(_ frame: SIMD4<Float>) { self.item.frame = frame }
}
