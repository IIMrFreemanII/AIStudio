import AppKit
import Foundation
import MetalGraphicsLib
import ReactiveUI

/// The main window's content under its title bar, as one MetalGraphics tree (docs/metalgraphics-migration-plan.md,
/// phase 4.7): the rail, the sidebar's panel, the canvas over the results (or what is in front instead: the welcome
/// page, a chat, a movie, a 3D object), the Graph Helper and the inspector, in columns whose widths drag. The modules
/// above this one put their panels, centres and sheets in it through the store (`setPanel`, `setCentre`, `setSheet`).

/// The window's layout and what its columns show. Widths are points.
@Model
public final class MainWindowModel {
    public var sidebarOpen: Bool = true
    /// `MainPanel`'s raw value.
    public var panel: String = "workflows"
    public var sidebarWidth: Float = 270
    /// The workflow is in front: the canvas over the results; else the centre's native view.
    public var workflowInFront: Bool = true
    /// The welcome page is in front: drawn by the tree.
    public var welcomeInFront: Bool = false
    /// A surface from a module above this one is in front, drawn by the tree (`MainWindowStore.setCentre`): its id
    /// ("movie", "object3d"), or "" for the centre's native view.
    public var centre: String = ""
    public var helperShown: Bool = false
    public var helperWidth: Float = 380
    /// A chat is in front, drawn by the tree (MGChat's `ChatSlotView`, registered as the "chat-centre" panel) rather
    /// than the centre's native view; the helper's column is a chat the tree draws ("chat-helper"); the chats' media
    /// viewer is up ("chat-viewer"), over everything.
    public var chatInFront: Bool = false
    public var helperChat: Bool = false
    public var chatViewerShown: Bool = false
    public var inspectorShown: Bool = true
    public var inspectorWidth: Float = 330
    public var resultsShown: Bool = true
    /// The results have something to show: a pane whose height drags; else its title bar alone.
    public var resultsExpanded: Bool = false
    public var resultsHeight: Float = 280
    /// "Sampler · step 3 of 8 · +2 queued" while a job runs; empty hides the pill.
    public var runStatus: String = ""
    public var error: String = ""
    /// A file is dragged over the window.
    public var dropTargeted: Bool = false
    /// The rail's and the open sidebar's frames in the window (x, y, width, height): what the Studio agent points at.
    public var railFrame: SIMD4<Float> = .zero
    public var sidebarFrame: SIMD4<Float> = .zero
    /// The toolbar's: the window's title and subtitle ("Edited", a movie's stage), the Studio agent at work, the
    /// memory gauge and its menu, the run target, Generate's title, and the frames the Studio agent points at.
    public var title: String = "AIStudio"
    public var subtitle: String = ""
    public var studioWorking: Bool = false
    public var memoryFraction: Float = 0
    public var memoryText: String = ""
    public var memoryHelp: String = ""
    public var loadedModels: [MainLoadedModel] = []
    public var memoryBudget: String = ""
    public var running: Bool = false
    public var generateTitle: String = "Generate"
    public var runTarget: String = "This Mac"
    public var runTargets: [MainRunTarget] = []
    public var studioFrame: SIMD4<Float> = .zero
    public var generateFrame: SIMD4<Float> = .zero
    public var resultsButtonFrame: SIMD4<Float> = .zero
    /// A sheet from a module above this one (`MainWindowStore.setSheet`): its id, and whether it is up. The language
    /// models' Add a Model and settings sheets.
    public var appSheet: String = ""
    public var appSheetShown: Bool = false
    /// The alert model code asked (`AlertPresenting`, through the app's `WindowAlerts`): up as an alert or as a
    /// confirmation (always stacked, Cancel added), its title, message and buttons by place. `alertID` names the one
    /// up, so an answer to one gone is dropped; the next in the app's queue shows once it has closed.
    public var alertShown: Bool = false
    public var confirmShown: Bool = false
    public var alertID: Int = 0
    public var alertTitle: String = ""
    public var alertMessage: String = ""
    public var alertButtons: [WindowAlertButton] = []

    public init() {}
}

/// One button of the window's alert: its place in the alert's actions, its label and role.
public struct WindowAlertButton: Equatable, Sendable, Identifiable {
    public enum Role: String, Sendable { case plain = "", cancel, destructive }
    public var id: Int
    public var label: String
    public var role: Role

    public init(id: Int, label: String, role: Role = .plain) {
        self.id = id
        self.label = label
        self.role = role
    }
}

/// The rail's panels, in its order (Home first, apart).
public enum MainPanel: String, CaseIterable, Sendable {
    case workflows, movies, objects, chats, presets, assets, queue, nodes, servers
    case metalGraphics = "metalgraphics"

    public var title: String {
        switch self {
        case .workflows: "Workflows"
        case .movies: "Movies"
        case .objects: "3D Objects"
        case .chats: "Sessions"
        case .presets: "Presets"
        case .assets: "Assets"
        case .queue: "Queue"
        case .nodes: "Node Library"
        case .servers: "Servers"
        case .metalGraphics: "MetalGraphics Preview"
        }
    }

    public var symbol: String {
        switch self {
        case .workflows: "folder"
        case .movies: "film.stack"
        case .objects: "cube"
        case .chats: "bubble.left.and.bubble.right"
        case .presets: "square.grid.2x2"
        case .assets: "photo.stack"
        case .queue: "list.bullet.rectangle"
        case .nodes: "point.3.connected.trianglepath.dotted"
        case .servers: "server.rack"
        case .metalGraphics: "sparkles.rectangle.stack"
        }
    }
}

/// A model in memory, in the gauge's menu: Unload frees it, unless a run holds it.
public struct MainLoadedModel: Equatable, Sendable {
    public var key: String
    public var title: String
    public var pinned: Bool
    public init(key: String, title: String, pinned: Bool) {
        self.key = key
        self.title = title
        self.pinned = pinned
    }
}

/// Where the tab's graphs can run: this Mac or a Mac server.
public struct MainRunTarget: Equatable, Sendable {
    public var id: String
    public var name: String
    public var checked: Bool
    public init(id: String, name: String, checked: Bool) {
        self.id = id
        self.name = name
        self.checked = checked
    }
}

/// The toolbar's icons, SF Symbols as templates.
public enum MainIcons {
    nonisolated(unsafe) public static let sidebarLeft = RailItem.symbol("sidebar.left")
    nonisolated(unsafe) public static let studio = RailItem.symbol("sparkles")
    nonisolated(unsafe) public static let stop = RailItem.symbol("stop.fill")
    nonisolated(unsafe) public static let plot = RailItem.symbol("square.grid.3x3")
    nonisolated(unsafe) public static let results = RailItem.symbol("rectangle.bottomhalf.inset.filled")
    nonisolated(unsafe) public static let helper = RailItem.symbol("wand.and.sparkles")
    nonisolated(unsafe) public static let inspector = RailItem.symbol("sidebar.right")
}

/// One icon on the rail: Home, or a panel.
@Model
public final class RailItem: Identifiable {
    public let id: String
    public var title: String = ""
    public var image: NSImage = NSImage()
    public var selected: Bool = false
    /// The queue's count.
    public var badge: Int = 0
    /// Its frame in the window (x, y, width, height).
    public var frame: SIMD4<Float> = .zero

    public init(id: String) { self.id = id }

    /// An SF Symbol as the rail draws it: 13.5 pt medium, a template the role tints.
    public static func symbol(_ name: String) -> NSImage {
        let config = NSImage.SymbolConfiguration(pointSize: 13.5, weight: .medium)
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config) ?? NSImage()
        image.isTemplate = true
        return image
    }
}

public enum MainWindowAction: Sendable, Equatable {
    /// A rail icon: Home, or a panel (the open one closes the sidebar).
    case rail(String)
    /// The run pill: the running workflow to the front.
    case showRunning
    case dismissError
    /// Files dropped on the window.
    case open([URL])
    /// The toolbar's buttons and menus.
    case toggleSidebar
    case studio
    case cancelRun
    case plot
    case generate
    case toggleResults
    case toggleHelper
    case toggleInspector
    case runOn(String)
    case manageServers
    case unload(String)
    /// A button of the window's alert (`MainWindowModel.alertID`, the button's place).
    case answerAlert(id: Int, button: Int)
}

/// The window's model, its rail, the SwiftUI it hosts and the way back to main. Thread-safe.
public final class MainWindowStore: @unchecked Sendable {
    public static let shared = MainWindowStore()

    public let model = MainWindowModel()
    private let lock = NSLock()
    private var railIDs: [String] = []
    private var railItems: [String: RailItem] = [:]
    private let observers = ModelObservers()
    private var perform: @MainActor @Sendable (MainWindowAction) -> Void = { _ in }
    /// Sidebar panels drawn by modules above this one (the chats' and the studios'), made by the app: a panel's
    /// rail id to its content.
    private var panelMakers: [String: @Sendable () -> UIElement] = [:]
    /// Sheets drawn by modules above this one, by id (`MainWindowModel.appSheet`).
    private var sheetMakers: [String: @Sendable () -> UIElement] = [:]
    /// What modules above this one draw in the centre, by id (`MainWindowModel.centre`): the movie's workspace.
    private var centreMakers: [String: @Sendable () -> UIElement] = [:]

    public init() {}

    /// Registers a sidebar panel from a module above this one (MGChat's Sessions, MGStudios' panels).
    public func setPanel(_ id: String, _ make: @escaping @Sendable () -> UIElement) {
        self.lock.withLock { self.panelMakers[id] = make }
    }

    /// The registered panel's content, or nothing.
    public func makePanel(_ id: String) -> UIElement {
        let make = self.lock.withLock { self.panelMakers[id] }
        return make?() ?? EmptyElement()
    }

    /// Registers a centre surface from a module above this one (MGStudios' movie workspace), shown while
    /// `MainWindowModel.centre` names it.
    public func setCentre(_ id: String, _ make: @escaping @Sendable () -> UIElement) {
        self.lock.withLock { self.centreMakers[id] = make }
    }

    /// The registered centre surface's content, or nothing.
    public func makeCentre(_ id: String) -> UIElement {
        let make = self.lock.withLock { self.centreMakers[id] }
        return make?() ?? EmptyElement()
    }

    /// Registers a sheet from a module above this one, shown while `appSheet` names it and `appSheetShown` is set.
    public func setSheet(_ id: String, _ make: @escaping @Sendable () -> UIElement) {
        self.lock.withLock { self.sheetMakers[id] = make }
    }

    /// The registered sheet's content, or nothing.
    public func makeSheet(_ id: String) -> UIElement {
        let make = self.lock.withLock { self.sheetMakers[id] }
        return make?() ?? EmptyElement()
    }

    /// Sheets presented by the window's tree from modules above this one (MGStudios' character sheets), each a
    /// component in a one-point corner of the window, in the order added. Added on main before the tree is built.
    private var sheetHostMakers: [(String, @Sendable () -> UIElement)] = []

    public func addSheetHost(_ id: String, _ make: @escaping @Sendable () -> UIElement) {
        self.lock.withLock {
            self.sheetHostMakers.removeAll { $0.0 == id }
            self.sheetHostMakers.append((id, make))
        }
    }

    public var sheetHosts: [ModelsRowID] { self.lock.withLock { self.sheetHostMakers.map { ModelsRowID($0.0) } } }

    public func makeSheetHost(_ id: String) -> UIElement {
        let make = self.lock.withLock { self.sheetHostMakers.first { $0.0 == id }?.1 }
        return make?() ?? EmptyElement()
    }

    public var changes: ModelObservers { self.observers }
    public var railRows: [ModelsRowID] { self.lock.withLock { self.railIDs.map(ModelsRowID.init) } }
    public func railItem(_ id: String) -> RailItem? { self.lock.withLock { self.railItems[id] } }

    public func setRail(_ new: [RailItem]) {
        let ids = new.map(\.id)
        let changed: Bool = self.lock.withLock {
            for item in new where self.railItems[item.id] == nil { self.railItems[item.id] = item }
            let changed = self.railIDs != ids
            self.railIDs = ids
            return changed
        }
        if changed { self.observers.notify() }
    }

    public func setActions(perform: @escaping @MainActor @Sendable (MainWindowAction) -> Void) {
        self.lock.withLock { self.perform = perform }
    }

    public func request(_ action: MainWindowAction) {
        let perform = self.lock.withLock { self.perform }
        DispatchQueue.main.async { perform(action) }
    }
}

/// The window under its title bar.
@Component
public final class MainWindow: SingleChildElement {
    @Bindable let model: MainWindowModel
    let store: MainWindowStore
    /// The cost gates: sheets on the window, whatever is in front.
    @Bindable let gate: CostGateModel
    /// The full-window viewer, over everything.
    @Bindable let viewer: ViewerModel
    /// Add from Link and Add LoRA File, from the inspector's LoRA and cloud model rows.
    @Bindable let libraryAdd: LibraryAddModel
    /// Open, Save As and the asset pickers: the in-app file picker.
    @Bindable let picker: FilePickerModel
    /// A one-row list: where a component of the app's goes in a body.
    @State var slot: [ModelsRowID] = [ModelsRowID("slot")]
    /// The sheets of the modules above this one (`MainWindowStore.addSheetHost`).
    @State var sheetHosts: [ModelsRowID] = []
    /// The width or height a handle's drag started from.
    private var dragBase: Float = -1

    public init(store: MainWindowStore = .shared) {
        self.model = store.model
        self.store = store
        self.gate = SheetsStore.shared.gate
        self.viewer = ResultsStore.shared.viewer
        self.libraryAdd = LibraryAddStore.shared.model
        self.picker = FilePickerStore.shared.model
        self.sheetHosts = store.sheetHosts
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        ZStack(alignment: .topLeading) {
            VStack(spacing: 0) {
            WindowToolbar {
                HStack(spacing: 6) {
                    Button(action: { self.store.request(.toggleSidebar) }) {
                        Image(nsImage: MainIcons.sidebarLeft).renderingMode(.template).foregroundColor(.secondaryLabel)
                            .frame(width: 26, height: 26)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Sidebar")
                    .help(self.model.sidebarOpen ? "Hide the sidebar (⌃⌘S)" : "Show the sidebar (⌃⌘S)")
                    Button(action: { self.store.request(.studio) }) {
                        Image(nsImage: MainIcons.studio).renderingMode(.template)
                            .foregroundColor(self.model.studioWorking ? .accent : .secondaryLabel)
                            .frame(width: 26, height: 26)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Studio Agent")
                    .help("Studio Agent: a chat that uses AIStudio for you while you watch (⌥⌘A)")
                    .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.studioPlaced)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(self.model.title).font(Theme.current.typography.headline).lineLimit(1)
                        if !self.model.subtitle.isEmpty {
                            Text(self.model.subtitle).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel).lineLimit(1)
                        }
                    }
                    .padding(.leading, 6)
                    Spacer()
                    if self.model.workflowInFront {
                        ProgressView(value: self.model.memoryFraction, total: 1).frame(width: 70)
                        Menu(self.model.memoryText, items: self.memoryEntries).help(self.model.memoryHelp)
                        if self.model.running {
                            Button(action: { self.store.request(.cancelRun) }) {
                                Image(nsImage: MainIcons.stop).renderingMode(.template).foregroundColor(.destructive)
                                    .frame(width: 26, height: 26)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Cancel")
                            .help("Cancel the running job (⌘.)")
                        }
                        Button(action: { self.store.request(.plot) }) {
                            Image(nsImage: MainIcons.plot).renderingMode(.template).foregroundColor(.secondaryLabel)
                                .frame(width: 26, height: 26)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("XY Plot")
                        .help("XY Plot: queue a grid of results varying one or two inputs")
                        Menu(self.model.runTarget, items: self.runEntries).help("Where this tab's graphs run")
                        Button(self.model.generateTitle) { self.store.request(.generate) }
                            .buttonStyle(.borderedProminent)
                            .help("Queue the current workflow (⌘↩)")
                            .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.generatePlaced)
                        Button(action: { self.store.request(.toggleResults) }) {
                            Image(nsImage: MainIcons.results).renderingMode(.template).foregroundColor(.secondaryLabel)
                                .frame(width: 26, height: 26)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Results")
                        .help("Show or hide the results pane (⌥⌘R)")
                        .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.resultsPlaced)
                        Button(action: { self.store.request(.toggleHelper) }) {
                            Image(nsImage: MainIcons.helper).renderingMode(.template)
                                .foregroundColor(self.model.helperShown ? .accent : .secondaryLabel)
                                .frame(width: 26, height: 26)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Graph Helper")
                        .help("Graph Helper: a model that builds, changes, runs and fixes this workflow (⇧⌘H)")
                        Button(action: { self.store.request(.toggleInspector) }) {
                            Image(nsImage: MainIcons.inspector).renderingMode(.template).foregroundColor(.secondaryLabel)
                                .frame(width: 26, height: 26)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Inspector")
                        .help("Show or hide the inspector")
                    }
                }
            }
            HStack(spacing: 0) {
                VStack(spacing: 2) {
                    VList(spacing: 2, items: self.slot) { _ in MainRail(store: self.store) }
                    Spacer()
                }
                .padding(.vertical, 8)
                .frame(width: 44)
                .frame(maxHeight: .infinity)
                .background(.sidebarTint)
                .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.railPlaced)
                Divider()
                if self.model.sidebarOpen {
                    ZStack(alignment: .topLeading) {
                        if self.model.panel == "workflows" {
                            VList(spacing: 0, items: self.slot) { _ in WorkflowsPanel(store: .shared) }
                        }
                        if self.model.panel == "presets" {
                            VList(spacing: 0, items: self.slot) { _ in PresetsPanel(store: .shared) }
                        }
                        if self.model.panel == "assets" {
                            VList(spacing: 0, items: self.slot) { _ in AssetsPanel(store: .shared) }
                        }
                        if self.model.panel == "queue" {
                            VList(spacing: 0, items: self.slot) { _ in QueuePanel(store: .shared) }
                        }
                        if self.model.panel == "nodes" {
                            VList(spacing: 0, items: self.slot) { _ in NodeLibraryPanel(store: .shared) }
                        }
                        if self.model.panel == "movies" {
                            VList(spacing: 0, items: self.slot) { _ in self.store.makePanel("movies") }
                        }
                        if self.model.panel == "chats" {
                            VList(spacing: 0, items: self.slot) { _ in self.store.makePanel("chats") }
                        }
                        if self.model.panel == "servers" {
                            VList(spacing: 0, items: self.slot) { _ in self.store.makePanel("servers") }
                        }
                        if self.model.panel == "metalgraphics" {
                            VList(spacing: 0, items: self.slot) { _ in PreviewPanel(store: .shared) }
                        }
                        if self.model.panel == "objects" {
                            VList(spacing: 0, items: self.slot) { _ in self.store.makePanel("objects") }
                        }
                    }
                    .frame(width: self.model.sidebarWidth)
                    .frame(maxHeight: .infinity)
                    .background(.sidebarTint)
                    .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.sidebarPlaced)
                    EmptyElement()
                        .frame(width: 5)
                        .frame(maxHeight: .infinity)
                        .contentShape(.rect)
                        .pointerStyle(.columnResize)
                        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
                            .onChanged(self.dragSidebar)
                            .onEnded(self.endDrag))
                        .help("Drag to change the sidebar's width")
                }
                Divider()
                if self.model.workflowInFront {
                    VStack(spacing: 0) {
                        ZStack(alignment: .top) {
                            VList(spacing: 0, items: self.slot) { _ in GraphCanvas(store: .shared) }
                            if !self.model.runStatus.isEmpty {
                                Button(action: { self.store.request(.showRunning) }) {
                                    HStack(spacing: 10) {
                                        AnimatedIcon(.spinner, trigger: .none, loop: true).foregroundColor(.accent).iconSize(14)
                                        Text(self.model.runStatus).font(Theme.current.typography.callout)
                                    }
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 8)
                                    .glass(.floatingPanel, in: .capsule)
                                }
                                .buttonStyle(.plain)
                                .padding(.top, 12)
                                .help("The running job: click to show its workflow")
                            }
                            if !self.model.error.isEmpty {
                                VStack(spacing: 0) {
                                    Spacer()
                                    HStack(alignment: .top, spacing: 8) {
                                        Text(self.model.error).font(Theme.current.typography.callout).lineLimit(4)
                                        Spacer()
                                        Button(action: { self.store.request(.dismissError) }) {
                                            Image(icon: .xmark).frame(width: 18, height: 18)
                                        }
                                        .buttonStyle(.borderless)
                                        .help("Dismiss the error")
                                    }
                                    .padding(10)
                                    .glass(.floatingPanel, in: .rect(cornerRadius: 10))
                                    .frame(maxWidth: 640)
                                    .padding(12)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        if self.model.resultsShown {
                            if self.model.resultsExpanded {
                                EmptyElement()
                                    .frame(height: 5)
                                    .frame(maxWidth: .infinity)
                                    .contentShape(.rect)
                                    .pointerStyle(.rowResize)
                                    .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
                                        .onChanged(self.dragResults)
                                        .onEnded(self.endDrag))
                                    .help("Drag to change the results pane's height")
                            }
                            VList(spacing: 0, items: self.slot) { _ in ResultsPanel(store: .shared) }
                                .frame(height: self.model.resultsExpanded ? self.model.resultsHeight : 32)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.contentBackground)
                } else if self.model.welcomeInFront {
                    VList(spacing: 0, items: self.slot) { _ in WelcomePage(store: .shared) }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if self.model.centre == "movie" {
                    // Built when a surface comes to the front, kept while it stays (another movie in front is the
                    // same workspace, mirrored again); it hides its own native views under the viewer. Each centre id
                    // has an arm of its own, so going straight from one to another builds the other.
                    VList(spacing: 0, items: self.slot) { _ in self.store.makeCentre("movie") }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if self.model.centre == "object3d" {
                    VList(spacing: 0, items: self.slot) { _ in self.store.makeCentre("object3d") }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if self.model.chatInFront {
                    VList(spacing: 0, items: self.slot) { _ in self.store.makePanel("chat-centre") }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    EmptyElement().frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                if self.model.helperShown {
                    Divider()
                    EmptyElement()
                        .frame(width: 5)
                        .frame(maxHeight: .infinity)
                        .contentShape(.rect)
                        .pointerStyle(.columnResize)
                        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
                            .onChanged(self.dragHelper)
                            .onEnded(self.endDrag))
                        .help("Drag to change the Graph Helper's width")
                    // The tab's Graph Helper or prompt dock, a chat the tree draws (MGChat's `ChatHelperColumn`); empty
                    // for the moment the helper is being made.
                    if self.model.helperChat {
                        VList(spacing: 0, items: self.slot) { _ in self.store.makePanel("chat-helper") }
                            .frame(width: self.model.helperWidth)
                            .frame(maxHeight: .infinity)
                    } else {
                        EmptyElement().frame(width: self.model.helperWidth).frame(maxHeight: .infinity)
                    }
                }
                if self.model.inspectorShown {
                    Divider()
                    EmptyElement()
                        .frame(width: 5)
                        .frame(maxHeight: .infinity)
                        .contentShape(.rect)
                        .pointerStyle(.columnResize)
                        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
                            .onChanged(self.dragInspector)
                            .onEnded(self.endDrag))
                        .help("Drag to change the inspector's width")
                    VList(spacing: 0, items: self.slot) { _ in InspectorPanel(store: .shared) }
                        .frame(width: self.model.inspectorWidth)
                        .frame(maxHeight: .infinity)
                        .background(.groupedBackground)
                }
            }
            }
            // The preset gallery and Save as Preset: sheets this tree presents.
            VList(spacing: 0, items: self.slot) { _ in PresetSheets(store: .shared) }.frame(width: 1, height: 1)
            VList(spacing: 0, items: self.sheetHosts) { row in self.store.makeSheetHost(row.id) }.frame(width: 1, height: 1)
            if self.viewer.shown {
                VList(spacing: 0, items: self.slot) { _ in ViewerPanel(store: .shared) }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if self.model.chatViewerShown {
                VList(spacing: 0, items: self.slot) { _ in self.store.makePanel("chat-viewer") }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if self.model.dropTargeted {
                EmptyElement()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .border(.accent, width: 3, in: .rect(cornerRadius: 12))
                    .padding(8)
                    .allowsHitTesting(false)
            }
        }
        .dropDestination(for: ExternalItem.self, action: self.dropped, isTargeted: self.targeted)
        .sheet(isPresented: $gate.shown) { CostGatePanel(store: .shared) }
        .sheet(isPresented: $libraryAdd.mainShown) { LibraryAddPanel(store: .shared) }
        .sheet(isPresented: $model.appSheetShown) { self.store.makeSheet(self.model.appSheet) }
        .sheet(isPresented: $picker.shown) { FilePickerPanel(store: .shared) }
        // Model code's alerts (the app's `WindowAlerts`): a sheet of their own, queued by AppKit behind a sheet that
        // is up.
        .alert(self.model.alertTitle, isPresented: $model.alertShown) {
            MainWindow.alertButtons(self.store, self.model)
        } message: {
            MainWindow.alertMessage(self.model)
        }
        .confirmationDialog(self.model.alertTitle, isPresented: $model.confirmShown) {
            MainWindow.alertButtons(self.store, self.model)
        } message: {
            MainWindow.alertMessage(self.model)
        }
        .presentationWindow(.attached)
    }

    /// The window's alert's buttons, by their place in the alert's actions; each asks main to run its action.
    static func alertButtons(_ store: MainWindowStore, _ model: MainWindowModel) -> [UIElement] {
        let id = model.alertID
        return model.alertButtons.map { b in
            Button(b.label, role: b.role == .destructive ? .destructive : b.role == .cancel ? .cancel : nil) {
                store.request(.answerAlert(id: id, button: b.id))
            }
        }
    }

    static func alertMessage(_ model: MainWindowModel) -> [UIElement] {
        model.alertMessage.isEmpty ? [] : [Text(model.alertMessage)]
    }

    private func drag(_ value: DragGesture.Value, _ current: Float, _ delta: Float) -> Float {
        if self.dragBase < 0 { self.dragBase = current }
        return self.dragBase + delta
    }

    func dragSidebar(_ value: DragGesture.Value) {
        self.model.sidebarWidth = min(max(self.drag(value, self.model.sidebarWidth, value.translation.x), 240), 420)
    }

    func dragHelper(_ value: DragGesture.Value) {
        self.model.helperWidth = min(max(self.drag(value, self.model.helperWidth, -value.translation.x), 320), 600)
    }

    func dragInspector(_ value: DragGesture.Value) {
        self.model.inspectorWidth = min(max(self.drag(value, self.model.inspectorWidth, -value.translation.x), 280), 460)
    }

    func dragResults(_ value: DragGesture.Value) {
        self.model.resultsHeight = min(max(self.drag(value, self.model.resultsHeight, -value.translation.y), 150), 900)
    }

    func endDrag(_ value: DragGesture.Value) { self.dragBase = -1 }

    func studioPlaced(_ frame: SIMD4<Float>) { self.model.studioFrame = frame }
    func generatePlaced(_ frame: SIMD4<Float>) { self.model.generateFrame = frame }
    func resultsPlaced(_ frame: SIMD4<Float>) { self.model.resultsButtonFrame = frame }

    /// The gauge's menu: the models in memory, each with Unload, and the budget.
    func memoryEntries() -> [UIElement] {
        var out: [UIElement] = [MenuSectionHeader("Loaded Models")]
        let models = self.model.loadedModels
        if models.isEmpty { out.append(MenuItem("None: models load on first use", disabled: true)) }
        for m in models {
            let key = m.key
            out.append(MenuItem("Unload " + m.title + (m.pinned ? " (in use)" : ""), disabled: m.pinned) { [store] in
                store.request(.unload(key))
            })
        }
        out.append(MenuSeparator())
        out.append(MenuItem(self.model.memoryBudget, disabled: true))
        return out
    }

    /// The run target's menu: this Mac and the Mac servers, then Manage Servers….
    func runEntries() -> [UIElement] {
        var out: [UIElement] = [MenuSectionHeader("Run On")]
        for t in self.model.runTargets {
            let id = t.id
            out.append(MenuItem(t.name, checked: t.checked) { [store] in store.request(.runOn(id)) })
        }
        out.append(MenuSeparator())
        out.append(MenuItem("Manage Servers…") { [store] in store.request(.manageServers) })
        return out
    }

    func railPlaced(_ frame: SIMD4<Float>) { self.model.railFrame = frame }
    func sidebarPlaced(_ frame: SIMD4<Float>) { self.model.sidebarFrame = frame }

    func dropped(_ items: [ExternalItem], _ point: SIMD2<Float>) -> Bool {
        let urls = items.compactMap { item -> URL? in if case .file(let url) = item { return url }; return nil }
        guard !urls.isEmpty else { return false }
        self.store.request(.open(urls))
        return true
    }

    func targeted(_ on: Bool) { self.model.dropTargeted = on }
}

/// The rail's icons, refreshed from the store by hand.
@Component
public final class MainRail: SingleChildElement {
    let store: MainWindowStore
    @State var rows: [ModelsRowID] = []

    public init(store: MainWindowStore) {
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VList(spacing: 2, items: self.rows) { row in
            RailButton(item: self.store.railItem(row.id) ?? RailItem(id: row.id), store: self.store)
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
        let rows = self.store.railRows
        if rows != self.rows { self.rows = rows }
    }
}

/// One icon on the rail: 30 pt, the shown one in the accent with a bar on the edge facing the panel, the queue's
/// count as a badge.
@Component
public final class RailButton: SingleChildElement {
    @Bindable let item: RailItem
    let store: MainWindowStore

    public init(item: RailItem, store: MainWindowStore) {
        self.item = item
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        Button(action: { self.store.request(.rail(self.item.id)) }) {
            ZStack(alignment: .trailing) {
            ZStack(alignment: .topTrailing) {
                Image(nsImage: self.item.image)
                    .renderingMode(.template)
                    .foregroundColor(self.item.selected ? .accent : .secondaryLabel)
                    .frame(width: 30, height: 30)
                if self.item.badge > 0 {
                    Text("\(self.item.badge)")
                        .font(Theme.current.typography.footnote)
                        .foregroundColor(.accentForeground)
                        .padding(.horizontal, 3.5)
                        .background(.warning, in: .capsule)
                }
            }
            .frame(width: 44, height: 34)
            if self.item.selected {
                EmptyElement().frame(width: 2, height: 18).background(.accent, in: .capsule)
            }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(self.item.title)
        .help(self.item.title)
        .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.placed)
    }

    func placed(_ frame: SIMD4<Float>) { self.item.frame = frame }
}
