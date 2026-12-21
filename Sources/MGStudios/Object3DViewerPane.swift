import AppKit
import Foundation
import MetalGraphicsLib
import MGSurfaces
import ReactiveUI

/// The centre of the 3D object's workspace: the view tools (how it's shown: the views, Inspect, Lighting; what to do
/// with it: Adjust, Quads, Pivot, Pin, Loops, Detail, Retopo, Compare, Export), the model (or two to compare, each
/// MGSurfaces' viewport) with its chips and the bar of the mode it is in, and the version's caption. Without a
/// version, what to start from.
@Component
public final class Object3DViewerPane: SingleChildElement {
    @Bindable let ws: Object3DWorkspaceModel
    @Bindable let pane: Model3DPaneModel
    let store: Objects3DStore
    @State var main: [ModelsRowID] = [ModelsRowID("object")]
    @State var other: [ModelsRowID] = [ModelsRowID("object-compare")]
    @State var slot: [ModelsRowID] = [ModelsRowID("slot")]

    public init(store: Objects3DStore = .shared, viewers: Viewer3DStore = .shared) {
        self.ws = store.workspace
        self.pane = viewers.pane("object")
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(spacing: 0) {
            if self.ws.hasVersion {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Picker("", selection: $ws.viewMode) {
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
                        Menu("Lighting", items: self.lightingItems)
                            .help(self.pane.lightingHelp)
                            .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.lightingPlaced)
                        Spacer()
                    }
                    HStack(spacing: 8) {
                        Button("Adjust…") { self.store.request(.openAdjust) }
                            .buttonStyle(.bordered)
                            .disabled(self.ws.busy)
                            .help("Change the size, rotation, pivot or number of faces: makes a new version")
                            .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.adjustPlaced)
                            .popover(isPresented: $ws.adjustShown) { Object3DAdjustForm(store: self.store) }
                        Button("Quads…") { self.store.request(.openQuads) }
                            .buttonStyle(.bordered)
                            .disabled(self.ws.busy)
                            .help("Remesh into clean quads on this Mac with the texture baked across: makes a new version")
                            .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.quadsPlaced)
                            .popover(isPresented: $ws.quadsShown) { Object3DQuadsForm(store: self.store) }
                        Menu("Pivot", items: self.pivotItems)
                            .help("Move the model's pivot (bottom centre: it stands on the ground at the origin); makes a new version")
                        Button("Pin") { self.store.request(.toggle("pin")) }
                            .buttonStyle(self.ws.pinMode ? .borderedProminent : .bordered)
                            .help("Click the model to pin a note on a spot")
                            .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.pinPlaced)
                        Button("Loops") { self.store.request(.toggle("guide")) }
                            .buttonStyle(self.ws.guideMode ? .borderedProminent : .bordered)
                            .help("Click the model to draw guide loops the quad remesh follows, or find face and body loops")
                            .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.loopsPlaced)
                        Button("Detail") { self.store.request(.toggle("detail")) }
                            .buttonStyle(self.ws.detailMode ? .borderedProminent : .bordered)
                            .help("Paint where the quad remesh puts more or fewer quads")
                            .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.detailPlaced)
                        Button("Retopo") { self.store.request(.toggle("retopo")) }
                            .buttonStyle(self.ws.retopoMode ? .borderedProminent : .bordered)
                            .help("Edit the quads by hand on top of the model: move, merge and delete vertices, then save a version")
                            .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.retopoPlaced)
                        Menu(self.ws.compareTitle, items: self.compareItems)
                            .help("Show another version beside this one")
                            .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.comparePlaced)
                        Menu("Export", items: self.exportItems)
                            .help("Export the shown version as GLB, or as OBJ with its material and textures (a remeshed version keeps real quads), or show its files in Finder")
                            .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.exportPlaced)
                        Spacer()
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity)
                Divider()
                HStack(spacing: 0) {
                    ZStack(alignment: .top) {
                        if self.ws.hasModel && !self.ws.covered {
                            VList(spacing: 0, items: self.main) { row in Model3DViewportSlot(id: row.id) }
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                        if !self.ws.hasModel {
                            VStack(spacing: 8) {
                                Text("Couldn't find this version's model file").font(Theme.current.typography.headline)
                                Text("The model can't be shown without its GLB or USDZ. Adjust it once (for example Pivot to Bottom) and the server writes them.")
                                    .font(Theme.current.typography.callout)
                                    .foregroundColor(.secondaryLabel)
                                    .multilineTextAlignment(.center)
                                    .frame(maxWidth: 380)
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                        HStack(spacing: 8) {
                            Text(self.ws.versionChip)
                                .font(Theme.current.typography.footnote)
                                .foregroundColor(.secondaryLabel)
                                .lineLimit(1)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(.barOverContent, in: .capsule)
                            Spacer()
                            if self.ws.pinMode {
                                Text("Click a spot on the model")
                                    .font(Theme.current.typography.footnote)
                                    .foregroundColor(.accentForeground)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(.accent, in: .capsule)
                            }
                        }
                        .padding(10)
                        VStack(spacing: 0) {
                            Spacer()
                            if self.ws.guideMode {
                                HStack(spacing: 8) {
                                    if self.ws.findingLoops {
                                        AnimatedIcon(.spinner, trigger: .none, loop: true).foregroundColor(.secondaryLabel).iconSize(12)
                                        Text("Finding loops…").font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
                                    } else {
                                        Text(self.ws.guideText).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel).lineLimit(1)
                                    }
                                    Spacer(minLength: 8)
                                    Button("Undo") { self.store.request(.guide("undo")) }.buttonStyle(.bordered).disabled(self.ws.guidePoints == 0)
                                    Button("Close Loop") { self.store.request(.guide("close")) }.buttonStyle(.bordered).disabled(self.ws.guidePoints < 3)
                                    Button("End Curve") { self.store.request(.guide("end")) }.buttonStyle(.bordered).disabled(self.ws.guidePoints < 2)
                                    Button("Find Character Loops") { self.store.request(.guide("find")) }
                                        .buttonStyle(.bordered)
                                        .disabled(self.ws.findingLoops || self.ws.busy)
                                    Button("Clear") { self.store.request(.guide("clear")) }
                                        .buttonStyle(.bordered)
                                        .disabled(self.ws.guideCount == 0 && self.ws.guidePoints == 0)
                                    Button("Done") { self.store.request(.guide("done")) }.buttonStyle(.bordered)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(.barOverContent, in: .rect(cornerRadius: Theme.current.radii.md))
                                .confirmationDialog("Remove all guide loops from this version?", isPresented: $ws.confirmClearGuides) {
                                    Button("Remove \(self.ws.guideCount)", role: .destructive) { self.store.request(.guide("confirmClear")) }
                                    Button("Cancel", role: .cancel) {}
                                }
                            }
                            if self.ws.detailMode {
                                HStack(spacing: 8) {
                                    Text(self.ws.detailText).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel).lineLimit(1)
                                    Spacer(minLength: 8)
                                    Picker("", selection: $ws.detailMore) {
                                        Text("More").tag("more")
                                        Text("Less").tag("less")
                                    }
                                    .pickerStyle(.segmented)
                                    .fixedSize()
                                    .help("Stamps make more quads, or fewer")
                                    Picker("", selection: $ws.detailSize) {
                                        Text("Small").tag("0.05")
                                        Text("Medium").tag("0.08")
                                        Text("Large").tag("0.15")
                                    }
                                    .pickerStyle(.segmented)
                                    .fixedSize()
                                    .help("The stamp's size")
                                    Button("Undo") { self.store.request(.detail("undo")) }.buttonStyle(.bordered).disabled(self.ws.detailCount == 0)
                                    Button("Clear") { self.store.request(.detail("clear")) }.buttonStyle(.bordered).disabled(self.ws.detailCount == 0)
                                    Button("Done") { self.store.request(.detail("done")) }.buttonStyle(.bordered)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(.barOverContent, in: .rect(cornerRadius: Theme.current.radii.md))
                                .confirmationDialog("Remove all detail stamps from this version?", isPresented: $ws.confirmClearDetail) {
                                    Button("Remove \(self.ws.detailCount)", role: .destructive) { self.store.request(.detail("confirmClear")) }
                                    Button("Cancel", role: .cancel) {}
                                }
                            }
                            if self.ws.retopoMode {
                                VList(spacing: 0, items: self.slot) { _ in Object3DRetopoBar(store: self.store) }
                            }
                        }
                        .padding(10)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.viewerPlaced)
                    if self.ws.compareShown {
                        Divider()
                        ZStack(alignment: .top) {
                            if self.ws.compareHasModel && !self.ws.covered {
                                VList(spacing: 0, items: self.other) { row in Model3DViewportSlot(id: row.id) }
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                            }
                            if !self.ws.compareHasModel {
                                Text(self.ws.compareChip + ": its model file is missing")
                                    .font(Theme.current.typography.headline)
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                            }
                            HStack {
                                Text(self.ws.compareChip)
                                    .font(Theme.current.typography.footnote)
                                    .foregroundColor(.secondaryLabel)
                                    .lineLimit(1)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(.barOverContent, in: .capsule)
                                Spacer()
                            }
                            .padding(10)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.comparePanePlaced)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                Divider()
                Text(self.ws.caption)
                    .font(Theme.current.typography.callout)
                    .foregroundColor(.secondaryLabel)
                    .lineLimit(1)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                VStack(spacing: 12) {
                    Image(nsImage: MovieIcons.symbol("cube.transparent", size: 40, weight: .light)).renderingMode(.template)
                        .foregroundColor(.tertiaryLabel)
                    Text("Drop a picture to model it, or a .glb to start from").font(Theme.current.typography.title3)
                        .multilineTextAlignment(.center)
                    Text("A concept becomes a textured model; a GLB lands as the first version.")
                        .font(Theme.current.typography.callout)
                        .foregroundColor(.secondaryLabel)
                    HStack(spacing: 8) {
                        Button("Add Picture…") { self.store.request(.addPicture) }
                            .buttonStyle(.bordered)
                            .help("Choose pictures to model: they become concepts")
                        Button("Import GLB…") { self.store.request(.importGLB) }
                            .buttonStyle(.bordered)
                            .help("Choose a GLB: it lands as the first version")
                        if self.ws.canMake {
                            Button("Make 3D…") { self.store.request(.openMake("empty")) }
                                .buttonStyle(.borderedProminent)
                                .disabled(self.ws.busy)
                                .help("Model the chosen concept (or the first reference)")
                                .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.makeEmptyPlaced)
                                .popover(isPresented: $ws.makeEmptyShown) { Object3DMakeForm(store: self.store, retexture: false) }
                        }
                    }
                }
                .padding(28)
                .frame(maxWidth: 520)
                .border(.border, width: 1, in: .rect(cornerRadius: Theme.current.radii.lg))
                .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.emptyPlaced)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    func inspectItems() -> [UIElement] {
        let store = self.store
        return Viewer3DStore.menuItems(self.pane.inspect) { mode in store.request(.viewMode(mode)) }
    }

    func lightingItems() -> [UIElement] {
        let store = self.store
        return Viewer3DStore.menuItems(self.pane.lighting) { entry in store.request(.lighting(entry)) }
    }

    func pivotItems() -> [UIElement] {
        let store = self.store, off = self.ws.busy
        return [
            MenuItem("Bottom Centre", disabled: off) { store.request(.pivot("bottom")) },
            MenuItem("On the Ground", disabled: off) { store.request(.pivot("ground")) },
            MenuItem("Centre", disabled: off) { store.request(.pivot("center")) },
        ]
    }

    func compareItems() -> [UIElement] {
        let store = self.store
        var out: [UIElement] = []
        for (i, c) in self.ws.compareChoices.enumerated() {
            let number = Int(c.id) ?? 0
            out.append(MenuItem(c.title, checked: c.checked) { store.request(.compare(number)) })
            if i == 0 && self.ws.compareChoices.count > 1 { out.append(MenuSeparator()) }
        }
        return out
    }

    func exportItems() -> [UIElement] {
        let store = self.store
        return [
            MenuItem("Export GLB…") { store.request(.export("glb")) },
            MenuItem("Export OBJ…") { store.request(.export("obj")) },
            MenuSeparator(),
            MenuItem("Show in Finder") { store.request(.export("reveal")) },
        ]
    }

    func lightingPlaced(_ frame: SIMD4<Float>) { Viewer3DStore.shared.place("model3d-lighting:object", frame) }
    func adjustPlaced(_ frame: SIMD4<Float>) { self.store.place("object3d-adjust", frame) }
    func quadsPlaced(_ frame: SIMD4<Float>) { self.store.place("object3d-quads", frame) }
    func pinPlaced(_ frame: SIMD4<Float>) { self.store.place("object3d-pin-toggle", frame) }
    func loopsPlaced(_ frame: SIMD4<Float>) { self.store.place("object3d-loops-toggle", frame) }
    func detailPlaced(_ frame: SIMD4<Float>) { self.store.place("object3d-detail-toggle", frame) }
    func retopoPlaced(_ frame: SIMD4<Float>) { self.store.place("object3d-retopo-toggle", frame) }
    func comparePlaced(_ frame: SIMD4<Float>) { self.store.place("object3d-compare", frame) }
    func exportPlaced(_ frame: SIMD4<Float>) { self.store.place("object3d-export", frame) }
    func viewerPlaced(_ frame: SIMD4<Float>) { self.store.place("object3d-viewer", frame) }
    func comparePanePlaced(_ frame: SIMD4<Float>) { self.store.place("object3d-viewer-compare", frame) }
    func emptyPlaced(_ frame: SIMD4<Float>) { self.store.place("object3d-empty", frame) }
    func makeEmptyPlaced(_ frame: SIMD4<Float>) { self.store.place("object3d-make-empty", frame) }

    public override func onUnmount(_ context: UIContext) {
        Viewer3DStore.shared.place("model3d-lighting:object", nil)
        for name in ["object3d-adjust", "object3d-quads", "object3d-pin-toggle", "object3d-loops-toggle", "object3d-detail-toggle",
                     "object3d-retopo-toggle", "object3d-compare", "object3d-export", "object3d-viewer", "object3d-viewer-compare",
                     "object3d-empty", "object3d-make-empty"] {
            self.store.place(name, nil)
        }
    }
}
