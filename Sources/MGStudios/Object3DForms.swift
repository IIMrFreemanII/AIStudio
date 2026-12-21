import AppKit
import Foundation
import MetalGraphicsLib
import MGSurfaces
import ReactiveUI

/// The Adjust popover: the size along an axis, quarter turns about X, Y and Z, the pivot and fewer faces. Only what
/// was changed goes into the new version (the bridge says what, under the fields).
@Component
public final class Object3DAdjustForm: SingleChildElement {
    @Bindable let ws: Object3DWorkspaceModel
    let store: Objects3DStore
    @State var axes: [ModelsRowID] = [ModelsRowID("0"), ModelsRowID("1"), ModelsRowID("2")]

    public init(store: Objects3DStore) {
        self.ws = store.workspace
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 12) {
            Text("Adjust").font(Theme.current.typography.headline)
            HStack(spacing: 8) {
                Text("Size").font(Theme.current.typography.callout).foregroundColor(.secondaryLabel).frame(width: 44, alignment: .leading)
                TextField("", text: $ws.adjustSize, prompt: "cm").accessibilityLabel("Size").frame(width: 70)
                Text("cm").foregroundColor(.secondaryLabel)
                Menu(Object3DAdjustForm.axisTitle(self.ws.adjustAxis), items: self.axisItems)
                    .help("The size is along this axis")
                Spacer()
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("Rotate").font(Theme.current.typography.callout).foregroundColor(.secondaryLabel)
                VList(alignment: .leading, spacing: 6, items: self.axes) { row in
                    Object3DRotateRow(store: self.store, axis: Int(row.id) ?? 0)
                }
            }
            HStack(spacing: 8) {
                Text("Pivot").font(Theme.current.typography.callout).foregroundColor(.secondaryLabel).frame(width: 44, alignment: .leading)
                Menu(Object3DAdjustForm.pivotTitle(self.ws.adjustPivot), items: self.pivotItems)
                    .help("Where the model's origin goes")
                Spacer()
            }
            HStack(spacing: 8) {
                Text("Faces").font(Theme.current.typography.callout).foregroundColor(.secondaryLabel).frame(width: 44, alignment: .leading)
                TextField("", text: $ws.adjustFaces, prompt: "faces").accessibilityLabel("Faces").frame(width: 90)
                Text(self.ws.adjustFacesHint).font(Theme.current.typography.footnote).foregroundColor(.tertiaryLabel)
                Spacer()
            }
            Text(self.ws.adjustSummary).font(Theme.current.typography.callout).foregroundColor(.secondaryLabel)
            HStack {
                Spacer()
                Button("Apply") { self.store.request(.applyAdjust) }
                    .buttonStyle(.borderedProminent)
                    .disabled(!self.ws.adjustCanApply || self.ws.busy)
                    .help("Make a new version with these changes")
            }
        }
        .padding(16)
        .frame(width: 300)
    }

    static func axisTitle(_ axis: String) -> String {
        ["height": "Height", "width": "Width", "depth": "Depth", "longest": "Longest"][axis] ?? axis
    }

    static func pivotTitle(_ pivot: String) -> String {
        ["keep": "Keep", "bottom": "Bottom centre", "center": "Centre", "ground": "On the ground"][pivot] ?? pivot
    }

    func axisItems() -> [UIElement] {
        let store = self.store, axis = self.ws.adjustAxis
        return ["height", "width", "depth", "longest"].map { key in
            MenuItem(Self.axisTitle(key), checked: key == axis) { store.request(.adjustAxis(key)) }
        }
    }

    func pivotItems() -> [UIElement] {
        let ws = self.ws, store = self.store, pivot = self.ws.adjustPivot
        return ["keep", "bottom", "center", "ground"].map { key in
            MenuItem(Self.pivotTitle(key), checked: key == pivot) {
                ws.adjustPivot = key
                store.request(.fieldsChanged)
            }
        }
    }
}

/// One axis of the Adjust form's rotation: −90, +90, the angle, and Reset.
@Component
public final class Object3DRotateRow: SingleChildElement {
    @Bindable let ws: Object3DWorkspaceModel
    let store: Objects3DStore
    let axis: Int

    public init(store: Objects3DStore, axis: Int) {
        self.ws = store.workspace
        self.store = store
        self.axis = axis
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        HStack(spacing: 8) {
            Text(["X", "Y", "Z"][self.axis]).frame(width: 16, alignment: .leading)
            Button("−90") { self.turn(-90) }.buttonStyle(.bordered).help("A quarter turn back")
            Button("+90") { self.turn(90) }.buttonStyle(.bordered).help("A quarter turn")
            Text("\(Int(self.ws.adjustRotate[self.axis]))°").font(Theme.current.typography.callout).foregroundColor(.secondaryLabel)
            Spacer()
        }
    }

    func turn(_ degrees: Double) {
        self.store.request(.adjustRotate(self.axis, self.ws.adjustRotate[self.axis] + degrees))
    }
}

/// The Quads popover: our own remesh into clean quads on this Mac, its settings, and the guide loops and detail
/// stamps it follows.
@Component
public final class Object3DQuadsForm: SingleChildElement {
    @Bindable let ws: Object3DWorkspaceModel
    let store: Objects3DStore

    public init(store: Objects3DStore) {
        self.ws = store.workspace
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 10) {
            Text("Quads").font(Theme.current.typography.headline)
            HStack(spacing: 8) {
                Text("Target").font(Theme.current.typography.callout).foregroundColor(.secondaryLabel)
                    .frame(width: Object3DMetrics.labelWidth, alignment: .leading)
                Menu(self.ws.quadsTarget, items: self.targetItems).help("About this many quads")
                TextField("", text: $ws.quadsTarget, prompt: "quads").accessibilityLabel("Target quads").frame(width: 70)
                Spacer()
            }
            HStack(spacing: 8) {
                Text("Symmetry").font(Theme.current.typography.callout).foregroundColor(.secondaryLabel)
                    .frame(width: Object3DMetrics.labelWidth, alignment: .leading)
                Menu(Object3DQuadsForm.symmetryTitle(self.ws.quadsSymmetry), items: self.symmetryItems)
                    .help("Remesh one half and mirror it")
                Spacer()
            }
            Toggle("Keep sharp edges", isOn: $ws.quadsSharpEdges)
            Toggle("Hard surface", isOn: $ws.quadsHardSurface)
                .help("Quad edge loops follow the creases and hard edges stay sharp in shading: for props, weapons, vehicles, furniture")
            Toggle("Support loops", isOn: $ws.quadsSupportLoops)
                .disabled(!self.ws.quadsHardSurface)
                .help("An extra edge loop beside each crease on both sides, so the edges stay sharp when the model is subdivided (Hard surface only)")
            Toggle("Triangles", isOn: $ws.quadsTriangles)
                .help("Export plain triangles (each quad split along its shorter diagonal) for game engines; the quad structure is not kept")
            Toggle("Bake a normal map", isOn: $ws.quadsNormalMap)
                .help("Puts the small details the quads can't hold back as shading")
            HStack(spacing: 8) {
                Text("Loops").font(Theme.current.typography.callout).foregroundColor(.secondaryLabel)
                    .frame(width: Object3DMetrics.labelWidth, alignment: .leading)
                Text(self.ws.quadsGuides).font(Theme.current.typography.callout)
                Spacer()
                Button("Draw…") { self.store.request(.drawLoops) }
                    .buttonStyle(.bordered)
                    .help("Draw loops on the model that the quad edges follow")
            }
            Toggle("Find face and body loops", isOn: $ws.quadsCharacterLoops)
                .help("Finds eyes, mouth, folds, neck, shoulders, elbows and knees on a character and follows them")
            if self.ws.quadsCharacterLoops {
                Text("Also puts about 4× the quads on the face so its loops fit")
                    .font(Theme.current.typography.footnote)
                    .foregroundColor(.tertiaryLabel)
            }
            HStack(spacing: 8) {
                Text("Adaptive").font(Theme.current.typography.callout).foregroundColor(.secondaryLabel)
                    .frame(width: Object3DMetrics.labelWidth, alignment: .leading)
                Picker("", selection: $ws.quadsAdaptive) {
                    Text("Off").tag("0")
                    Text("Some").tag("0.4")
                    Text("Strong").tag("0.8")
                }
                .pickerStyle(.segmented)
                .fixedSize()
                .help("Smaller quads where the surface curves and on thin parts, larger on flat areas; the total stays the same")
                Spacer()
            }
            HStack(spacing: 8) {
                Text("Layout").font(Theme.current.typography.callout).foregroundColor(.secondaryLabel)
                    .frame(width: Object3DMetrics.labelWidth, alignment: .leading)
                Picker("", selection: $ws.quadsLayout) {
                    Text("Even").tag("field")
                    Text("Patches (beta)").tag("patches")
                }
                .pickerStyle(.segmented)
                .fixedSize()
                .help("Patches: long clean edge loops and poles only where the shape needs them (beta; falls back to Even when the model can't be split into four-sided patches)")
                Spacer()
            }
            HStack(spacing: 8) {
                Text("Detail").font(Theme.current.typography.callout).foregroundColor(.secondaryLabel)
                    .frame(width: Object3DMetrics.labelWidth, alignment: .leading)
                Text(self.ws.quadsStamps).font(Theme.current.typography.callout)
                Spacer()
                Button("Paint…") { self.store.request(.paintDetail) }
                    .buttonStyle(.bordered)
                    .help("Paint where the quads should be smaller or larger")
            }
            Text("Runs on this Mac in a few seconds, free. Below about 5,000 quads small details move into the normal map and very thin parts can be lost. Symmetry remeshes one half and mirrors it. The GLB stores each quad as two triangles; Export OBJ keeps real quads.")
                .font(Theme.current.typography.footnote)
                .foregroundColor(.tertiaryLabel)
            HStack {
                Spacer()
                Button("Remesh") { self.store.request(.remesh) }
                    .buttonStyle(.borderedProminent)
                    .disabled(self.ws.busy || !self.ws.quadsCanRemesh)
                    .help("Make a new version in quads")
            }
        }
        .padding(16)
        .frame(width: 320)
    }

    static func symmetryTitle(_ s: String) -> String { ["off": "Off", "auto": "Auto", "x": "X", "y": "Y", "z": "Z"][s] ?? s }

    func targetItems() -> [UIElement] {
        let ws = self.ws, store = self.store, current = self.ws.quadsTarget
        return ["1000", "2000", "5000", "10000", "20000"].map { t in
            MenuItem((Int(t) ?? 0).formatted(), checked: t == current) {
                ws.quadsTarget = t
                store.request(.fieldsChanged)
            }
        }
    }

    func symmetryItems() -> [UIElement] {
        let ws = self.ws, store = self.store, current = self.ws.quadsSymmetry
        let titles = [("off", "Off"), ("auto", "Auto"), ("x", "X (left–right)"), ("y", "Y (top–bottom)"), ("z", "Z (front–back)")]
        return titles.map { key, title in
            MenuItem(title, checked: key == current) {
                ws.quadsSymmetry = key
                store.request(.fieldsChanged)
            }
        }
    }
}

/// Make 3D… or Redo Texture…: Hunyuan3D's settings, the Multi-view switch, then Make (through the cost sheet).
@Component
public final class Object3DMakeForm: SingleChildElement {
    @Bindable let ws: Object3DWorkspaceModel
    let store: Objects3DStore
    let retexture: Bool

    public init(store: Objects3DStore, retexture: Bool) {
        self.ws = store.workspace
        self.store = store
        self.retexture = retexture
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 12) {
            Text(self.retexture ? "Redo the texture" : "Make 3D").font(Theme.current.typography.headline)
            if !self.retexture {
                HStack(spacing: 8) {
                    Text("Faces").font(Theme.current.typography.callout).foregroundColor(.secondaryLabel).frame(width: 60, alignment: .leading)
                    TextField("", text: $ws.makeFaces, prompt: "faces").accessibilityLabel("Faces").frame(width: 90)
                    Spacer()
                }
                Toggle("Texture", isOn: $ws.makeTexture)
            }
            HStack(spacing: 8) {
                Text("Texture").font(Theme.current.typography.callout).foregroundColor(.secondaryLabel).frame(width: 60, alignment: .leading)
                Picker("", selection: $ws.makeTextureSize) {
                    Text("2K").tag("2048")
                    Text("4K").tag("4096")
                }
                .pickerStyle(.segmented)
                .fixedSize()
                .help("The texture's size")
                Spacer()
            }
            VStack(alignment: .leading, spacing: 3) {
                Toggle("Multi-view", isOn: $ws.multiView)
                    .disabled(self.ws.sideViewCount == 0)
                    .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.multiViewPlaced)
                Text(self.ws.multiViewHint).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
            }
            HStack {
                Spacer()
                Button(self.retexture ? "Redo" : "Make") { self.store.request(.make) }
                    .buttonStyle(.borderedProminent)
                    .disabled(self.ws.busy)
                    .help("Shows what it costs first")
            }
        }
        .padding(16)
        .frame(width: 260)
    }

    func multiViewPlaced(_ frame: SIMD4<Float>) { self.store.place("object3d-make-multiview", frame) }

    public override func onUnmount(_ context: UIContext) { self.store.place("object3d-make-multiview", nil) }
}

/// Make Views…: which model draws the side views, and which sides.
@Component
public final class Object3DMakeViewsForm: SingleChildElement {
    @Bindable let ws: Object3DWorkspaceModel
    let store: Objects3DStore

    public init(store: Objects3DStore) {
        self.ws = store.workspace
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 12) {
            Text("Make views").font(Theme.current.typography.headline)
            HStack(spacing: 8) {
                Text("Model").font(Theme.current.typography.callout).foregroundColor(.secondaryLabel).frame(width: 60, alignment: .leading)
                Menu(self.ws.viewsMethodTitle, items: self.methodItems).help("The model that draws the views")
                Spacer()
            }
            HStack(spacing: 10) {
                Toggle("Front", isOn: $ws.viewsFront)
                Toggle("Left", isOn: $ws.viewsLeft)
                Toggle("Back", isOn: $ws.viewsBack)
                Toggle("Right", isOn: $ws.viewsRight)
            }
            Text("From the chosen concept (or the first reference).")
                .font(Theme.current.typography.footnote)
                .foregroundColor(.secondaryLabel)
            HStack {
                Spacer()
                Button("Make") { self.store.request(.makeViews) }
                    .buttonStyle(.borderedProminent)
                    .disabled(self.ws.busy || !(self.ws.viewsFront || self.ws.viewsLeft || self.ws.viewsBack || self.ws.viewsRight))
                    .help("Shows what it costs first")
            }
        }
        .padding(16)
        .frame(width: 300)
    }

    func methodItems() -> [UIElement] {
        let ws = self.ws, store = self.store, current = self.ws.viewsMethod
        return [("qwen", "Qwen Edit"), ("h3-image", "H3 Image"), ("mv-adapter", "MV-Adapter")].map { key, title in
            MenuItem(title, checked: key == current) {
                ws.viewsMethod = key
                store.request(.fieldsChanged)
            }
        }
    }
}
