import AppKit
import Foundation
import MetalGraphicsLib
import MGSurfaces
import ReactiveUI

/// The bar over the bottom of the viewer in retopology mode: how to start (the current quads, an automatic remesh,
/// or empty), then the cage's status, the selection mode and the tool, the tool's own row (the Draw tool's hint and
/// picks, a stroke's kind and size, the Relax brush, a selected loop's slide), symmetry and X-ray, and Merge, Delete,
/// Undo, Redo, Save Version and Done.
@Component
public final class Object3DRetopoBar: SingleChildElement {
    @Bindable let ws: Object3DWorkspaceModel
    let store: Objects3DStore

    public init(store: Objects3DStore) {
        self.ws = store.workspace
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 6) {
            if self.ws.retopoState == "start" {
                HStack(spacing: 8) {
                    Text("Start retopology:").font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
                    Spacer(minLength: 8)
                    if self.ws.retopoHasQuads {
                        Button("Edit These Quads") { self.store.request(.retopo("start:current")) }
                            .buttonStyle(.bordered)
                            .help("Edit the shown version's quads")
                    }
                    Button("Auto Remesh First") { self.store.request(.retopo("start:autoRemesh")) }
                        .buttonStyle(.bordered)
                        .disabled(self.ws.busy)
                        .help("Remesh the model into quads, then edit them")
                    Button("Start Empty") { self.store.request(.retopo("start:empty")) }
                        .buttonStyle(.bordered)
                        .help("Draw the quads yourself")
                    Button("Done") { self.store.request(.retopo("done")) }.buttonStyle(.bordered)
                }
            }
            if self.ws.retopoState == "loading" {
                HStack(spacing: 8) {
                    AnimatedIcon(.spinner, trigger: .none, loop: true).foregroundColor(.secondaryLabel).iconSize(12)
                    Text("Loading…").font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
                    Spacer()
                    Button("Done") { self.store.request(.retopo("done")) }.buttonStyle(.bordered)
                }
            }
            if self.ws.retopoState == "editing" {
                if self.ws.retopoTool == "draw" {
                    HStack(spacing: 8) {
                        Text("Click the model to place points · 4 make a quad · click a vertex to use it · drag a border edge to grow a strip · drop a vertex on another to weld")
                            .font(Theme.current.typography.footnote)
                            .foregroundColor(.secondaryLabel)
                            .lineLimit(2)
                        Spacer(minLength: 8)
                        if self.ws.retopoPicks > 0 {
                            Button("Make Face") { self.store.request(.retopo("makeFace")) }
                                .buttonStyle(.bordered)
                                .disabled(self.ws.retopoPicks < 3 || self.ws.retopoPicks > 4)
                                .help("Make a triangle or quad from the picked points")
                            Button("Cancel Points") { self.store.request(.retopo("cancelPoints")) }
                                .buttonStyle(.bordered)
                                .help("Drop the picked points")
                        }
                    }
                }
                if self.ws.retopoTool == "strokes" {
                    HStack(spacing: 8) {
                        Picker("", selection: $ws.retopoStroke) {
                            Text("Strip").tag("strip")
                            Text("Contour").tag("contour")
                            Text("Fill").tag("fill")
                            Text("Bridge").tag("bridge")
                        }
                        .pickerStyle(.segmented)
                        .fixedSize()
                        .help("The stroke: a strip of quads, a ring round a limb, a filled hole, or a bridge between two loops")
                        .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.strokePlaced)
                        if self.ws.retopoStroke == "strip" {
                            Slider("Width", value: $ws.retopoStripWidth, in: 10 ... 120).frame(width: 180)
                            Text("Drag on the model to lay a strip · start on a border edge to continue it")
                                .font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel).lineLimit(1)
                        }
                        if self.ws.retopoStroke == "contour" {
                            Stepper("Segments: \(self.ws.retopoContourCount)", value: $ws.retopoContourCount, in: 4 ... 32)
                            Text("Draw across a limb for a ring · each next ring joins into a tube")
                                .font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel).lineLimit(1)
                            if self.ws.retopoContourOpen {
                                Button("End Tube") { self.store.request(.retopo("endTube")) }
                                    .buttonStyle(.bordered)
                                    .help("Stop joining rings")
                            }
                        }
                        if self.ws.retopoStroke == "fill" {
                            Text("Click the border of a hole to fill it with quads")
                                .font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel).lineLimit(1)
                        }
                        if self.ws.retopoStroke == "bridge" {
                            Text("Click two border loops (or select border vertices), then Bridge")
                                .font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel).lineLimit(1)
                            Stepper("Segments: \(self.ws.retopoBridgeSegments)", value: $ws.retopoBridgeSegments, in: 1 ... 8)
                            Button("Bridge") { self.store.request(.retopo("bridge")) }
                                .buttonStyle(.bordered)
                                .disabled(self.ws.retopoSelected == 0)
                                .help("Bridge the two selected border loops with quads")
                        }
                        Spacer()
                    }
                }
                if self.ws.retopoTool == "relax" {
                    HStack(spacing: 8) {
                        Slider("Size", value: $ws.retopoBrushRadius, in: 20 ... 200).frame(width: 180)
                        Slider("Strength", value: $ws.retopoBrushStrength, in: 0.1 ... 1).frame(width: 180)
                        Spacer()
                    }
                }
                if self.ws.retopoLoopSelected {
                    HStack(spacing: 8) {
                        Slider("Slide", value: $ws.retopoSlide, in: -1 ... 1)
                            .frame(width: 200)
                            .help("Slide the selected loop along its neighbours")
                            .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.slidePlaced)
                        Button("Dissolve Loop") { self.store.request(.retopo("dissolveLoop")) }
                            .buttonStyle(.bordered)
                            .help("Remove the selected loop, joining the faces on both sides")
                        Spacer()
                    }
                }
                HStack(spacing: 8) {
                    Text(self.ws.retopoStatus).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel).lineLimit(1)
                    Spacer(minLength: 8)
                    Picker("", selection: $ws.retopoSelect) {
                        Text("Vertices").tag("vertices")
                        Text("Faces").tag("faces")
                    }
                    .pickerStyle(.segmented)
                    .fixedSize()
                    .help("Select vertices or faces")
                    Picker("", selection: $ws.retopoTool) {
                        Text("Draw").tag("draw")
                        Text("Strokes").tag("strokes")
                        Text("Select").tag("select")
                        Text("Relax").tag("relax")
                        Text("Loop Cut").tag("loopCut")
                    }
                    .pickerStyle(.segmented)
                    .fixedSize()
                    .help("Draw quads on the model, lay strips, rings, fills and bridges with Strokes, select and move, brush to relax the cage, or click an edge to cut a loop up to the next poles (Shift: the whole ring). Option-click picks a loop (a ring in faces mode)")
                    .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.toolPlaced)
                }
                HStack(spacing: 8) {
                    Menu(self.ws.retopoSymmetryTitle, items: self.symmetryItems)
                        .help("Mirror moves, selection, merges, loop cuts and relax across a plane through the model's centre")
                        .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.symmetryPlaced)
                    Button("X-ray") { self.store.request(.retopo("xray")) }
                        .buttonStyle(self.ws.retopoXray ? .borderedProminent : .bordered)
                        .help("Show the whole cage through the model, and pick hidden vertices")
                    Spacer(minLength: 8)
                    Button("Merge") { self.store.request(.retopo("merge")) }
                        .buttonStyle(.bordered)
                        .disabled(!self.ws.retopoCanMerge)
                        .help("Merge the selected vertices into one")
                    Button("Delete") { self.store.request(.retopo("delete")) }
                        .buttonStyle(.bordered)
                        .disabled(self.ws.retopoSelected == 0)
                        .help("Delete the selected vertices or faces")
                    Button("Undo") { self.store.request(.retopo("undo")) }
                        .buttonStyle(.bordered)
                        .disabled(!self.ws.retopoCanUndo)
                        .help("Undo the last cage edit")
                    Button("Redo") { self.store.request(.retopo("redo")) }
                        .buttonStyle(.bordered)
                        .disabled(!self.ws.retopoCanRedo)
                        .help("Redo it")
                    Button("Save Version") { self.store.request(.retopo("save")) }
                        .buttonStyle(.borderedProminent)
                        .disabled(!self.ws.retopoCanSave || self.ws.busy)
                        .help("Bake the cage onto the model as a new textured version")
                        .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.savePlaced)
                    Button("Done") { self.store.request(.retopo("done")) }.buttonStyle(.bordered)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.barOverContent, in: .rect(cornerRadius: Theme.current.radii.md))
        .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.placed)
        .confirmationDialog("Discard \(self.ws.retopoEdits) unsaved edits?", isPresented: $ws.confirmDiscard) {
            Button("Discard", role: .destructive) { self.store.request(.retopo("discard")) }
            Button("Cancel", role: .cancel) {}
        }
    }

    func symmetryItems() -> [UIElement] {
        let store = self.store
        return [("off", "Off"), ("x", "X"), ("y", "Y"), ("z", "Z")].map { key, title in
            MenuItem(title) { store.request(.retopo("symmetry:" + key)) }
        }
    }

    func placed(_ frame: SIMD4<Float>) { self.store.place("object3d-retopo-bar", frame) }
    func toolPlaced(_ frame: SIMD4<Float>) { self.store.place("object3d-retopo-tool", frame) }
    func symmetryPlaced(_ frame: SIMD4<Float>) { self.store.place("object3d-retopo-symmetry", frame) }
    func savePlaced(_ frame: SIMD4<Float>) { self.store.place("object3d-retopo-save", frame) }
    func strokePlaced(_ frame: SIMD4<Float>) { self.store.place("object3d-retopo-stroke", frame) }
    func slidePlaced(_ frame: SIMD4<Float>) { self.store.place("object3d-retopo-slide", frame) }

    public override func onUnmount(_ context: UIContext) {
        for name in ["object3d-retopo-bar", "object3d-retopo-tool", "object3d-retopo-symmetry", "object3d-retopo-save",
                     "object3d-retopo-stroke", "object3d-retopo-slide"] {
            self.store.place(name, nil)
        }
    }
}
