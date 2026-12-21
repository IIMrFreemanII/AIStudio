import AppKit
import Foundation
import MetalGraphicsLib
import MGChat
import MGSurfaces
import ReactiveUI

/// A 3D object in the window's centre, drawn by MetalGraphics (docs/metalgraphics-migration-plan.md, phase 5.8): the
/// agent's chat on the left (MGChat's `ChatSurface`, composed here), the viewer with its tools in the middle, the
/// object's panel on the right, what's running under the viewer, and the cost sheet its work waits on.
@Component
public final class Object3DWorkspace: SingleChildElement {
    @Bindable let ws: Object3DWorkspaceModel
    let store: Objects3DStore
    @State var slot: [ModelsRowID] = [ModelsRowID("slot")]

    public init(store: Objects3DStore = .shared) {
        self.ws = store.workspace
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        HStack(spacing: 0) {
            if !self.ws.chatHidden && !self.ws.chatID.isEmpty {
                VStack(spacing: 0) {
                    HStack(spacing: 8) {
                        Image(nsImage: MovieIcons.symbol("cube")).renderingMode(.template).foregroundColor(.secondaryLabel)
                        Text("Agent").font(Theme.current.typography.headline)
                        Spacer()
                    }
                    .padding(.horizontal, 12)
                    .frame(maxWidth: .infinity, minHeight: Object3DMetrics.headerHeight, maxHeight: Object3DMetrics.headerHeight)
                    Divider()
                    // The object's agent chat, a row keyed by the chat's id: another object's chat is built afresh.
                    VList(spacing: 0, items: self.slot) { _ in
                        Object3DRows(store: self.store, list: "chat", spacing: 0) { id in
                            ChatSurface(chat: ChatSurfaceStore.shared.chat(id), compact: true).frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .frame(width: Object3DMetrics.chatWidth)
                .frame(maxHeight: .infinity)
                .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.chatPlaced)
                Divider()
            }
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Button(action: { self.store.request(.toggleChat) }) {
                        Image(nsImage: MovieIcons.symbol("sidebar.left")).renderingMode(.template).foregroundColor(.secondaryLabel)
                            .frame(width: 16, height: 16)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(self.ws.chatHidden ? "Show the agent" : "Hide the agent")
                    .help(self.ws.chatHidden ? "Show the agent" : "Hide the agent")
                    if self.ws.renaming {
                        TextField("", text: $ws.draftName, prompt: "Name")
                            .accessibilityLabel("Name")
                            .onSubmit { self.store.request(.rename) }
                            .frame(maxWidth: 260)
                    } else {
                        Button(self.ws.name) { self.startRename() }
                            .buttonStyle(.plain)
                            .help("Click to rename")
                    }
                    Spacer()
                    Menu(self.ws.askOverTitle, items: self.askOverItems)
                        .help("Jobs estimated under this run without a cost card; dearer ones still ask")
                        .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.askOverPlaced)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity)
                Divider()
                VList(spacing: 0, items: self.slot) { _ in Object3DViewerPane(store: self.store) }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                if self.ws.jobShown {
                    Divider()
                    HStack(spacing: 10) {
                        AnimatedIcon(.spinner, trigger: .none, loop: true).foregroundColor(.accent).iconSize(14)
                        Text(self.ws.jobTitle).font(Theme.current.typography.headline)
                        Text(self.ws.jobDetail).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel).lineLimit(1)
                        Spacer()
                        Button("Stop") { self.store.request(.stopJob) }
                            .buttonStyle(.bordered)
                            .help("Stop the job")
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity)
                    .background(.accent.withAlpha(0.08))
                    .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.jobPlaced)
                }
                if !self.ws.error.isEmpty {
                    Divider()
                    HStack(alignment: .top, spacing: 8) {
                        Image(nsImage: MovieIcons.symbol("exclamationmark.triangle.fill")).renderingMode(.template)
                            .foregroundColor(.warning)
                        Text(self.ws.error).font(Theme.current.typography.callout)
                        Spacer()
                        Button(action: { self.store.request(.dismissError) }) {
                            Image(icon: .xmark).frame(width: 14, height: 14)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Dismiss")
                        .help("Dismiss")
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity)
                    .background(.warning.withAlpha(0.12))
                    .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.errorPlaced)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            VList(spacing: 0, items: self.slot) { _ in Object3DSidePanel(store: self.store) }
                .frame(width: Object3DMetrics.panelWidth)
                .frame(maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.contentBackground)
        .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.placed)
        .sheet(isPresented: $ws.gateShown) { CostGatePanel(store: self.store.gate) }
    }

    func startRename() {
        self.ws.draftName = self.ws.name
        self.ws.renaming = true
    }

    func askOverItems() -> [UIElement] {
        let store = self.store
        return self.ws.askOverChoices.map { c in
            let id = c.id
            return MenuItem(c.title, checked: c.checked) { store.request(.askOver(id)) }
        }
    }

    func placed(_ frame: SIMD4<Float>) { self.store.place("object3d-view", frame) }
    func chatPlaced(_ frame: SIMD4<Float>) { self.store.place("object3d-chat", frame) }
    func askOverPlaced(_ frame: SIMD4<Float>) { self.store.place("object3d-ask-over", frame) }
    func jobPlaced(_ frame: SIMD4<Float>) { self.store.place("object3d-job", frame) }
    func errorPlaced(_ frame: SIMD4<Float>) { self.store.place("object3d-error", frame) }

    public override func onUnmount(_ context: UIContext) {
        for name in ["object3d-view", "object3d-chat", "object3d-ask-over", "object3d-job", "object3d-error"] { self.store.place(name, nil) }
    }
}

/// A picture tile: the picture (a placeholder while it loads), the accent ring and a check when chosen; a click and a
/// menu of its own. Its anchor is `name`.
@Component
public final class Object3DTile: SingleChildElement {
    @Bindable let item: Object3DTileItem
    let store: Objects3DStore
    let size: Float
    let anchor: String
    let tap: Objects3DAction?
    let menu: () -> [UIElement]

    public init(store: Objects3DStore, item: Object3DTileItem, size: Float, anchor: String, tap: Objects3DAction?,
                menu: @escaping () -> [UIElement]) {
        self.item = item
        self.store = store
        self.size = size
        self.anchor = anchor
        self.tap = tap
        self.menu = menu
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(spacing: 3) {
            ZStack(alignment: .topTrailing) {
                if self.item.hasImage {
                    Image(nsImage: self.item.image).resizable().scaledToFill()
                        .frame(width: self.size, height: self.size)
                        .clipShape(.rect(cornerRadius: Theme.current.radii.md))
                } else {
                    EmptyElement().frame(width: self.size, height: self.size)
                        .background(.fill, in: .rect(cornerRadius: Theme.current.radii.md))
                }
                if self.item.chosen {
                    Image(nsImage: MovieIcons.symbol("checkmark.circle.fill", size: 12)).renderingMode(.template)
                        .foregroundColor(.accent)
                        .padding(3)
                }
            }
            .border(self.item.chosen ? .accent : .border, width: self.item.chosen ? 2 : 0.5, in: .rect(cornerRadius: Theme.current.radii.md))
            .onTapGesture(perform: self.tapped)
            .contextMenu(self.menu)
            .help(self.item.help)
            if !self.item.title.isEmpty {
                Text(self.item.title).font(Theme.current.typography.footnote)
                    .foregroundColor(self.item.chosen ? .accent : .secondaryLabel)
                    .lineLimit(1)
            }
            if !self.item.detail.isEmpty {
                Text(self.item.detail).font(Theme.current.typography.footnote).foregroundColor(.tertiaryLabel).lineLimit(1)
            }
        }
        .frame(width: self.size)
        .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.placed)
    }

    func tapped() { if let tap { self.store.request(tap) } }

    func placed(_ frame: SIMD4<Float>) { self.store.place(self.anchor, frame) }

    public override func onUnmount(_ context: UIContext) { self.store.place(self.anchor, nil) }
}
