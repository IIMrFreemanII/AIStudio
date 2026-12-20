import AppKit
import Foundation
import MetalGraphicsLib
import ReactiveUI
import simd

/// What the results pane and the viewer show (docs/metalgraphics-migration-plan.md, phase 4.5).
public enum ResultsShows: String, Sendable {
    /// Nothing yet: the empty state.
    case empty
    /// A run going, before its first preview step.
    case running
    /// A picture: the live preview, a result, or a file shown from Assets.
    case image
    /// Two pictures compared.
    case compare
    case video
    case audio
    /// A 3D model: drawn by the SwiftUI viewer laid over the pane, until the window moves (4.7).
    case model3d
}

/// The results pane under the canvas: the front tab's live preview or its shown result, and a strip of its results.
@Model
public final class ResultsModel {
    public var collapsed: Bool = false
    public var shows: ResultsShows = .empty
    /// The file shown, by name, in the title bar.
    public var title: String = ""
    public var image: BitmapTexture? = nil
    public var compare: BitmapTexture? = nil
    public var compareMode: ImageViewerMode = .split
    public var zoom: ImageViewerZoom = .fitted
    public var split: Float = 0.5
    public var media: URL = URL(fileURLWithPath: "/")
    public var canReveal: Bool = false
    public var canOpenViewer: Bool = false
    public var showsStrip: Bool = false

    /// The viewer covers the pane: its native view (a 3D model), which would draw above the viewer, hides.
    public var underViewer: Bool = false

    public init() {}
}

/// One of the tab's results in the strip.
@Model
public final class ResultThumbItem: Identifiable {
    public let id: String
    public var image: NSImage = NSImage()
    public var isVideo: Bool = false
    public var selected: Bool = false

    public init(id: String) { self.id = id }
}

/// The full-window viewer: one result, zoomed and panned, compared, or played; ← → through the tab's results.
@Model
public final class ViewerModel {
    public var shown: Bool = false
    public var shows: ResultsShows = .empty
    public var title: String = "Preview"
    /// "3 of 12".
    public var position: String = ""
    /// "1024 × 1024".
    public var size: String = ""
    public var image: BitmapTexture? = nil
    public var compare: BitmapTexture? = nil
    public var zoom: ImageViewerZoom = .fitted
    public var split: Float = 0.5
    public var media: URL = URL(fileURLWithPath: "/")
    public var canPrevious: Bool = false
    public var canNext: Bool = false
    public var canReveal: Bool = false
    /// Points per image pixel fitted, for the zoom bar's percent and steps (the viewer's own `fit`).
    public var pixels: SIMD2<Float> = SIMD2(1, 1)
    public var viewSize: SIMD2<Float> = .zero

    public init() {}

    /// The viewer's fit: the image in the view less 24 points round it (the library's viewer blows a small picture up).
    public var fit: Float {
        let room = simd_max(self.viewSize - 48, SIMD2(repeating: 1))
        return min(room.x / max(self.pixels.x, 1), room.y / max(self.pixels.y, 1))
    }
}

/// What the pane and the viewer ask the app for.
public enum ResultsAction: Sendable, Equatable {
    case reveal
    case openViewer
    case hide
    case copyImage
    case show(String)
    case showAndOpen(String)
    case closeViewer
    case step(Int)
    case revealViewed
}

/// The pane's and the viewer's models and the way back to main. Thread-safe.
public final class ResultsStore: @unchecked Sendable {
    public static let shared = ResultsStore()

    public let model = ResultsModel()
    public let viewer = ViewerModel()
    /// A 3D model shown: the SwiftUI viewer, until it moves. Set on main by the window's bridge.
    public var model3D: NativeViewHost? {
        get { self.lock.withLock { self.model3DHost } }
        set { self.lock.withLock { self.model3DHost = newValue } }
    }
    private var model3DHost: NativeViewHost?
    /// The viewer's 3D model: the SwiftUI viewer, as `model3D`.
    public var viewer3D: NativeViewHost? {
        get { self.lock.withLock { self.viewer3DHost } }
        set { self.lock.withLock { self.viewer3DHost = newValue } }
    }
    private var viewer3DHost: NativeViewHost?
    private let lock = NSLock()
    private var ids: [String] = []
    private var items: [String: ResultThumbItem] = [:]
    private let observers = ModelObservers()
    private var perform: @MainActor @Sendable (ResultsAction) -> Void = { _ in }

    public init() {}

    public var changes: ModelObservers { self.observers }
    public var rows: [ModelsRowID] { self.lock.withLock { self.ids.map(ModelsRowID.init) } }
    public func item(_ id: String) -> ResultThumbItem? { self.lock.withLock { self.items[id] } }

    public func setThumbs(_ new: [ResultThumbItem]) {
        let ids = new.map(\.id)
        let changed: Bool = self.lock.withLock {
            for item in new { self.items[item.id] = item }
            let changed = self.ids != ids
            self.ids = ids
            return changed
        }
        if changed { self.observers.notify() }
    }

    public func setActions(perform: @escaping @MainActor @Sendable (ResultsAction) -> Void) {
        self.lock.withLock { self.perform = perform }
    }

    public func request(_ action: ResultsAction) {
        let perform = self.lock.withLock { self.perform }
        DispatchQueue.main.async { perform(action) }
    }
}

/// The results pane, drawn by MetalGraphics: its title bar, and the result under it.
@Component
public final class ResultsPanel: SingleChildElement {
    @Bindable let model: ResultsModel
    let store: ResultsStore
    @State var strip: [ModelsRowID] = [ModelsRowID("strip")]
    let model3D: NativeViewHost

    public init(store: ResultsStore = .shared) {
        self.model = store.model
        self.store = store
        self.model3D = store.model3D ?? NativeViewHost(label: "3D model") { NSView() }
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("Results").font(Theme.current.typography.headline)
                Text(self.model.collapsed ? "None yet · ⌘↩ runs this workflow" : self.model.title)
                    .font(Theme.current.typography.subheadline)
                    .foregroundColor(.secondaryLabel)
                    .lineLimit(1)
                Spacer()
                if self.model.canReveal {
                    Button(action: { self.store.request(.reveal) }) { Image(icon: .folder).frame(width: 22, height: 22) }
                        .buttonStyle(.borderless)
                        .help("Reveal in Finder")
                }
                if !self.model.collapsed {
                    Button(action: { self.store.request(.openViewer) }) { Image(icon: .zoomIn).frame(width: 22, height: 22) }
                        .buttonStyle(.borderless)
                        .disabled(!self.model.canOpenViewer)
                        .help("Open in the viewer (⌘Y)")
                }
                Button(action: { self.store.request(.hide) }) { Image(icon: .chevronDown).frame(width: 22, height: 22) }
                    .buttonStyle(.borderless)
                    .help("Hide the results pane (⌥⌘R)")
            }
            .padding(.leading, 16)
            .padding(.trailing, 10)
            .frame(maxWidth: .infinity, minHeight: 32, maxHeight: 32)
            if !self.model.collapsed {
                ZStack(alignment: .bottom) {
                    if self.model.shows == .empty {
                        VStack(spacing: 6) {
                            Text("No results yet").font(Theme.current.typography.headline)
                            Text("Press ⌘↩ to run this workflow. Results also show on their Save and Preview nodes.")
                                .font(Theme.current.typography.subheadline)
                                .foregroundColor(.secondaryLabel)
                        }
                    }
                    if self.model.shows == .running {
                        VStack(spacing: 10) {
                            AnimatedIcon(.spinner, trigger: .none, loop: true).foregroundColor(.accent).iconSize(18)
                            Text("Running… the preview shows here as it samples")
                                .font(Theme.current.typography.subheadline)
                                .foregroundColor(.secondaryLabel)
                        }
                    }
                    if self.model.shows == .image {
                        ImageViewer("Result", image: self.model.image, zoom: $model.zoom)
                            .contextMenu(self.imageMenu)
                    }
                    if self.model.shows == .compare {
                        ImageViewer("Result", image: self.model.image, compare: self.model.compare, mode: self.model.compareMode,
                                    zoom: $model.zoom, split: $model.split)
                    }
                    if self.model.shows == .video {
                        MediaPlayer("Result", url: self.model.media, kind: .video)
                    }
                    if self.model.shows == .audio {
                        MediaPlayer("Result", url: self.model.media, kind: .audio)
                    }
                    if self.model.shows == .model3d && !self.model.underViewer {
                        NativeView(self.model3D).frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
        
                    if self.model.showsStrip {
                        ScrollView(.horizontal) {
                            VList(spacing: 0, items: self.strip) { _ in ResultStrip(store: self.store) }
                        }
                        .frame(maxWidth: 520, maxHeight: 56)
                        .glass(.floatingPanel, in: .rect(cornerRadius: 10))
                        .padding(8)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.contentBackground)
    }

    func imageMenu() -> [UIElement] {
        guard self.model.canReveal else { return [] }
        return [
            MenuItem("Open in Viewer", shortcut: "⌘Y") { self.store.request(.openViewer) },
            MenuItem("Reveal in Finder") { self.store.request(.reveal) },
            MenuItem("Copy Image") { self.store.request(.copyImage) },
        ]
    }
}

/// The strip's thumbnails, refreshed from the store by hand.
@Component
public final class ResultStrip: SingleChildElement {
    let store: ResultsStore
    @State var rows: [ModelsRowID] = []

    public init(store: ResultsStore) {
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        HList(spacing: 6, items: self.rows) { row in
            ResultThumb(store: self.store, item: self.store.item(row.id) ?? ResultThumbItem(id: row.id))
        }
        .padding(6)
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

/// One result in the strip: a click shows it, a double click opens it in the viewer.
@Component
public final class ResultThumb: SingleChildElement {
    @Bindable let item: ResultThumbItem
    let store: ResultsStore

    public init(store: ResultsStore, item: ResultThumbItem) {
        self.item = item
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        Image(nsImage: self.item.image)
            .resizable()
            .scaledToFill()
            .frame(width: 44, height: 44)
            .clipShape(.rect(cornerRadius: 4))
            .border(self.item.selected ? .accent : .separator, width: self.item.selected ? 2 : 0.5, in: .rect(cornerRadius: 4))
            .onTap { input in self.tapped(input.clickCount) }
            .help(self.item.isVideo ? "A video: click to show, double-click to open" : "Click to show, double-click to open")
    }

    func tapped(_ count: Int) {
        self.store.request(count >= 2 ? .showAndOpen(self.item.id) : .show(self.item.id))
    }
}

/// The full-window viewer, drawn by MetalGraphics over the window: the bar (name, position, size, zoom, Reveal,
/// Close), the result, and ← → for the tab's others. Escape closes it.
@Component
public final class ViewerPanel: SingleChildElement {
    @Bindable let model: ViewerModel
    let store: ResultsStore
    let model3D: NativeViewHost

    public init(store: ResultsStore = .shared) {
        self.model = store.viewer
        self.store = store
        self.model3D = store.viewer3D ?? NativeViewHost(label: "3D model") { NSView() }
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        ZStack(alignment: .top) {
            // Takes the clicks the result doesn't: nothing under the viewer is reached through it.
            EmptyElement()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.windowBackground)
                .contentShape(.rect)
                .onTap { _ in }
                .help("The viewer")
            if self.model.shows == .image {
                ImageViewer("Viewer", image: self.model.image, zoom: $model.zoom)
                    .onGeometryChange(for: SIMD2<Float>.self, of: { $0.size }) { size in self.model.viewSize = size }
                    .padding(.top, 52)
            }
            if self.model.shows == .compare {
                ImageViewer("Viewer", image: self.model.image, compare: self.model.compare, mode: .split,
                            zoom: $model.zoom, split: $model.split)
                    .padding(40)
            }
            if self.model.shows == .video {
                MediaPlayer("Viewer", url: self.model.media, kind: .video).padding(40)
            }
            if self.model.shows == .model3d {
                NativeView(self.model3D).padding(.vertical, 64).padding(.horizontal, 40)
            }
            if self.model.shows == .audio {
                MediaPlayer("Viewer", url: self.model.media, kind: .audio).padding(40)
            }
            HStack(spacing: 10) {
                Text(self.model.title).font(Theme.current.typography.headline).lineLimit(1)
                Text(self.model.position).foregroundColor(.secondaryLabel)
                Spacer()
                if self.model.shows == .image {
                    Text(self.model.size).foregroundColor(.secondaryLabel)
                    Button(action: { self.zoom(-1) }) { Image(icon: .zoomOut).frame(width: 22, height: 22) }.buttonStyle(.borderless).help("Zoom out (−)")
                    Text("\(self.model.zoom.percent(fit: self.model.fit))%")
                        .font(Theme.current.typography.subheadline)
                        .foregroundColor(.secondaryLabel)
                        .frame(width: 48)
                    Button(action: { self.zoom(1) }) { Image(icon: .zoomIn).frame(width: 22, height: 22) }.buttonStyle(.borderless).help("Zoom in (+)")
                    Button("1:1") { self.actualSize() }.buttonStyle(.borderless).help("Actual size (1)")
                    Button("Fit") { self.fitView() }.buttonStyle(.borderless).help("Fit (0)")
                }
                if self.model.canReveal {
                    Button(action: { self.store.request(.revealViewed) }) { Image(icon: .folder).frame(width: 22, height: 22) }
                        .buttonStyle(.borderless)
                        .help("Reveal in Finder")
                }
                Button(action: { self.close() }) { Image(icon: .xmark).frame(width: 22, height: 22) }.buttonStyle(.borderless).help("Close (Esc)")
            }
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity, minHeight: 40, maxHeight: 40)
            .glass(.floatingPanel, in: .rect(cornerRadius: 10))
            .padding(12)
            HStack {
                Button(action: { self.store.request(.step(-1)) }) { Image(icon: .chevronLeft) }
                    .buttonStyle(.bordered)
                    .disabled(!self.model.canPrevious)
                    .help("Previous (←)")
                Spacer()
                Button(action: { self.store.request(.step(1)) }) { Image(icon: .chevronRight) }
                    .buttonStyle(.bordered)
                    .disabled(!self.model.canNext)
                    .help("Next (→)")
            }
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onKeyPress(keys: [.escape, .leftArrow, .rightArrow, KeyEquivalent("1")], phases: [.down], action: self.key)
    }

    func close() { self.store.request(.closeViewer) }

    func zoom(_ direction: Int) { self.model.zoom = self.model.zoom.stepped(direction, fit: self.model.fit) }

    func actualSize() { self.model.zoom = self.model.zoom.zoomed(to: 1 / max(self.model.fit, 0.001), fit: self.model.fit) }

    func fitView() { self.model.zoom = .fitted }

    func key(_ press: KeyPress) -> KeyPress.Result {
        switch press.key {
        case .escape: self.close()
        case .leftArrow: self.store.request(.step(-1))
        case .rightArrow: self.store.request(.step(1))
        default:
            guard self.model.shows == .image else { return .ignored }
            self.actualSize()
        }
        return .handled
    }
}
