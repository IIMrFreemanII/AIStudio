import AIStudioLibrary
import AppKit
import MGDesign
import MLXDiffusionCore
import Render3D
import Retopo
import RetopoIO
import SwiftUI
import UniformTypeIdentifiers
import simd
import Viewer3D

/// File helpers shared by the viewer and the panel.
@MainActor
package enum Object3DFiles {
    package static func isImage(_ url: URL) -> Bool {
        UTType(filenameExtension: url.pathExtension.lowercased())?.conforms(to: .image) ?? false
    }

    package static func isGLB(_ url: URL) -> Bool { url.pathExtension.lowercased() == "glb" }

    package static func pickImages(multiple: Bool) -> [URL] {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = multiple
        panel.canChooseDirectories = false
        return panel.runModal() == .OK ? panel.urls : []
    }

    package static func pickGLB() -> URL? {
        let panel = NSOpenPanel()
        if let t = UTType(filenameExtension: "glb") { panel.allowedContentTypes = [t] }
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        return panel.runModal() == .OK ? panel.url : nil
    }

    package static func exportGLB(_ model: Objects3DModel, _ doc: Object3DDocument, version: Int) {
        let panel = NSSavePanel()
        if let t = UTType(filenameExtension: "glb") { panel.allowedContentTypes = [t] }
        panel.nameFieldStringValue = "\(doc.project.name) v\(version).glb"
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        do { try model.exportGLB(doc, version: version, to: dest) }
        catch { doc.error = "Couldn't export: \(error.localizedDescription)" }
    }

    /// Writes the version as an OBJ (with its MTL and textures) where the user picks; a remeshed version keeps real quads.
    package static func exportOBJ(_ model: Objects3DModel, _ doc: Object3DDocument, version: Int) {
        guard let v = doc.project.versions.first(where: { $0.number == version }) else { return }
        let panel = NSSavePanel()
        if let t = UTType(filenameExtension: "obj") { panel.allowedContentTypes = [t] }
        panel.nameFieldStringValue = "\(doc.project.name) v\(version).obj"
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        do { _ = try Model3DOBJ.write(glb: doc.glbURL(v), to: dest) }
        catch { doc.error = "Couldn't export: \(error.localizedDescription)" }
    }

    package static func reveal(_ url: URL) { NSWorkspace.shared.activateFileViewerSelecting([url]) }

    /// Dropped files: pictures become concepts (the last is chosen), a .glb is imported; `asReferences` makes pictures references.
    package static func handleDrop(_ providers: [NSItemProvider], model: Objects3DModel, doc: Object3DDocument, asReferences: Bool = false) -> Bool {
        for provider in providers {
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                Task { @MainActor in
                    if isImage(url) {
                        if asReferences { model.addReferences([url], to: doc) } else { model.addConcept(url, to: doc) }
                    } else if isGLB(url), !asReferences {
                        model.importModel(url, into: doc)
                    }
                }
            }
        }
        return !providers.isEmpty
    }
}

/// The centre of the workspace: view tools, the model (or two to compare), pins and the version's caption.
package struct Object3DViewer: View {
    @Environment(Objects3DModel.self) private var model
    @Bindable package var doc: Object3DDocument
    @Binding package var editingPin: UUID?
    package init(doc: Object3DDocument, editingPin: Binding<UUID?>) { self.doc = doc; _editingPin = editingPin }
    @State private var showAdjust = false
    @State private var showQuads = false
    @State private var dropTargeted = false
    @State private var confirmClear = false
    @State private var confirmClearDetail = false
    @State private var confirmDiscard = false
    /// Ray-tracing refinement of the main viewer (done, target); nil when finished.
    @State private var refine: (done: Int, target: Int)?

    private var current: Object3DVersion? { doc.project.currentVersion }
    private var compare: Object3DVersion? {
        guard let n = doc.compareWith, n != current?.number else { return nil }
        return doc.project.version(n)
    }

    package var body: some View {
        VStack(spacing: 0) {
            if current != nil {
                toolbar
                MGDivider()
            }
            ZStack {
                if let v = current { viewer(v) } else { empty }
                if dropTargeted {
                    RoundedRectangle(cornerRadius: MGRadius.lg, style: .continuous)
                        .stroke(MG.accent, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                        .background(MG.accent.opacity(0.06))
                        .padding(8).allowsHitTesting(false)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if let v = current { caption(v) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
            Object3DFiles.handleDrop(providers, model: model, doc: doc)
        }
        .confirmationDialog("Remove all guide loops from this version?", isPresented: $confirmClear) {
            Button("Remove \(guideCount)", role: .destructive) { model.clearGuides(doc) }
        }
        .confirmationDialog("Remove all detail stamps from this version?", isPresented: $confirmClearDetail) {
            Button("Remove \(detailCount)", role: .destructive) { model.clearDetail(doc) }
        }
        .confirmationDialog("Discard \(doc.retopo?.session.edits ?? 0) unsaved edits?", isPresented: $confirmDiscard) {
            Button("Discard", role: .destructive) { doc.retopoMode = false }
        }
    }

    private var detailCount: Int { current.map { doc.project.density(of: $0.number).count } ?? 0 }
    private var guideCount: Int { current.map { doc.project.guides(of: $0.number).count } ?? 0 }

    // MARK: toolbar

    /// Two groups: how it's shown (mode, material views, lighting) and what to do with it (mesh tools, pins, compare,
    /// export). One row when the pane is wide enough, else the second group wraps to its own row (no sideways scrolling).
    private var toolbar: some View {
        MGFlowLayout(spacing: 8) {
            HStack(spacing: 8) {
                MGSegmentedPicker(selection: $doc.viewMode, options: Model3DViewMode.main.map { ($0, $0.title) })
                    .frame(width: 380)
                Model3DInspectMenu(mode: $doc.viewMode)
                Model3DLightingMenu(lighting: $doc.lighting)
            }
            HStack(spacing: 8) {
                Button("Adjust…") { showAdjust.toggle() }
                    .buttonStyle(.mg(.bordered))
                    .disabled(doc.isBusy)
                    .mgHelp("Change the size, rotation, pivot or number of faces: makes a new version")
                    .mgPopover(isPresented: $showAdjust, size: CGSize(width: 300, height: 372)) {
                        if let v = current {
                            Object3DAdjustForm(doc: doc, version: v) { showAdjust = false }.environment(model)
                        }
                    }
                    .mgTestAnchor("object3d-adjust")
                Button("Quads…") { showQuads.toggle() }
                    .buttonStyle(.mg(.bordered))
                    .disabled(doc.isBusy)
                    .mgHelp("Remesh into clean quads on this Mac with the texture baked across: makes a new version")
                    .mgPopover(isPresented: $showQuads, size: CGSize(width: 300, height: 640)) {
                        if let v = current {
                            Object3DQuadsForm(doc: doc, version: v) { showQuads = false }.environment(model)
                        }
                    }
                    .mgTestAnchor("object3d-quads")
                MGMenuButton(kind: .bordered) {
                    MGMenuItem.button("Bottom Centre") { quick("bottom") }
                    MGMenuItem.button("On the Ground") { quick("ground") }
                    MGMenuItem.button("Centre") { quick("center") }
                } label: {
                    menuLabel("Pivot")
                }
                .disabled(doc.isBusy)
                .mgHelp("Move the model's pivot (bottom centre: it stands on the ground at the origin); makes a new version")
                Button { doc.pinMode.toggle() } label: { Label("Pin", systemImage: "mappin.and.ellipse") }
                .buttonStyle(.mg(doc.pinMode ? .prominent : .bordered))
                .mgHelp("Click the model to pin a note on a spot")
                .mgTestAnchor("object3d-pin-toggle")
                Button { doc.guideMode.toggle() } label: {
                    Label("Loops", systemImage: "point.topleft.down.to.point.bottomright.curvepath")
                }
                .buttonStyle(.mg(doc.guideMode ? .prominent : .bordered))
                .mgHelp("Click the model to draw guide loops the quad remesh follows, or find face and body loops")
                .mgTestAnchor("object3d-loops-toggle")
                Button { doc.detailMode.toggle() } label: { Label("Detail", systemImage: "circle.grid.3x3") }
                .buttonStyle(.mg(doc.detailMode ? .prominent : .bordered))
                .mgHelp("Paint where the quad remesh puts more or fewer quads")
                .mgTestAnchor("object3d-detail-toggle")
                Button { doc.retopoMode.toggle() } label: { Label("Retopo", systemImage: "square.grid.3x3") }
                .buttonStyle(.mg(doc.retopoMode ? .prominent : .bordered))
                .mgHelp("Edit the quads by hand on top of the model: move, merge and delete vertices, then save a version")
                .mgTestAnchor("object3d-retopo-toggle")
                compareMenu
                exportMenu
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func menuLabel(_ title: String) -> some View {
        HStack(spacing: 6) {
            Text(title)
            Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold)).foregroundStyle(MG.secondaryLabel)
        }
    }

    /// GLB, OBJ (real quads for a remeshed version) and Show in Finder for the shown version.
    private var exportMenu: some View {
        MGMenuButton(kind: .bordered) {
            MGMenuItem.button("Export GLB…") { if let v = current { Object3DFiles.exportGLB(model, doc, version: v.number) } }
            MGMenuItem.button("Export OBJ…") { if let v = current { Object3DFiles.exportOBJ(model, doc, version: v.number) } }
            MGMenuItem.divider
            MGMenuItem.button("Show in Finder") { if let v = current { Object3DFiles.reveal(doc.glbURL(v)) } }
        } label: {
            menuLabel("Export")
        }
        .disabled(current == nil)
        .mgHelp("Export the shown version as GLB, or as OBJ with its material and textures (a remeshed version keeps real quads), or show its files in Finder")
        .mgTestAnchor("object3d-export")
    }

    private func quick(_ pivot: String) {
        var a = Object3DAdjust()
        a.pivot = pivot
        model.adjust(doc, a)
    }

    private var compareMenu: some View {
        MGMenuButton(kind: .bordered) {
            MGMenuItem.button("Off", checked: compare == nil) { doc.compareWith = nil }
            let others = doc.project.versions.filter { $0.number != current?.number }
            if !others.isEmpty { MGMenuItem.divider }
            for v in others {
                MGMenuItem.button("v\(v.number) · \(v.note)", checked: doc.compareWith == v.number) { doc.compareWith = v.number }
            }
        } label: {
            HStack(spacing: 6) {
                Text(compare.map { "Compare v\($0.number)" } ?? "Compare")
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold)).foregroundStyle(MG.secondaryLabel)
            }
        }
        .mgHelp("Show another version beside this one")
        .mgTestAnchor("object3d-compare")
    }

    // MARK: models

    @ViewBuilder private func viewer(_ v: Object3DVersion) -> some View {
        if hasModel(v) {
            HStack(spacing: 0) {
                host(v, anchor: "object3d-viewer", picking: true)
                if let other = compare {
                    MGDivider(vertical: true)
                    if hasModel(other) {
                        host(other, anchor: "object3d-viewer-compare", picking: false)
                    } else {
                        MGEmptyState(symbol: "cube", title: "Couldn't find v\(other.number)'s model file")
                    }
                }
            }
        } else {
            MGEmptyState(symbol: "cube", title: "Couldn't find this version's model file",
                         message: "The model can't be shown without its GLB or USDZ. Adjust it once (for example Pivot to Bottom) and the server writes them.")
                .mgTestAnchor("object3d-viewer")
        }
    }

    /// The version has a GLB on disk to show.
    private func hasModel(_ v: Object3DVersion) -> Bool {
        FileManager.default.fileExists(atPath: doc.glbURL(v).path)
    }

    private func pickHandler() -> ((SIMD3<Float>, SIMD3<Float>) -> Void)? {
        if doc.guideMode {
            return { p, _ in
                // A click near the first point of a draft of 3 or more closes the loop.
                if doc.guideDraft.count >= 3, let glb = current.map({ doc.glbURL($0) }),
                   let bounds = Model3DLiveCache.cached(glb)?.bounds,
                   simd_distance(p, doc.guideDraft[0]) <= 2 * Marker3D.defaultRadius(boundsRadius: bounds.radius) {
                    commitDraft(closed: true)
                } else {
                    doc.guideDraft.append(p)
                    doc.guideStatus = nil
                }
            }
        }
        if doc.detailMode {
            return { p, _ in
                guard let glb = current.map({ doc.glbURL($0) }), let bounds = Model3DLiveCache.cached(glb)?.bounds else { return }
                model.addDetail(at: p, radius: doc.detailSize * bounds.radius, factor: doc.detailMore ? 4 : 0.25, to: doc)
            }
        }
        guard doc.pinMode else { return nil }
        return { p, n in
            let position: [Double] = [Double(p.x), Double(p.y), Double(p.z)]
            let normal: [Double] = [Double(n.x), Double(n.y), Double(n.z)]
            editingPin = model.addPin(position: position, normal: normal, to: doc)
        }
    }

    private func host(_ v: Object3DVersion, anchor: String, picking: Bool) -> some View {
        // Only the main viewer reports refinement (Compare's second viewer doesn't).
        let report: ((Int, Int) -> Void)? = picking ? { done, target in
            let next: (done: Int, target: Int)? = done < target ? (done, target) : nil
            if refine?.done != next?.done || refine?.target != next?.target { refine = next }
        } : nil
        // In retopology the sculpt is shown under the cage.
        let retopo = picking && doc.retopoMode ? doc.retopo : nil
        let v = retopo.flatMap { doc.project.version($0.sculpt) } ?? v
        let label = compare == nil && picking ? "v\(v.number)" : "v\(v.number) · \(v.note)"
        let showHint = picking && doc.pinMode
        return ZStack(alignment: .top) {
            Object3DSceneHost(glb: doc.glbURL(v), mode: doc.viewMode, lighting: doc.lighting,
                              lines: retopo?.lines ?? Lines3D(), extraMarkers: retopo?.markers ?? [],
                              edit: retopo != nil ? doc.retopoHooks() : nil,
                              pins: picking ? v.pins : [],
                              // guides only while drawing them: elsewhere they would hide the model and its wireframe
                              guides: picking && doc.guideMode ? (v.guides ?? GuideCurves()) : GuideCurves(),
                              guideDraft: picking ? doc.guideDraft : [],
                              density: picking && doc.detailMode ? (v.density ?? DensityPaint()) : DensityPaint(), onPick: picking ? pickHandler() : nil,
                              onAccumulation: report, handle: picking ? doc.viewHandle : nil)
            HStack {
                chip(label)
                Spacer()
                if showHint { chip("Click a spot on the model", accent: true) }
            }
            .padding(10).allowsHitTesting(false)
            if picking && doc.guideMode {
                VStack { Spacer(); guideBar }.padding(10)
            }
            if picking && doc.detailMode {
                VStack { Spacer(); detailBar }.padding(10)
            }
            if picking && doc.retopoMode {
                VStack { Spacer(); Object3DRetopoBar(doc: doc, confirmDiscard: $confirmDiscard) }.padding(10)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .mgTestAnchor(anchor)
    }

    // MARK: guide loops

    private func commitDraft(closed: Bool) {
        model.addGuide(doc.guideDraft, closed: closed, to: doc)
        doc.guideDraft = []
    }

    /// The bar over the bottom of the viewer while drawing guide loops.
    private var guideBar: some View {
        let n = doc.guideDraft.count
        return HStack(spacing: 8) {
            if doc.findingLoops {
                ProgressView().controlSize(.small)
                Text("Finding loops…").font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
            } else {
                Text(doc.guideStatus ?? "Click the model to draw a loop · \(n) point\(n == 1 ? "" : "s")")
                    .font(.mgFootnote).foregroundStyle(MG.secondaryLabel).lineLimit(1)
            }
            Spacer(minLength: 8)
            Button("Undo") { doc.guideDraft.removeLast() }
                .keyboardShortcut("z", modifiers: .command)
                .disabled(n == 0)
            Button("Close loop") { commitDraft(closed: true) }.disabled(n < 3)
            Button("End curve") { commitDraft(closed: false) }.disabled(n < 2)
            Button("Find character loops") {
                doc.guideStatus = nil
                Task { @MainActor in
                    do {
                        let found = try await model.findLoops(doc)
                        doc.guideStatus = found.summary
                    } catch { doc.error = error.localizedDescription }
                }
            }
            .disabled(doc.findingLoops || doc.isBusy)
            Button("Clear") { if guideCount > 0 { confirmClear = true } }.disabled(guideCount == 0 && n == 0)
            Button("Done") { doc.guideMode = false }.keyboardShortcut(.cancelAction)
        }
        .buttonStyle(.mg(.bordered))
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: MGRadius.md, style: .continuous).fill(MG.barOverContent))
    }

    // MARK: detail stamps

    private static let detailSizes: [(Float, String)] = [(0.05, "Small"), (0.08, "Medium"), (0.15, "Large")]

    /// The bar over the bottom of the viewer while painting detail.
    private var detailBar: some View {
        let n = detailCount
        return HStack(spacing: 8) {
            Text("Click to add detail · \(n) stamp\(n == 1 ? "" : "s")")
                .font(.mgFootnote).foregroundStyle(MG.secondaryLabel).lineLimit(1)
            Spacer(minLength: 8)
            MGSegmentedPicker(selection: Bindable(doc).detailMore, options: [(true, "More"), (false, "Less")]).frame(width: 110)
            MGSegmentedPicker(selection: Bindable(doc).detailSize, options: Self.detailSizes.map { ($0.0, $0.1) }).frame(width: 190)
            Button("Undo") { model.undoDetail(doc) }
                .keyboardShortcut("z", modifiers: .command)
                .disabled(n == 0)
            Button("Clear") { if n > 0 { confirmClearDetail = true } }.disabled(n == 0)
            Button("Done") { doc.detailMode = false }.keyboardShortcut(.cancelAction)
        }
        .buttonStyle(.mg(.bordered))
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: MGRadius.md, style: .continuous).fill(MG.barOverContent))
    }

    private func chip(_ text: String, accent: Bool = false) -> some View {
        Text(text).font(.mgFootnote).lineLimit(1)
            .foregroundStyle(accent ? MG.accentForeground : MG.secondaryLabel)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(Capsule().fill(accent ? MG.accent : MG.barOverContent))
    }

    private func caption(_ v: Object3DVersion) -> some View {
        var parts = ["v\(v.number)"]
        if !v.note.isEmpty { parts.append(v.note) }
        if let q = v.quads { parts.append("\(q.formatted()) quads") }
        else if let f = v.faces { parts.append("\(f.formatted()) faces") }
        if let s = Object3DFormat.sizeCM(v) { parts.append(s) }
        if let refine { parts.append("ray tracing \(refine.done)/\(refine.target)") }
        return Text(parts.joined(separator: " · "))
            .font(.mgCallout).foregroundStyle(MG.secondaryLabel).lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14).padding(.vertical, 7)
            .overlay(alignment: .top) { MGDivider() }
    }

    // MARK: empty

    private var empty: some View {
        VStack(spacing: 12) {
            Image(systemName: "cube.transparent").font(.system(size: 44, weight: .light)).foregroundStyle(MG.tertiaryLabel)
            Text("Drop a picture to model it, or a .glb to start from").font(.mgTitle3).multilineTextAlignment(.center)
            Text("A concept becomes a textured model; a GLB lands as the first version.")
                .font(.mgCallout).foregroundStyle(MG.secondaryLabel)
            HStack(spacing: 8) {
                Button("Add Picture…") {
                    let urls = Object3DFiles.pickImages(multiple: true)
                    for u in urls { model.addConcept(u, to: doc) }
                }
                .buttonStyle(.mg(.bordered))
                Button("Import GLB…") { if let u = Object3DFiles.pickGLB() { model.importModel(u, into: doc) } }
                    .buttonStyle(.mg(.bordered))
                if doc.project.concept != nil || !doc.project.references.isEmpty {
                    Object3DMakeButton(doc: doc, retexture: false, anchor: "object3d-make-empty", prominent: true)
                }
            }
        }
        .padding(28)
        .frame(maxWidth: 520)
        .background(RoundedRectangle(cornerRadius: MGRadius.lg, style: .continuous)
            .stroke(MG.border, style: StrokeStyle(lineWidth: 1, dash: [6, 4])))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .mgTestAnchor("object3d-empty")
    }
}

/// Number formats for versions.
package enum Object3DFormat {
    /// "32 × 120 × 28 cm" (width × height × depth), nil without a size.
    package static func sizeCM(_ v: Object3DVersion) -> String? {
        guard let s = v.size, s.count == 3 else { return nil }
        func n(_ m: Double) -> String {
            let cm = (m * 100 * 10).rounded() / 10
            return cm == cm.rounded() ? String(Int(cm)) : String(format: "%.1f", cm)
        }
        return "\(n(s[0])) × \(n(s[1])) × \(n(s[2])) cm"
    }
}

/// One viewer: the live Metal one on the version's GLB (loaded off the main thread, cached); a message without a
/// Metal 4 GPU. Reloads when the URL changes.
package struct Object3DSceneHost: View {
    package let glb: URL
    package let mode: Model3DViewMode
    package let lighting: Model3DLighting
    package var lines = Lines3D()
    package var extraMarkers: [Marker3D] = []
    package var edit: Model3DEditHooks? = nil
    package var pins: [Object3DPin] = []
    package var guides = GuideCurves()
    package var guideDraft: [SIMD3<Float>] = []
    package var density = DensityPaint()
    package var onPick: ((SIMD3<Float>, SIMD3<Float>) -> Void)?
    package var onAccumulation: ((Int, Int) -> Void)? = nil
    package var handle: Model3DViewHandle? = nil
    @State private var live: LiveModel3D?
    @State private var loading = true

    package var body: some View {
        ZStack {
            if let live {
                Model3DLiveView(model: live, mode: mode, pins: pins, guides: guides, guideDraft: guideDraft, density: density, onPick: onPick, handle: handle, lighting: lighting,
                                lines: lines, extraMarkers: extraMarkers, edit: edit, onAccumulation: onAccumulation)
            } else if RenderDevice.shared == nil {
                MGEmptyState(symbol: "exclamationmark.triangle", title: "3D needs Apple silicon",
                             message: Model3DOffscreen.unsupported)
            }
            if loading && RenderDevice.shared != nil { ProgressView().controlSize(.small) }
            if !loading && live == nil && RenderDevice.shared != nil {
                MGEmptyState(symbol: "exclamationmark.triangle", title: "Couldn't load the model",
                             message: "\(glb.lastPathComponent) can't be read.")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: glb) {
            loading = true
            live = nil
            if RenderDevice.shared != nil, FileManager.default.fileExists(atPath: glb.path) {
                live = await Model3DLiveCache.load(glb)
            }
            loading = false
        }
    }
}

/// The Adjust popover: only what the user changed goes into the new version.
package struct Object3DAdjustForm: View {
    package let doc: Object3DDocument
    package let version: Object3DVersion
    package let done: () -> Void
    @Environment(Objects3DModel.self) private var model
    @State private var axis = "height"
    @State private var cm: Double
    @State private var rotate: [Double] = [0, 0, 0]
    @State private var pivot = "keep"
    @State private var faces: Int

    package init(doc: Object3DDocument, version: Object3DVersion, done: @escaping () -> Void) {
        self.doc = doc
        self.version = version
        self.done = done
        _cm = State(initialValue: Self.currentCM(version, "height"))
        _faces = State(initialValue: version.faces ?? 0)
    }

    private static func currentCM(_ v: Object3DVersion, _ axis: String) -> Double {
        guard let s = v.size, s.count == 3 else { return 0 }
        let m: Double
        switch axis {
        case "width": m = s[0]
        case "depth": m = s[2]
        case "longest": m = s.max() ?? 0
        default: m = s[1]
        }
        return (m * 100 * 10).rounded() / 10
    }

    private var adjust: Object3DAdjust {
        var a = Object3DAdjust()
        a.rotate = rotate
        let now = Self.currentCM(version, axis)
        if cm > 0, abs(cm - now) >= 0.1 { a.size = cm / 100; a.sizeAxis = axis }
        a.pivot = pivot
        if faces > 0, faces < (version.faces ?? Int.max) { a.faces = faces }
        return a
    }

    private let axisTitles = ["height": "Height", "width": "Width", "depth": "Depth", "longest": "Longest"]
    private let pivotTitles = [("keep", "Keep"), ("bottom", "Bottom centre"), ("center", "Centre"), ("ground", "On the ground")]

    package var body: some View {
        let a = adjust
        VStack(alignment: .leading, spacing: 12) {
            Text("Adjust").font(.mgHeadline)
            row("Size") {
                TextField("", value: $cm, format: .number.precision(.fractionLength(0...1)))
                    .textFieldStyle(MGTextFieldStyle()).frame(width: 70)
                Text("cm").foregroundStyle(MG.secondaryLabel)
                MGMenuButton(kind: .bordered) {
                    for key in ["height", "width", "depth", "longest"] {
                        MGMenuItem.button(axisTitles[key] ?? key, checked: key == axis) {
                            axis = key
                            cm = Self.currentCM(version, key)
                        }
                    }
                } label: { Text(axisTitles[axis] ?? axis).frame(width: 64, alignment: .leading) }
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("Rotate").font(.mgCallout).foregroundStyle(MG.secondaryLabel)
                ForEach(0..<3, id: \.self) { i in
                    HStack(spacing: 8) {
                        Text(["X", "Y", "Z"][i]).frame(width: 16, alignment: .leading)
                        Button("−90") { rotate[i] -= 90 }.buttonStyle(.mg(.bordered))
                        Button("+90") { rotate[i] += 90 }.buttonStyle(.mg(.bordered))
                        Text("\(Int(rotate[i]))°").font(.mgCallout).foregroundStyle(MG.secondaryLabel)
                        Spacer()
                        if rotate[i] != 0 {
                            Button { rotate[i] = 0 } label: { Image(systemName: "arrow.uturn.backward") }
                                .buttonStyle(.mg(.icon)).mgHelp("Reset")
                        }
                    }
                }
            }
            row("Pivot") {
                MGMenuButton(kind: .bordered) {
                    for (key, title) in pivotTitles { MGMenuItem.button(title, checked: key == pivot) { pivot = key } }
                } label: { Text(pivotTitles.first { $0.0 == pivot }?.1 ?? "Keep").frame(width: 110, alignment: .leading) }
            }
            row("Faces") {
                TextField("", value: $faces, format: .number.grouping(.never))
                    .textFieldStyle(MGTextFieldStyle()).frame(width: 90)
                Text("fewer than \((version.faces ?? 0).formatted())").font(.mgFootnote).foregroundStyle(MG.tertiaryLabel)
            }
            Text(a.isEmpty ? "Nothing changed yet." : a.summary)
                .font(.mgCallout).foregroundStyle(MG.secondaryLabel).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            HStack {
                Spacer()
                Button("Apply") { model.adjust(doc, a); done() }
                    .buttonStyle(.mg(.prominent))
                    .disabled(a.isEmpty || doc.isBusy)
            }
        }
        .padding(16)
    }

    private func row<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        HStack(spacing: 8) {
            Text(title).font(.mgCallout).foregroundStyle(MG.secondaryLabel).frame(width: 44, alignment: .leading)
            content()
            Spacer(minLength: 0)
        }
    }
}

/// The Quads popover: remeshes the shown version into clean quads with our own retopology on this Mac.
package struct Object3DQuadsForm: View {
    package let doc: Object3DDocument
    package let version: Object3DVersion
    package let done: () -> Void
    @Environment(Objects3DModel.self) private var model
    @State private var settings = RetopoSettings()

    private static let targets = [1_000, 2_000, 5_000, 10_000, 20_000]
    private static let symmetries: [(SymmetryChoice, String, String)] = [
        (.off, "Off", "Off"), (.auto, "Auto", "Auto"), (.x, "X (left–right)", "X"),
        (.y, "Y (top–bottom)", "Y"), (.z, "Z (front–back)", "Z"),
    ]

    package var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Quads").font(.mgHeadline)
            HStack(spacing: 8) {
                Text("Target").font(.mgCallout).foregroundStyle(MG.secondaryLabel).frame(width: 64, alignment: .leading)
                MGMenuButton(kind: .bordered) {
                    for t in Self.targets {
                        MGMenuItem.button(t.formatted(), checked: t == settings.targetQuads) { settings.targetQuads = t }
                    }
                } label: { Text(settings.targetQuads.formatted()).frame(width: 60, alignment: .leading) }
                TextField("", value: $settings.targetQuads, format: .number.grouping(.never))
                    .textFieldStyle(MGTextFieldStyle()).frame(width: 70)
                Spacer(minLength: 0)
            }
            HStack(spacing: 8) {
                Text("Symmetry").font(.mgCallout).foregroundStyle(MG.secondaryLabel).frame(width: 64, alignment: .leading)
                MGMenuButton(kind: .bordered) {
                    for (choice, title, _) in Self.symmetries {
                        MGMenuItem.button(title, checked: choice == settings.symmetry) { settings.symmetry = choice }
                    }
                } label: {
                    Text(Self.symmetries.first { $0.0 == settings.symmetry }?.2 ?? "Off").frame(width: 60, alignment: .leading)
                }
                Spacer(minLength: 0)
            }
            Toggle("Keep sharp edges", isOn: $settings.sharpEdges)
            Toggle("Hard surface", isOn: $settings.hardSurface)
                .mgHelp("Quad edge loops follow the creases and hard edges stay sharp in shading: for props, weapons, vehicles, furniture")
            Toggle("Support loops", isOn: $settings.supportLoops)
                .disabled(!settings.hardSurface)
                .padding(.leading, 18)
                .mgHelp("An extra edge loop beside each crease on both sides, so the edges stay sharp when the model is subdivided (Hard surface only)")
            Toggle("Triangles", isOn: $settings.triangles)
                .mgHelp("Export plain triangles (each quad split along its shorter diagonal) for game engines; the quad structure is not kept")
            Toggle("Bake a normal map", isOn: $settings.normalMap)
                .mgHelp("Puts the small details the quads can't hold back as shading")
            HStack(spacing: 8) {
                Text("Loops").font(.mgCallout).foregroundStyle(MG.secondaryLabel).frame(width: 64, alignment: .leading)
                let n = doc.project.guides(of: version.number).count
                Text(n == 0 ? "No guide loops" : "\(n) guide loop\(n == 1 ? "" : "s")").font(.mgCallout)
                Spacer(minLength: 0)
                Button("Draw…") { doc.guideMode = true; done() }.buttonStyle(.mg(.bordered))
                    .mgHelp("Draw loops on the model that the quad edges follow")
            }
            Toggle("Find face and body loops", isOn: $settings.characterLoops)
                .mgHelp("Finds eyes, mouth, folds, neck, shoulders, elbows and knees on a character and follows them")
            if settings.characterLoops {
                Text("Also puts about 4× the quads on the face so its loops fit")
                    .font(.mgFootnote).foregroundStyle(MG.tertiaryLabel)
            }
            HStack(spacing: 8) {
                Text("Adaptive").font(.mgCallout).foregroundStyle(MG.secondaryLabel).frame(width: 64, alignment: .leading)
                MGSegmentedPicker(selection: $settings.adaptive, options: [(Float(0), "Off"), (0.4, "Some"), (0.8, "Strong")])
                Spacer(minLength: 0)
            }
            .mgHelp("Smaller quads where the surface curves and on thin parts, larger on flat areas; the total stays the same")
            HStack(spacing: 8) {
                Text("Layout").font(.mgCallout).foregroundStyle(MG.secondaryLabel).frame(width: 64, alignment: .leading)
                MGSegmentedPicker(selection: $settings.layout, options: [(RemeshLayout.field, "Even"), (.patches, "Patches (beta)")])
                Spacer(minLength: 0)
            }
            .mgHelp("Patches: long clean edge loops and poles only where the shape needs them (beta; falls back to Even when the model can't be split into four-sided patches)")
            HStack(spacing: 8) {
                Text("Detail").font(.mgCallout).foregroundStyle(MG.secondaryLabel).frame(width: 64, alignment: .leading)
                let d = doc.project.density(of: version.number).count
                Text("\(d) detail stamp\(d == 1 ? "" : "s")").font(.mgCallout)
                Spacer(minLength: 0)
                Button("Paint…") { doc.detailMode = true; done() }.buttonStyle(.mg(.bordered))
                    .mgHelp("Paint where the quads should be smaller or larger")
            }
            Text("Runs on this Mac in a few seconds, free. Below about 5,000 quads small details move into the normal map and very thin parts can be lost. Symmetry remeshes one half and mirrors it. The GLB stores each quad as two triangles; Export OBJ keeps real quads.")
                .font(.mgFootnote).foregroundStyle(MG.tertiaryLabel).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            HStack {
                Spacer()
                Button("Remesh") { model.remesh(doc, settings); done() }
                    .buttonStyle(.mg(.prominent))
                    .disabled(doc.isBusy || !RetopoSettings.quadRange.contains(settings.targetQuads))
            }
        }
        .padding(16)
    }
}
