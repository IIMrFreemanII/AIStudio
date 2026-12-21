import AppKit
import Foundation
import MetalGraphicsLib
import MGSurfaces
import ReactiveUI

/// The 3D object's panel, right of the viewer: what it is (the brief and what it has cost), the reference pictures,
/// the concepts (with Make 3D… and Redo Texture…), the side views (with Multi-view and Make Views…), the versions, the
/// shown version's properties, and its pins.
@Component
public final class Object3DSidePanel: SingleChildElement {
    @Bindable let ws: Object3DWorkspaceModel
    let store: Objects3DStore
    @State var slot: [ModelsRowID] = [ModelsRowID("slot")]

    public init(store: Objects3DStore = .shared) {
        self.ws = store.workspace
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                // About
                VStack(alignment: .leading, spacing: 8) {
                    Text("ABOUT").font(Theme.current.typography.footnote).foregroundColor(.tertiaryLabel)
                    TextEditor(text: $ws.brief).lineWrapping(.soft)
                        .label("What is it? e.g. a weathered wooden treasure chest, game prop")
                        .frame(height: 70)
                    if !self.ws.spent.isEmpty {
                        Text(self.ws.spent).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
                    }
                }
                // References
                VStack(alignment: .leading, spacing: 8) {
                    Text("REFERENCES").font(Theme.current.typography.footnote).foregroundColor(.tertiaryLabel)
                    if self.ws.referencesEmpty {
                        Text("Pictures for the look: photos, drawings, past generations.")
                            .font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
                    }
                    VList(alignment: .leading, spacing: 0, items: self.slot) { _ in
                        Object3DRows(store: self.store, list: "references") { id in Object3DSidePanel.tileRow(self.store, id) }
                    }
                    Button("Add") { self.store.request(.addReferences) }
                        .buttonStyle(.bordered)
                        .help("Choose reference pictures")
                }
                // Concepts
                VStack(alignment: .leading, spacing: 8) {
                    Text("CONCEPTS").font(Theme.current.typography.footnote).foregroundColor(.tertiaryLabel)
                    if self.ws.conceptsEmpty {
                        Text("The picture that gets modelled. Drop one here, or use a reference.")
                            .font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
                    }
                    VList(alignment: .leading, spacing: 0, items: self.slot) { _ in
                        Object3DRows(store: self.store, list: "concepts") { id in Object3DSidePanel.tileRow(self.store, id) }
                    }
                    HStack(spacing: 6) {
                        Button("Add") { self.store.request(.addConcepts) }
                            .buttonStyle(.bordered)
                            .help("Choose pictures to model")
                        Button("Make 3D…") { self.store.request(.openMake("make")) }
                            .buttonStyle(.bordered)
                            .disabled(self.ws.busy || !self.ws.hasPicture)
                            .help("Model the chosen concept (or the first reference)")
                            .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.makePlaced)
                            .popover(isPresented: $ws.makeShown) { Object3DMakeForm(store: self.store, retexture: false) }
                        if self.ws.hasVersion {
                            Button("Redo Texture…") { self.store.request(.openMake("retexture")) }
                                .buttonStyle(.bordered)
                                .disabled(self.ws.busy || !self.ws.hasPicture)
                                .help("Paint the shown model again from the picture")
                                .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.retexturePlaced)
                                .popover(isPresented: $ws.retextureShown) { Object3DMakeForm(store: self.store, retexture: true) }
                        }
                    }
                }
                // Views
                VStack(alignment: .leading, spacing: 8) {
                    Text("VIEWS").font(Theme.current.typography.footnote).foregroundColor(.tertiaryLabel)
                    Toggle("Multi-view", isOn: $ws.multiView)
                        .help("Make 3D and Redo Texture send the side views (Hunyuan3D-2mv)")
                        .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.multiViewPlaced)
                    VList(alignment: .leading, spacing: 0, items: self.slot) { _ in
                        Object3DRowsAcross(store: self.store, list: "views") { id in Object3DSidePanel.viewTile(self.store, id) }
                    }
                    Text("Front, left, back and right pictures of the object. Left shows its profile facing left.")
                        .font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
                    Button("Make Views…") { self.store.request(.openMakeViews) }
                        .buttonStyle(.bordered)
                        .disabled(self.ws.busy || !self.ws.hasViewSource)
                        .help("Draw the side views from the chosen concept")
                        .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.makeViewsPlaced)
                        .popover(isPresented: $ws.makeViewsShown) { Object3DMakeViewsForm(store: self.store) }
                }
                .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.viewsPlaced)
                // Versions
                if self.ws.hasVersion {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("VERSIONS").font(Theme.current.typography.footnote).foregroundColor(.tertiaryLabel)
                        ScrollView(.horizontal) {
                            VList(spacing: 0, items: self.slot) { _ in
                                Object3DRowsAcross(store: self.store, list: "versions", spacing: 8) { id in Object3DSidePanel.versionTile(self.store, id) }
                            }
                        }
                        .frame(maxWidth: .infinity, minHeight: 100, maxHeight: 100)
                        Text("Newer versions stay when you continue from an older one.")
                            .font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
                    }
                    // Properties
                    VStack(alignment: .leading, spacing: 4) {
                        Text("PROPERTIES").font(Theme.current.typography.footnote).foregroundColor(.tertiaryLabel)
                        VList(alignment: .leading, spacing: 0, items: self.slot) { _ in
                            Object3DRows(store: self.store, list: "properties", spacing: 4) { id in Object3DSidePanel.property(self.store, id) }
                        }
                    }
                    // Pins
                    VStack(alignment: .leading, spacing: 8) {
                        Text("PINS").font(Theme.current.typography.footnote).foregroundColor(.tertiaryLabel)
                        if self.ws.pinsEmpty {
                            Text("Turn on Pin, then click a spot on the model to note what needs fixing.")
                                .font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
                        }
                        VList(alignment: .leading, spacing: 0, items: self.slot) { _ in
                            Object3DRows(store: self.store, list: "pins") { id in Object3DSidePanel.pinRow(self.store, id) }
                        }
                        if self.ws.askFixShown {
                            Button("Ask the Agent to Fix These") { self.store.request(.askFixPins) }
                                .buttonStyle(.bordered)
                                .disabled(!self.ws.askFixEnabled)
                                .help("Sends the open pins to the agent")
                                .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.askFixPlaced)
                        }
                    }
                }
            }
            .padding(Object3DMetrics.panelInset)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.groupedBackground)
        .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.placed)
    }

    func placed(_ frame: SIMD4<Float>) { self.store.place("object3d-panel", frame) }
    func makePlaced(_ frame: SIMD4<Float>) { self.store.place("object3d-make", frame) }
    func retexturePlaced(_ frame: SIMD4<Float>) { self.store.place("object3d-retexture", frame) }
    func multiViewPlaced(_ frame: SIMD4<Float>) { self.store.place("object3d-multiview", frame) }
    func viewsPlaced(_ frame: SIMD4<Float>) { self.store.place("object3d-views", frame) }
    func makeViewsPlaced(_ frame: SIMD4<Float>) { self.store.place("object3d-make-views", frame) }
    func askFixPlaced(_ frame: SIMD4<Float>) { self.store.place("object3d-ask-fix-pins", frame) }

    public override func onUnmount(_ context: UIContext) {
        for name in ["object3d-panel", "object3d-make", "object3d-retexture", "object3d-multiview", "object3d-views",
                     "object3d-make-views", "object3d-ask-fix-pins"] {
            self.store.place(name, nil)
        }
    }

    // MARK: Rows

    /// A row of picture tiles ("row:<list>:<id>|<id>|…"): references or concepts, three across.
    static func tileRow(_ store: Objects3DStore, _ id: String) -> UIElement {
        let parts = id.split(separator: ":", maxSplits: 2).map(String.init)
        guard parts.count == 3 else { return EmptyElement() }
        let list = parts[1]
        let tiles: [UIElement] = parts[2].split(separator: "|").map(String.init).compactMap { tid in
            guard let item: Object3DTileItem = store.item(tid) else { return nil }
            let key = item.key
            let menu: () -> [UIElement] = list == "references"
                ? { [MenuItem("Use as Concept") { store.request(.picture(key, "useAsConcept")) },
                     MenuItem("Show in Finder") { store.request(.picture(key, "reveal")) },
                     MenuSeparator(),
                     MenuItem("Remove", role: .destructive) { store.request(.picture(key, "remove")) }] }
                : { [MenuItem("Choose", checked: item.chosen) { store.request(.chooseConcept(key)) },
                     MenuItem("Show in Finder") { store.request(.picture(key, "reveal")) },
                     MenuSeparator(),
                     MenuItem("Remove", role: .destructive) { store.request(.picture(key, "remove")) }] }
            let anchor = (list == "references" ? "object3d-reference:" : "object3d-concept:") + String(item.index)
            return Object3DTile(store: store, item: item, size: store.workspace.tileSize, anchor: anchor,
                                tap: list == "concepts" ? .chooseConcept(key) : nil, menu: menu)
        }
        return HStack(alignment: .top, spacing: Object3DMetrics.tileSpacing) { () -> [UIElement] in tiles }
            .padding(.bottom, Object3DMetrics.tileSpacing)
    }

    /// A side view's slot: its picture (or a + to choose one), its side, and how it was made.
    static func viewTile(_ store: Objects3DStore, _ id: String) -> UIElement {
        guard let item: Object3DTileItem = store.item(id) else { return EmptyElement() }
        let side = item.key
        let menu: () -> [UIElement] = {
            var out: [UIElement] = [MenuItem("Choose Picture…") { store.request(.view(side, "choose")) }]
            if side == "front" { out.append(MenuItem("Use Concept") { store.request(.view(side, "useConcept")) }) }
            if item.hasImage {
                out.append(MenuItem("Show in Finder") { store.request(.view(side, "reveal")) })
                out.append(MenuSeparator())
                out.append(MenuItem("Remove", role: .destructive) { store.request(.view(side, "remove")) })
            }
            return out
        }
        return Object3DTile(store: store, item: item, size: store.workspace.viewTileSize, anchor: "object3d-view:" + side,
                            tap: item.hasImage ? nil : .view(side, "choose"), menu: menu)
    }

    /// A version's poster tile: a click shows it.
    static func versionTile(_ store: Objects3DStore, _ id: String) -> UIElement {
        guard let item: Object3DTileItem = store.item(id) else { return EmptyElement() }
        let number = item.index
        let menu: () -> [UIElement] = {
            [MenuItem("Show") { store.request(.versionMenu(number, "show")) },
             MenuItem("Compare with Shown", disabled: item.chosen) { store.request(.versionMenu(number, "compare")) },
             MenuItem("Export GLB…") { store.request(.versionMenu(number, "export")) },
             MenuItem("Show in Finder") { store.request(.versionMenu(number, "reveal")) }]
        }
        return Object3DTile(store: store, item: item, size: Object3DMetrics.versionTile, anchor: "object3d-version:\(number)",
                            tap: .showVersion(number), menu: menu)
    }

    /// A property: its name and value.
    static func property(_ store: Objects3DStore, _ id: String) -> UIElement {
        guard let item: Object3DTileItem = store.item(id) else { return EmptyElement() }
        return HStack(alignment: .top, spacing: 8) {
            Text(item.title).font(Theme.current.typography.callout).foregroundColor(.secondaryLabel)
                .frame(width: Object3DMetrics.labelWidth, alignment: .leading)
            Text(item.detail).font(Theme.current.typography.callout)
            Spacer(minLength: 0)
        }
    }

    static func pinRow(_ store: Objects3DStore, _ id: String) -> UIElement {
        guard let item: Object3DPinItem = store.item(id) else { return EmptyElement() }
        return Object3DPinRow(store: store, item: item)
    }
}

/// One pin: its dot (open orange, resolved green), its note, Resolved, and delete.
@Component
public final class Object3DPinRow: SingleChildElement {
    @Bindable let item: Object3DPinItem
    let store: Objects3DStore

    public init(store: Objects3DStore, item: Object3DPinItem) {
        self.item = item
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        HStack(spacing: 6) {
            EmptyElement().frame(width: 9, height: 9).background(self.item.resolved ? .success : .warning, in: .circle)
            TextField("", text: $item.note, prompt: "What needs fixing here?")
                .accessibilityLabel("Pin note")
                .onSubmit { self.store.request(.pin(self.item.id, "note")) }
            Toggle("Resolved", isOn: $item.resolved)
                .help("Resolved")
            Button(action: { self.store.request(.pin(self.item.id, "delete")) }) {
                Image(nsImage: MovieIcons.symbol("trash")).renderingMode(.template).foregroundColor(.secondaryLabel)
                    .frame(width: 14, height: 14)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Delete the pin")
            .help("Delete the pin")
        }
        .padding(.bottom, 6)
        .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.placed)
    }

    func placed(_ frame: SIMD4<Float>) { self.store.place("object3d-pin:\(self.item.index)", frame) }

    public override func onUnmount(_ context: UIContext) { self.store.place("object3d-pin:\(self.item.index)", nil) }
}
