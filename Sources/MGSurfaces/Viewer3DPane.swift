import AppKit
import Foundation
import MetalGraphicsLib
import ReactiveUI

// The 3D viewer drawn by MetalGraphics (docs/metalgraphics-migration-plan.md, phase 5.8): Render3D's frames in a
// `RenderViewport`, which the app makes (`Viewer3DStore.setViewportMaker`: a `Render3DViewportHost` per viewer), and
// the bar the results pane, the viewer and a file's preview show under it. The object's workspace (MGStudios) puts
// the same viewport under its own tools. The truth is the app's: its bridge loads the model, keeps the viewer's view
// mode and lighting, and does what the bar asks (`Viewer3DAction`), the save panels included.

/// One entry of a 3D viewer's menus (Lighting, Inspect): a section's header, a choice, or a separator.
public struct Viewer3DMenuEntry: Equatable, Sendable {
    public enum Kind: Sendable { case header, item, separator }
    public var kind: Kind
    public var id: String
    public var title: String
    public var checked: Bool
    public var enabled: Bool

    public init(_ kind: Kind, id: String = "", title: String = "", checked: Bool = false, enabled: Bool = true) {
        self.kind = kind
        self.id = id
        self.title = title
        self.checked = checked
        self.enabled = enabled
    }

    public static func item(_ id: String, _ title: String, checked: Bool = false, enabled: Bool = true) -> Self {
        Self(.item, id: id, title: title, checked: checked, enabled: enabled)
    }
    public static func header(_ title: String) -> Self { Self(.header, title: title) }
    public static let separator = Self(.separator)
}

/// One 3D viewer, by id ("result", "viewer", "chat-viewer", "file", "object", "object-compare"): what it shows and
/// its bar's state.
@Model
public final class Model3DPaneModel {
    public let id: String
    /// The model is on the GPU: the viewport shows it.
    public var live: Bool = false
    public var loading: Bool = false
    /// Nothing to show, and why: a title and a line ("" for none).
    public var emptyTitle: String = ""
    public var emptyMessage: String = ""
    /// `Model3DViewMode`'s raw value: textured, clay, wireframe, normals, or one of the Inspect menu's.
    public var mode: String = "textured"
    public var inspect: [Viewer3DMenuEntry] = []
    public var lighting: [Viewer3DMenuEntry] = []
    public var lightingHelp: String = ""
    /// "12,000 faces · 8,000 vertices", "Ray tracing 12/64", "Turntable 40%".
    public var status: String = ""
    /// A still or a turntable is being rendered: Render is off.
    public var busy: Bool = false
    public var hasGLB: Bool = false
    public var hasUSDZ: Bool = false
    public var canReveal: Bool = false

    public init(id: String) { self.id = id }
}

/// What a viewer's bar asks the app for, with the viewer's id.
public enum Viewer3DAction: Sendable, Equatable {
    /// One of the four views of the segmented control (or the Inspect menu's).
    case mode(String, String)
    /// A Lighting menu entry (`environment:<raw>`, `rig:<raw>`, `ground`, `rayTracing`, `whileMoving`, `smooth`,
    /// `depthOfField`, `bloom`, `vignette`).
    case lighting(String, String)
    /// Render ▸ a still or a turntable (`png-2048`, `png-4096`, `exr-2048`, `turntable-1024`, `turntable-2160`), saved
    /// where a save panel says.
    case render(String, String)
    case exportGLB(String)
    case exportUSDZ(String)
    case openUSDZ(String)
    case reveal(String)
}

/// The 3D viewers' models, the app's viewports and the way back to main. Thread-safe.
public final class Viewer3DStore: @unchecked Sendable {
    public static let shared = Viewer3DStore()

    private let lock = NSLock()
    private var panes: [String: Model3DPaneModel] = [:]
    private var maker: (@Sendable (String) -> UIElement)?
    private var frames: [String: SIMD4<Float>] = [:]
    private let frameObservers = ModelObservers()
    private var perform: @MainActor @Sendable (Viewer3DAction) -> Void = { _ in }

    public init() {}

    /// The viewer's model, made the first time it is asked for.
    public func pane(_ id: String) -> Model3DPaneModel {
        self.lock.withLock {
            if let pane = self.panes[id] { return pane }
            let pane = Model3DPaneModel(id: id)
            self.panes[id] = pane
            return pane
        }
    }

    public var paneIDs: [String] { self.lock.withLock { Array(self.panes.keys) } }

    /// Makes a viewer's viewport on the window thread building it (the app's `Render3DViewportHost.makeViewport`).
    public func setViewportMaker(_ make: @escaping @Sendable (String) -> UIElement) {
        self.lock.withLock { self.maker = make }
    }

    /// The viewer's viewport, or a flat placeholder where the app made none (tests: the goldens don't depend on a
    /// GPU's rendering).
    public func makeViewport(_ id: String) -> UIElement {
        let make = self.lock.withLock { self.maker }
        if let make { return make(id) }
        return EmptyElement().frame(maxWidth: .infinity, maxHeight: .infinity).background(.fill)
    }

    // MARK: Frames

    /// Where a control is in the window (x, y, width, height), by its Studio agent anchor's name; nil when it went.
    public func place(_ name: String, _ frame: SIMD4<Float>?) {
        let changed: Bool = self.lock.withLock {
            let was = self.frames[name] != nil
            self.frames[name] = frame
            return was != (frame != nil)
        }
        if changed { self.frameObservers.notify() }
    }

    public func frame(_ name: String) -> SIMD4<Float>? { self.lock.withLock { self.frames[name] } }
    public var frameNames: [String] { self.lock.withLock { Array(self.frames.keys) } }
    /// Told when an anchor comes or goes.
    public var frameChanges: ModelObservers { self.frameObservers }

    // MARK: Actions

    public func setActions(perform: @escaping @MainActor @Sendable (Viewer3DAction) -> Void) {
        self.lock.withLock { self.perform = perform }
    }

    public func request(_ action: Viewer3DAction) {
        let perform = self.lock.withLock { self.perform }
        DispatchQueue.main.async { perform(action) }
    }

    /// A menu's entries as menu items, each asking `action` with its id.
    public static func menuItems(_ entries: [Viewer3DMenuEntry], _ action: @escaping @Sendable (String) -> Void) -> [UIElement] {
        entries.map { e -> UIElement in
            switch e.kind {
            case .header: return MenuSectionHeader(e.title)
            case .separator: return MenuSeparator()
            case .item:
                let id = e.id
                return MenuItem(e.title, checked: e.checked, disabled: !e.enabled) { action(id) }
            }
        }
    }
}

/// The viewer's picture: the app's viewport while the model is on the GPU, a spinner while it loads, else why there
/// is nothing to show.
@Component
public final class Model3DViewportSlot: SingleChildElement {
    @Bindable let pane: Model3DPaneModel
    let store: Viewer3DStore
    @State var slot: [ModelsRowID]

    public init(store: Viewer3DStore = .shared, id: String) {
        self.pane = store.pane(id)
        self.store = store
        self.slot = [ModelsRowID(id)]
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        ZStack {
            if self.pane.live {
                VList(spacing: 0, items: self.slot) { row in self.store.makeViewport(row.id) }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if self.pane.loading {
                AnimatedIcon(.spinner, trigger: .none, loop: true).foregroundColor(.secondaryLabel).iconSize(16)
            }
            if !self.pane.emptyTitle.isEmpty {
                VStack(spacing: 8) {
                    Image(nsImage: Viewer3DIcons.cube).renderingMode(.template).foregroundColor(.tertiaryLabel)
                    Text(self.pane.emptyTitle).font(Theme.current.typography.headline)
                    if !self.pane.emptyMessage.isEmpty {
                        Text(self.pane.emptyMessage)
                            .font(Theme.current.typography.callout)
                            .foregroundColor(.secondaryLabel)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 360)
                    }
                }
                .padding(24)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// A 3D model with its bar: the views, Inspect, the status, Lighting, Render, the exports and Show in Finder (the
/// results pane's, the viewer's and a file preview's, as the SwiftUI `Model3DView` was).
@Component
public final class Model3DPane: SingleChildElement {
    @Bindable let pane: Model3DPaneModel
    let store: Viewer3DStore
    let id: String
    @State var slot: [ModelsRowID]

    public init(store: Viewer3DStore = .shared, id: String) {
        self.pane = store.pane(id)
        self.store = store
        self.id = id
        self.slot = [ModelsRowID(id)]
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(spacing: 0) {
            VList(spacing: 0, items: self.slot) { row in Model3DViewportSlot(store: self.store, id: row.id) }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if self.pane.hasGLB || self.pane.hasUSDZ {
                Divider()
                HStack(spacing: 10) {
                    Picker("", selection: $pane.mode) {
                        Text("Textured").tag("textured")
                        Text("Clay").tag("clay")
                        Text("Wireframe").tag("wireframe")
                        Text("Normals").tag("normals")
                    }
                    .pickerStyle(.segmented)
                    .fixedSize()
                    .help("How the model is drawn")
                    Menu("Inspect", items: self.inspectItems)
                        .help("Material views: base colour, roughness, metallic, AO and a UV checker")
                    Text(self.pane.status)
                        .font(Theme.current.typography.callout)
                        .foregroundColor(.secondaryLabel)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Menu("Lighting", items: self.lightingItems)
                        .help(self.pane.lightingHelp)
                        .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.lightingPlaced)
                    Menu("Render", items: self.renderItems)
                        .help("Save a picture of the model as it is shown, or a 4 second MP4 of it turning around")
                    Menu("Export", items: self.exportItems)
                        .help("Save a copy of the GLB or the USDZ, open the USDZ in Quick Look, or show the file in Finder")
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity)
                .background(.groupedBackground)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    func inspectItems() -> [UIElement] {
        let store = self.store, id = self.id
        return Viewer3DStore.menuItems(self.pane.inspect) { mode in store.request(.mode(id, mode)) }
    }

    func lightingItems() -> [UIElement] {
        let store = self.store, id = self.id
        return Viewer3DStore.menuItems(self.pane.lighting) { entry in store.request(.lighting(id, entry)) }
    }

    func renderItems() -> [UIElement] {
        let store = self.store, id = self.id
        // Off while one renders, or before the model is on the GPU.
        let off = self.pane.busy || !self.pane.live
        return [
            MenuItem("Still · PNG 2048 px…", disabled: off) { store.request(.render(id, "png-2048")) },
            MenuItem("Still · PNG 4096 px…", disabled: off) { store.request(.render(id, "png-4096")) },
            MenuItem("Still · EXR 2048 px (HDR)…", disabled: off) { store.request(.render(id, "exr-2048")) },
            MenuSeparator(),
            MenuItem("Turntable · 1024 px…", disabled: off) { store.request(.render(id, "turntable-1024")) },
            MenuItem("Turntable · 2160 px…", disabled: off) { store.request(.render(id, "turntable-2160")) },
        ]
    }

    func exportItems() -> [UIElement] {
        let store = self.store, id = self.id
        return [
            MenuItem("Export GLB…", disabled: !self.pane.hasGLB) { store.request(.exportGLB(id)) },
            MenuItem("Export USDZ…", disabled: !self.pane.hasUSDZ) { store.request(.exportUSDZ(id)) },
            MenuItem("Open USDZ", disabled: !self.pane.hasUSDZ) { store.request(.openUSDZ(id)) },
            MenuSeparator(),
            MenuItem("Show in Finder", disabled: !self.pane.canReveal) { store.request(.reveal(id)) },
        ]
    }

    func lightingPlaced(_ frame: SIMD4<Float>) { self.store.place("model3d-lighting:" + self.id, frame) }

    public override func onUnmount(_ context: UIContext) { self.store.place("model3d-lighting:" + self.id, nil) }
}

/// The viewer's SF Symbols, as templates the role tints.
public enum Viewer3DIcons {
    nonisolated(unsafe) public static let cube = WelcomeIcons.symbol("cube", size: 28, weight: .light)
}
