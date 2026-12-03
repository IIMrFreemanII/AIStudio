import AIStudioLibrary
import AppKit
import Render3D
import Retopo
import SwiftUI
import simd

/// An open manual retopology: the cage session, what it snaps to, and the cached overlay. Plain data; the overlay is
/// rebuilt by `refresh()` after every change, never in a view body.
struct RetopoState {
    var session: CageSession
    /// The version shown and snapped to (the sculpt).
    var sculpt: Int
    /// The version the cage came from; nil when started empty. A saved version becomes the new base.
    var base: Int?
    var surface: SurfaceIndex?
    var xray = false
    /// The sculpt's bounding sphere: marker normals point away from `center`.
    var center = SIMD3<Float>.zero
    var radius: Float = 1
    // The cached overlay.
    var lines = Lines3D()
    var markers: [Marker3D] = []
    var stats = CageStats()
    // Drag scratch, reused across events.
    var grabbed: Int32?
    var grabIndex = 0
    var grabStart = SIMD3<Float>.zero
    var dragIDs: [Int32] = []
    var dragStart: [Float] = []
    var dragPoints: [Float] = []
    var moved = false

    init(session: CageSession, sculpt: Int, base: Int?, surface: SurfaceIndex?) {
        self.session = session
        self.sculpt = sculpt
        self.base = base
        self.surface = surface
    }

    static func linear(_ color: NSColor, alpha: Float = 1) -> SIMD4<Float> {
        let space = NSColorSpace(cgColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!)!
        let c = color.usingColorSpace(space) ?? color
        return SIMD4(Float(c.redComponent), Float(c.greenComponent), Float(c.blueComponent), alpha)
    }
    private static let edgeColors: [UInt32] = [
        Lines3D.rgba8(linear(.systemBlue, alpha: 0.9)),   // normal
        Lines3D.rgba8(linear(.systemOrange)),              // boundary
        Lines3D.rgba8(linear(.systemYellow)),              // selected
    ]
    private static let vertexColors: [SIMD4<Float>] = [linear(.systemBlue), linear(.systemRed), linear(.systemYellow)]
    private static let vertexScales: [Float] = [0.18, 0.3, 0.4]

    /// Rebuilds the lines, markers and stats from the session.
    mutating func refresh() {
        let (pos, kinds) = CageOverlay.edges(session)
        var colors = [UInt32]()
        colors.reserveCapacity(kinds.count)
        for k in kinds { colors.append(Self.edgeColors[Int(min(k, 2))]) }
        lines = Lines3D(positions: pos, colors: colors, width: 1.5, xray: xray)

        let vk = CageOverlay.vertices(session)
        let p = session.cage.positions
        var out = [Marker3D]()
        out.reserveCapacity(vk.count)
        for v in 0..<vk.count {
            let q = SIMD3(p[v * 3], p[v * 3 + 1], p[v * 3 + 2])
            let d = q - center
            let len = simd_length(d)
            let k = Int(min(vk[v], 2))
            out.append(Marker3D(position: q, normal: len > 1e-9 ? d / len : SIMD3(0, 1, 0),
                                color: Self.vertexColors[k], scale: Self.vertexScales[k]))
        }
        markers = out
        stats = session.stats
    }

    /// Selected count in the current mode.
    var selectedCount: Int {
        session.mode == .vertices ? session.selectedVertices.reduce(0) { $0 + ($1 ? 1 : 0) }
                                  : session.selectedFaces.reduce(0) { $0 + ($1 ? 1 : 0) }
    }
}

// MARK: actions and interaction

extension Object3DDocument {
    /// Runs a change on the open retopology in place (no copy of the cage) and rebuilds the overlay.
    private func editRetopo(refresh: Bool = true, _ body: (inout RetopoState) -> Void) {
        guard retopo != nil else { return }
        body(&retopo!)
        if refresh { retopo!.refresh() }
    }

    func retopoSetMode(_ mode: CageSelectMode) {
        editRetopo { $0.session.mode = mode; $0.session.clearSelection() }
    }
    func retopoToggleXray() { editRetopo { $0.xray.toggle() } }
    func retopoDelete() { editRetopo { $0.session.deleteSelection() } }
    func retopoMerge() { editRetopo { $0.session.mergeSelection(surface: $0.surface) } }
    func retopoUndo() { editRetopo { $0.session.undo() } }
    func retopoRedo() { editRetopo { $0.session.redo() } }

    /// Merge needs two or more selected vertices in vertices mode.
    var retopoCanMerge: Bool {
        guard let r = retopo, r.session.mode == .vertices else { return false }
        return r.selectedCount >= 2
    }

    /// Is the cage point visible from the camera (x-ray: always)? Casts toward it and compares with the surface hit.
    private func retopoVisible(_ p: SIMD3<Float>) -> Bool {
        guard let r = retopo else { return false }
        if r.xray { return true }
        guard let cam = viewHandle.cameraPosition, let picking = viewHandle.view?.picking else { return true }
        let d = p - cam
        let dist = simd_length(d)
        if dist < 1e-9 { return true }
        guard let hit = picking.intersect(origin: cam, direction: d / dist) else { return true }
        return hit.distance >= dist - 0.01 * r.radius
    }

    /// The edit gestures of the viewer in retopology mode.
    func retopoHooks() -> Model3DEditHooks {
        Model3DEditHooks(
            press: { [unowned self] point, mods in retopoPress(point, mods) },
            drag: { [unowned self] point in retopoDrag(point) },
            release: { [unowned self] _ in retopoRelease() },
            click: { [unowned self] point, mods in retopoClick(point, mods) })
    }

    private func retopoPress(_ point: CGPoint, _ mods: NSEvent.ModifierFlags) -> Bool {
        guard let r = retopo, r.session.mode == .vertices, let vp = viewHandle.viewProjection,
              let size = viewHandle.viewportSize else { return false }
        let cage = r.session.cage
        guard let v = CagePick.nearestVertex(cage, at: SIMD2(Float(point.x), Float(point.y)), radius: 10,
                                             viewProjection: vp, viewport: size,
                                             isVisible: { retopoVisible(cage.position(Int($0))) }) else { return false }
        let shift = mods.contains(.shift)
        editRetopo(refresh: false) { st in
            if !st.session.selectedVertices[Int(v)] { st.session.selectVertex(v, extend: shift) }
            st.session.checkpoint()
            st.grabbed = v
            st.dragIDs = st.session.selectedVertexIDs
            st.grabIndex = st.dragIDs.firstIndex(of: v) ?? 0
            st.dragStart.removeAll(keepingCapacity: true)
            for id in st.dragIDs {
                let o = Int(id) * 3
                st.dragStart.append(contentsOf: st.session.cage.positions[o..<(o + 3)])
            }
            let g = Int(v) * 3
            st.grabStart = SIMD3(st.session.cage.positions[g], st.session.cage.positions[g + 1], st.session.cage.positions[g + 2])
            st.moved = false
            st.refresh()
        }
        return true
    }

    private func retopoDrag(_ point: CGPoint) {
        guard retopo?.grabbed != nil, let hit = viewHandle.surfaceHit(point) else { return }
        editRetopo { st in
            let n = st.dragIDs.count
            if n == 0 { return }
            let delta = hit.position - st.grabStart
            st.dragPoints.removeAll(keepingCapacity: true)
            for i in 0..<n {
                st.dragPoints.append(st.dragStart[i * 3] + delta.x)
                st.dragPoints.append(st.dragStart[i * 3 + 1] + delta.y)
                st.dragPoints.append(st.dragStart[i * 3 + 2] + delta.z)
            }
            if let surface = st.surface, n > 1 { st.dragPoints = surface.closestPoints(st.dragPoints).points }
            // The grabbed vertex sits exactly under the pointer.
            let g = st.grabIndex * 3
            st.dragPoints[g] = hit.position.x; st.dragPoints[g + 1] = hit.position.y; st.dragPoints[g + 2] = hit.position.z
            st.session.setPositions(st.dragIDs, st.dragPoints)
            st.moved = true
        }
    }

    private func retopoRelease() {
        editRetopo { st in
            if !st.moved && st.grabbed != nil { st.session.discardCheckpoint() }
            st.grabbed = nil
            st.moved = false
            st.dragIDs.removeAll(keepingCapacity: true)
        }
    }

    private func retopoClick(_ point: CGPoint, _ mods: NSEvent.ModifierFlags) {
        guard let r = retopo else { return }
        let shift = mods.contains(.shift)
        if r.session.mode == .faces, let vp = viewHandle.viewProjection, let size = viewHandle.viewportSize,
           let f = CagePick.face(r.session.cage, at: SIMD2(Float(point.x), Float(point.y)), viewProjection: vp,
                                 viewport: size, isVisible: { retopoVisible($0) }) {
            editRetopo { $0.session.selectFace(f, extend: shift) }
        } else if !shift {
            editRetopo { $0.session.clearSelection() }
        }
    }
}

// MARK: bar

/// The bar over the bottom of the viewer in retopology mode.
struct Object3DRetopoBar: View {
    @Environment(AppModel.self) private var model
    @Bindable var doc: Object3DDocument
    @Binding var confirmDiscard: Bool

    var body: some View {
        // One row when it fits, else status and modes over the actions (a narrow viewer, e.g. Compare): buttons keep
        // their natural width instead of shrinking to empty boxes.
        Group {
            if let r = doc.retopo {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { info(r); modes(r); actions(r) }
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) { info(r); modes(r) }
                        HStack(spacing: 8) { Spacer(minLength: 0); actions(r) }
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        info(r)
                        HStack(spacing: 8) { modes(r); Spacer(minLength: 0) }
                        HStack(spacing: 8) { actions(r, compact: true) }
                    }
                }
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { starting }
                    VStack(alignment: .leading, spacing: 6) { startingButtons }
                }
            }
        }
        .buttonStyle(.mg(.bordered))
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: MGRadius.md, style: .continuous).fill(MG.barOverContent))
        .mgTestAnchor("object3d-retopo-bar")
    }

    private func start(_ how: RetopoStart) {
        Task { @MainActor in
            do { try await model.enterRetopo(doc, how) }
            catch is CancellationError {}
            catch { doc.error = error.localizedDescription }
        }
    }

    @ViewBuilder private var starting: some View {
        if doc.retopoLoading {
            ProgressView().controlSize(.small)
            Text("Loading…").font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
            Spacer(minLength: 8)
        } else {
            Text("Start retopology:").font(.mgFootnote).foregroundStyle(MG.secondaryLabel).fixedSize()
            Spacer(minLength: 8)
            startChoices
        }
        Button("Done") { doc.retopoMode = false }.keyboardShortcut(.cancelAction).fixedSize()
    }

    /// The narrow form: the label over the choices.
    @ViewBuilder private var startingButtons: some View {
        if doc.retopoLoading {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Loading…").font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
                Spacer(minLength: 0)
                Button("Done") { doc.retopoMode = false }.keyboardShortcut(.cancelAction).fixedSize()
            }
        } else {
            Text("Start retopology:").font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
            HStack(spacing: 8) {
                startChoices
                Button("Done") { doc.retopoMode = false }.keyboardShortcut(.cancelAction).fixedSize()
            }
        }
    }

    @ViewBuilder private var startChoices: some View {
        if (doc.project.currentVersion?.quads ?? 0) > 0 {
            Button("Edit These Quads") { start(.current) }.fixedSize()
        }
        Button("Auto Remesh First") { start(.autoRemesh) }.disabled(doc.isBusy).fixedSize()
        Button("Start Empty") { start(.empty) }.fixedSize()
    }

    private func status(_ r: RetopoState) -> String {
        var parts = ["\(r.stats.quads) quads"]
        if r.stats.triangles > 0 { parts.append("\(r.stats.triangles) triangles") }
        if r.stats.ngons > 0 { parts.append("\(r.stats.ngons) n-gons") }
        parts.append("\(r.stats.poles) poles")
        parts.append("\(r.selectedCount) selected")
        return parts.joined(separator: " · ")
    }

    private func info(_ r: RetopoState) -> some View {
        Text(status(r)).font(.mgFootnote).foregroundStyle(MG.secondaryLabel).lineLimit(1).fixedSize()
    }

    @ViewBuilder private func modes(_ r: RetopoState) -> some View {
        Spacer(minLength: 8)
        MGSegmentedPicker(selection: Binding(get: { doc.retopo?.session.mode ?? .vertices },
                                             set: { doc.retopoSetMode($0) }),
                          options: [(CageSelectMode.vertices, "Vertices"), (CageSelectMode.faces, "Faces")])
            .frame(width: 150)
        Button { doc.retopoToggleXray() } label: { Label("X-ray", systemImage: "eye") }
            .buttonStyle(.mg(r.xray ? .prominent : .bordered))
            .fixedSize()
            .mgHelp("Show the whole cage through the model, and pick hidden vertices")
    }

    /// `compact`: icons only (the narrowest viewer), with the names in the help.
    @ViewBuilder private func actions(_ r: RetopoState, compact: Bool = false) -> some View {
        Group {
            Button { doc.retopoMerge() } label: { Label("Merge", systemImage: "arrow.triangle.merge") }
                .keyboardShortcut("m", modifiers: [])
                .disabled(!doc.retopoCanMerge)
                .mgHelp("Merge the selected vertices into one (M)")
            Button { doc.retopoDelete() } label: { Label("Delete", systemImage: "trash") }
                .keyboardShortcut(.delete, modifiers: [])
                .disabled(r.selectedCount == 0)
                .mgHelp("Delete the selected vertices or faces (Delete)")
            Button { doc.retopoUndo() } label: { Label("Undo", systemImage: "arrow.uturn.backward") }
                .keyboardShortcut("z", modifiers: .command)
                .disabled(r.session.undoStack.isEmpty)
                .mgHelp("Undo (⌘Z)")
            Button { doc.retopoRedo() } label: { Label("Redo", systemImage: "arrow.uturn.forward") }
                .keyboardShortcut("z", modifiers: [.command, .shift])
                .disabled(r.session.redoStack.isEmpty)
                .mgHelp("Redo (⇧⌘Z)")
        }
        .labelStyle(.iconOnly)
        .fixedSize()
        Button(compact ? "Save" : "Save Version") {
            Task { @MainActor in
                do { try await model.saveRetopo(doc) }
                catch is CancellationError {}
                catch { doc.error = error.localizedDescription }
            }
        }
        .buttonStyle(.mg(.prominent))
        .fixedSize()
        .disabled(r.session.edits == 0 || r.session.cage.faceCount == 0 || doc.isBusy)
        .mgHelp("Bake the cage onto the model as a new textured version")
        .mgTestAnchor("object3d-retopo-save")
        Button("Done") {
            if (doc.retopo?.session.edits ?? 0) > 0 { confirmDiscard = true } else { doc.retopoMode = false }
        }
        .keyboardShortcut(.cancelAction)
        .fixedSize()
    }
}
