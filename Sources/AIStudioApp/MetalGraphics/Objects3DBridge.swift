import AIStudioLibrary
import AppKit
import ChatKit
import Foundation
import MetalGraphicsLib
import MGStudios
import MGSurfaces
import MovieCore
import Object3DChats
import Objects3D
import Observation
import Render3D
import Retopo
import RetopoIO
import Viewer3D
import simd

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// The 3D Objects studio's MetalGraphics surfaces (`Objects3DStore`: the sidebar's panel and the object's workspace in
/// the window's centre), on main (docs/metalgraphics-migration-plan.md, phase 5.8). The truth is `Objects3DModel` and
/// the `Object3DDocument` in front: this mirrors what the panel and the workspace show into the store's models, reads
/// back what their fields write, and does what their buttons ask through the model's own calls, as the SwiftUI views
/// did (`Objects3DBridge+Actions`). The viewer's pictures are `Viewer3DBridge`'s "object" and "object-compare"
/// viewports: this hands them the version's GLB, the view and lighting, the markers and the retopology's cage, and
/// what a click or a drag on the model does in the mode the object is in.
@MainActor
package final class Objects3DBridge {
    package static var current: Objects3DBridge?

    weak var app: AppModel?
    let store: Objects3DStore
    var ws: Object3DWorkspaceModel { self.store.workspace }
    private var watchers: [ModelWatcher] = []
    private var itemWatchers: [String: ModelWatcher] = [:]
    var mirroring = false
    private var mirrorPending = false
    /// What a field showed when the bridge last wrote it, by key: a field that shows something else now was edited.
    private var shownValues: [String: AnyHashable] = [:]
    private(set) var shownObject: UUID?
    private var gateID: UUID?
    private var anchorNames: Set<String> = []
    /// The object Move to Trash… asks about.
    var trashID: UUID?
    /// The chat the workspace shows (attached to `ChatBridge` while it is in front).
    private var shownChat: ChatDocument?
    /// Ray-traced refinement of the main viewer, for the caption.
    var refine: (done: Int, target: Int)?
    /// A loop slide in progress (the Slide slider, which has no end of its own: it ends once it rests).
    var sliding = false
    var slideRest: Timer?
    /// A pin just placed: its note takes the keyboard (the row's field is focused once it is built).
    var newPin: UUID?
    // Pictures, made off main
    private var images: [String: NSImage] = [:]
    private var loading: Set<String> = []

    package init(model: AppModel, store: Objects3DStore = .shared) {
        self.app = model
        self.store = store
        Viewer3DBridge.ensure(model: model)
        store.setActions(perform: { [weak self] action in _ = self?.perform(action) })
        store.gate.setActions(perform: { [weak self] action in
            guard let self else { return }
            switch action {
            case .runGate: _ = self.perform(.runGate)
            case .cancelGate: _ = self.perform(.cancelGate)
            default: break
            }
        })
        for observers in [store.workspace.__observers(named: "*"), store.gate.gate.__observers(named: "*")] {
            let watcher = ModelWatcher { [weak self] in self?.treeChanged() }
            observers.add(watcher, token: 0)
            self.watchers.append(watcher)
        }
        let frames = ModelWatcher { [weak self] in self?.syncAnchors() }
        store.changes("frames").add(frames, token: 0)
        self.watchers.append(frames)
        self.mirror()
    }

    var objects: Objects3DModel? { self.app?.objects3D }
    var doc: Object3DDocument? { self.objects?.activeObject }
    var viewers: Viewer3DBridge? { Viewer3DBridge.current }

    /// The panel came to the sidebar: the saved objects are read again, as its SwiftUI `onAppear` did.
    package func appeared() { self.objects?.reloadObjects() }

    // MARK: Into the surfaces

    package func mirror() {
        guard let app, let objects = self.objects else { return }
        let doc = withObservationTracking { () -> Object3DDocument? in
            _ = objects.objects.map(\.id)
            _ = objects.objectSummaries
            _ = app.activeObjectID
            _ = app.chatViewer
            _ = app.viewerResult?.id
            guard let doc = objects.activeObject else { return nil }
            _ = doc.project
            _ = doc.job?.title
            _ = doc.job?.detail
            _ = doc.error
            _ = doc.pendingGate?.id
            _ = doc.compareWith
            _ = doc.pinMode
            _ = doc.guideMode
            _ = doc.detailMode
            _ = doc.retopoMode
            _ = doc.retopo?.session.edits
            _ = doc.retopo?.markers.count
            _ = doc.retopo?.lines
            _ = doc.retopo?.tool
            _ = doc.retopo?.stroke
            _ = doc.retopo?.xray
            _ = doc.retopo?.statusText
            _ = doc.retopoLoading
            _ = doc.guideDraft
            _ = doc.guideStatus
            _ = doc.findingLoops
            _ = doc.detailMore
            _ = doc.detailSize
            _ = doc.viewMode
            _ = doc.lighting
            _ = doc.agentChat.map(ObjectIdentifier.init)
            return doc
        } onChange: { [weak self] in
            Task { @MainActor in self?.scheduleMirror() }
        }
        self.write {
            self.mirrorPanel(objects)
            guard let doc else {
                put(self.ws, \.shown, false)
                self.leaveObject()
                return
            }
            if self.shownObject != doc.id {
                // Another object: its fields start from it, its forms close.
                self.shownValues = [:]
                self.leaveObject()
                self.shownObject = doc.id
                self.closeForms()
            }
            put(self.ws, \.shown, true)
            put(self.ws, \.objectID, doc.id.uuidString)
            put(self.ws, \.covered, app.chatViewer != nil || app.viewerResult != nil)
            self.mirrorShell(doc)
            self.mirrorViewer(doc)
            self.mirrorBars(doc)
            self.syncPanel(doc)
            self.mirrorGate(doc)
        }
        self.syncAnchors()
    }

    func scheduleMirror() {
        guard !self.mirrorPending else { return }
        self.mirrorPending = true
        DispatchQueue.main.async {
            self.mirrorPending = false
            self.mirror()
        }
    }

    func write(_ body: () -> Void) {
        let was = self.mirroring
        self.mirroring = true
        body()
        self.mirroring = was
    }

    /// The object in front went (another, or none): its chat lets go, its viewers show nothing.
    private func leaveObject() {
        if let chat = self.shownChat {
            ChatBridge.current?.detach(chat)
            self.shownChat = nil
        }
        self.refine = nil
        self.sliding = false
        self.newPin = nil
        if let viewers {
            let main = viewers.slot(Viewer3DBridge.object), other = viewers.slot(Viewer3DBridge.objectCompare)
            for slot in [main, other] {
                slot.onPick = nil
                slot.edit = nil
                slot.onMode = nil
                slot.onLighting = nil
                slot.onRefine = nil
                slot.onLoad = nil
                slot.show(nil)
            }
        }
        self.store.setList("chat", [])
    }

    // MARK: The panel

    private func mirrorPanel(_ objects: Objects3DModel) {
        let open = Set(objects.objects.map(\.id))
        let rows = objects.objectSummaries.map { o -> (String, AnyObject) in
            let id = o.id.uuidString
            let item: Object3DRowItem = self.item(id) { Object3DRowItem(id: id) }
            put(item, \.name, o.name)
            put(item, \.detail, o.versions == 0 ? "No model yet" : "\(o.versions) version\(o.versions == 1 ? "" : "s")")
            put(item, \.open, open.contains(o.id))
            put(item, \.active, objects.activeObjectID == o.id)
            return (id, item)
        }
        put(self.store.panel, \.empty, rows.isEmpty)
        self.store.setList("objects", rows.map(\.0), items: rows)
    }

    // MARK: The shell: the chat, the name, Ask over, the job and the error

    private func mirrorShell(_ doc: Object3DDocument) {
        put(self.ws, \.name, doc.project.name)
        if !self.ws.renaming { put(self.ws, \.draftName, doc.project.name) }
        let chat = doc.chat
        if chat !== self.shownChat {
            if let old = self.shownChat { ChatBridge.current?.detach(old) }
            self.shownChat = chat
            if let chat { ChatBridge.current?.attach(chat) }
        }
        put(self.ws, \.chatID, chat?.id.uuidString ?? "")
        self.store.setList("chat", chat.map { [$0.id.uuidString] } ?? [])
        let askOver = self.objects?.objectAskOver ?? Objects3DModel.objectAskOverDefault
        put(self.ws, \.askOverTitle, ChatFacts.askTitle(askOver))
        put(self.ws, \.askOverChoices, ChatsModel.promptAskOverChoices.map { usd in
            MovieChoice(id: String(usd), title: ChatFacts.askTitle(usd), checked: usd == askOver)
        })
        put(self.ws, \.busy, doc.isBusy)
        put(self.ws, \.jobShown, doc.job != nil)
        put(self.ws, \.jobTitle, doc.job?.title ?? "")
        put(self.ws, \.jobDetail, doc.job?.detail ?? "")
        put(self.ws, \.error, doc.error ?? "")
    }

    // MARK: The viewer

    /// The version shown and, while comparing, the other.
    func shownVersions(_ doc: Object3DDocument) -> (Object3DVersion?, Object3DVersion?) {
        let current = doc.project.currentVersion
        let compare = doc.compareWith.flatMap { n in n == current?.number ? nil : doc.project.version(n) }
        return (current, compare)
    }

    private func mirrorViewer(_ doc: Object3DDocument) {
        let (current, compare) = self.shownVersions(doc)
        let fm = FileManager.default
        put(self.ws, \.hasVersion, current != nil)
        put(self.ws, \.canMake, doc.project.concept != nil || !doc.project.references.isEmpty)
        put(self.ws, \.viewMode, doc.viewMode.rawValue)
        put(self.ws, \.pinMode, doc.pinMode)
        put(self.ws, \.guideMode, doc.guideMode)
        put(self.ws, \.detailMode, doc.detailMode)
        put(self.ws, \.retopoMode, doc.retopoMode)
        put(self.ws, \.compareShown, compare != nil && current != nil)
        put(self.ws, \.compareTitle, compare.map { "Compare v\($0.number)" } ?? "Compare")
        let others = doc.project.versions.filter { $0.number != current?.number }
        put(self.ws, \.compareChoices, [MovieChoice(id: "0", title: "Off", checked: compare == nil)]
            + others.map { MovieChoice(id: String($0.number), title: "v\($0.number) · \($0.note)", checked: doc.compareWith == $0.number) })
        guard let viewers else { return }
        let main = viewers.slot(Viewer3DBridge.object), other = viewers.slot(Viewer3DBridge.objectCompare)
        doc.viewHandle.source = main
        guard let current else {
            main.show(nil)
            other.show(nil)
            return
        }
        // In retopology the sculpt is shown under the cage.
        let retopo = doc.retopoMode ? doc.retopo : nil
        let shown = retopo.flatMap { doc.project.version($0.sculpt) } ?? current
        let glb = doc.glbURL(shown)
        let hasModel = fm.fileExists(atPath: glb.path)
        put(self.ws, \.hasModel, hasModel)
        put(self.ws, \.versionChip, compare == nil ? "v\(shown.number)" : "v\(shown.number) · \(shown.note)")
        let bounds = main.liveModel?.bounds ?? Model3DLiveCache.cached(glb)?.bounds
        var markers: [Marker3D] = []
        if let bounds {
            markers = Model3DMarkers.markers(pins: shown.pins,
                                             // guides only while drawing them: elsewhere they would hide the model
                                             guides: doc.guideMode ? (shown.guides ?? GuideCurves()) : GuideCurves(),
                                             draft: doc.guideDraft,
                                             density: doc.detailMode ? (shown.density ?? DensityPaint()) : DensityPaint(),
                                             bounds: bounds, extraMarkers: retopo?.markers ?? [])
        } else {
            markers = Model3DMarkers.markers(shown.pins) + (retopo?.markers ?? [])
        }
        // The viewer loaded the model (its bounds size the guides' and stamps' markers): mirror again.
        main.onLoad = { [weak self] in self?.scheduleMirror() }
        main.onMode = { [weak doc] mode in doc?.viewMode = mode }
        main.onLighting = { [weak doc] lighting in doc?.lighting = lighting }
        main.onRefine = { [weak self] next in
            guard let self else { return }
            self.refine = next
            self.write { self.mirrorCaption(doc) }
        }
        main.set(glb: hasModel ? glb : nil, mode: doc.viewMode, lighting: doc.lighting, markers: markers,
                 lines: retopo?.lines ?? Lines3D())
        main.edit = retopo != nil ? doc.retopoHooks() : nil
        main.onPick = self.pickHandler(doc, glb: glb)
        if let compare {
            let otherGLB = doc.glbURL(compare)
            let has = fm.fileExists(atPath: otherGLB.path)
            put(self.ws, \.compareHasModel, has)
            put(self.ws, \.compareChip, "v\(compare.number) · \(compare.note)")
            other.onMode = { [weak doc] mode in doc?.viewMode = mode }
            other.onLighting = { [weak doc] lighting in doc?.lighting = lighting }
            other.set(glb: has ? otherGLB : nil, mode: doc.viewMode, lighting: doc.lighting)
        } else {
            other.show(nil)
        }
        self.mirrorCaption(doc)
    }

    func mirrorCaption(_ doc: Object3DDocument) {
        guard let v = doc.project.currentVersion else { return put(self.ws, \.caption, "") }
        var parts = ["v\(v.number)"]
        if !v.note.isEmpty { parts.append(v.note) }
        if let q = v.quads { parts.append("\(q.formatted()) quads") } else if let f = v.faces { parts.append("\(f.formatted()) faces") }
        if let s = Object3DFormat.sizeCM(v) { parts.append(s) }
        if let refine { parts.append("ray tracing \(refine.done)/\(refine.target)") }
        put(self.ws, \.caption, parts.joined(separator: " · "))
    }

    /// What a click on the model does: a guide loop's point (a click near the first of three or more closes it), a
    /// detail stamp, or a pin (whose note then takes the keyboard); nil outside those modes.
    private func pickHandler(_ doc: Object3DDocument, glb: URL) -> ((SIMD3<Float>, SIMD3<Float>) -> Void)? {
        if doc.guideMode {
            return { [weak self, weak doc] p, _ in
                guard let self, let doc, let objects = self.objects else { return }
                if doc.guideDraft.count >= 3, let bounds = Model3DLiveCache.cached(glb)?.bounds,
                   simd_distance(p, doc.guideDraft[0]) <= 2 * Marker3D.defaultRadius(boundsRadius: bounds.radius) {
                    objects.addGuide(doc.guideDraft, closed: true, to: doc)
                    doc.guideDraft = []
                } else {
                    doc.guideDraft.append(p)
                    doc.guideStatus = nil
                }
            }
        }
        if doc.detailMode {
            return { [weak self, weak doc] p, _ in
                guard let self, let doc, let objects = self.objects, let bounds = Model3DLiveCache.cached(glb)?.bounds else { return }
                objects.addDetail(at: p, radius: doc.detailSize * bounds.radius, factor: doc.detailMore ? 4 : 0.25, to: doc)
            }
        }
        guard doc.pinMode else { return nil }
        return { [weak self, weak doc] p, n in
            guard let self, let doc, let objects = self.objects else { return }
            self.newPin = objects.addPin(position: [Double(p.x), Double(p.y), Double(p.z)],
                                         normal: [Double(n.x), Double(n.y), Double(n.z)], to: doc)
        }
    }

    // MARK: The bars: guide loops, detail stamps, retopology

    private func mirrorBars(_ doc: Object3DDocument) {
        let current = doc.project.currentVersion
        let guides = current.map { doc.project.guides(of: $0.number).count } ?? 0
        let stamps = current.map { doc.project.density(of: $0.number).count } ?? 0
        let n = doc.guideDraft.count
        put(self.ws, \.guidePoints, n)
        put(self.ws, \.guideCount, guides)
        put(self.ws, \.findingLoops, doc.findingLoops)
        put(self.ws, \.guideText, doc.guideStatus ?? "Click the model to draw a loop · \(n) point\(n == 1 ? "" : "s")")
        put(self.ws, \.detailCount, stamps)
        put(self.ws, \.detailText, "Click to add detail · \(stamps) stamp\(stamps == 1 ? "" : "s")")
        self.sync("detailMore", self.ws, \.detailMore, doc.detailMore ? "more" : "less") { doc.detailMore = $0 == "more" }
        self.sync("detailSize", self.ws, \.detailSize, Self.sizeKey(doc.detailSize)) { doc.detailSize = Float($0) ?? 0.08 }
        put(self.ws, \.retopoHasQuads, (current?.quads ?? 0) > 0)
        put(self.ws, \.retopoState, doc.retopoLoading ? "loading" : doc.retopo == nil ? "start" : "editing")
        guard let r = doc.retopo else { return }
        put(self.ws, \.retopoStatus, r.statusText)
        put(self.ws, \.retopoSymmetryTitle, "Symmetry: \(r.session.symmetry.map { $0.axis.rawValue.uppercased() } ?? "Off")")
        put(self.ws, \.retopoXray, r.xray)
        put(self.ws, \.retopoPicks, r.session.drawPicks.count)
        put(self.ws, \.retopoContourOpen, !r.session.contourRing.isEmpty)
        put(self.ws, \.retopoLoopSelected, r.session.loop != nil)
        put(self.ws, \.retopoCanMerge, doc.retopoCanMerge)
        put(self.ws, \.retopoSelected, r.selectedCount)
        put(self.ws, \.retopoCanUndo, !r.session.undoStack.isEmpty)
        put(self.ws, \.retopoCanRedo, !r.session.redoStack.isEmpty)
        put(self.ws, \.retopoEdits, r.session.edits)
        put(self.ws, \.retopoCanSave, r.session.edits > 0 && r.session.cage.faceCount > 0)
        self.sync("retopoSelect", self.ws, \.retopoSelect, r.session.mode.rawValue) { raw in
            if let m = CageSelectMode(rawValue: raw) { doc.retopoSetMode(m) }
        }
        self.sync("retopoTool", self.ws, \.retopoTool, r.tool.rawValue) { raw in
            if let t = RetopoTool(rawValue: raw) { doc.retopoSetTool(t) }
        }
        self.sync("retopoStroke", self.ws, \.retopoStroke, r.stroke.rawValue) { raw in
            if let s = RetopoStroke(rawValue: raw) { doc.retopoSetStroke(s) }
        }
        self.sync("retopoStrip", self.ws, \.retopoStripWidth, Double(r.stripWidth)) { doc.retopo?.stripWidth = Float($0) }
        self.sync("retopoContour", self.ws, \.retopoContourCount, r.contourCount) { doc.retopo?.contourCount = $0 }
        self.sync("retopoBridge", self.ws, \.retopoBridgeSegments, r.bridgeSegments) { doc.retopo?.bridgeSegments = $0 }
        self.sync("retopoRadius", self.ws, \.retopoBrushRadius, Double(r.brushRadius)) { doc.retopo?.brushRadius = Float($0) }
        self.sync("retopoStrength", self.ws, \.retopoBrushStrength, Double(r.brushStrength)) { doc.retopo?.brushStrength = Float($0) }
        self.syncSlide(doc)
    }

    static func sizeKey(_ size: Float) -> String { size <= 0.06 ? "0.05" : size >= 0.12 ? "0.15" : "0.08" }

    /// The Slide slider: its first move begins a slide, each move slides, and a rest of 0.4 s ends it (back to 0).
    private func syncSlide(_ doc: Object3DDocument) {
        let value = self.ws.retopoSlide
        guard value != 0 || self.sliding else { return }
        if !self.sliding {
            self.sliding = true
            doc.retopoBeginSlide()
        }
        doc.retopoSlide(Float(value))
        self.slideRest?.invalidate()
        self.slideRest = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: false) { [weak self, weak doc] _ in
            MainActor.assumeIsolated {
                guard let self, self.sliding else { return }
                self.sliding = false
                doc?.retopoEndSlide()
                self.write { put(self.ws, \.retopoSlide, 0) }
                self.shownValues["retopoSlide"] = AnyHashable(0.0)
            }
        }
    }

    // MARK: The object's panel

    private func syncPanel(_ doc: Object3DDocument) {
        let p = doc.project
        self.sync("brief", self.ws, \.brief, p.brief) { doc.project.brief = $0 }
        put(self.ws, \.spent, p.costSpent > 0 ? "Spent so far: \(CostEstimate.format(p.costSpent))" : "")
        put(self.ws, \.referencesEmpty, p.references.isEmpty)
        put(self.ws, \.conceptsEmpty, p.concepts.isEmpty)
        put(self.ws, \.hasPicture, p.concept != nil || !p.references.isEmpty)
        put(self.ws, \.hasViewSource, self.objects?.viewSource(doc) != nil)
        put(self.ws, \.sideViewCount, p.sideViews.count)
        put(self.ws, \.multiViewHint, p.sideViews.isEmpty ? "Add side views in Views to use this"
            : "Sends \(p.sideViews.count) side view\(p.sideViews.count == 1 ? "" : "s") to Hunyuan3D-2mv")
        self.sync("multiView", self.ws, \.multiView, p.multiView) { self.objects?.setMultiView($0, in: doc) }
        let width = Object3DMetrics.panelWidth - 2 * Object3DMetrics.panelInset
        put(self.ws, \.tileSize, ((width - 2 * Object3DMetrics.tileSpacing) / 3).rounded(.down))
        put(self.ws, \.viewTileSize, ((width - 3 * Object3DMetrics.tileSpacing) / 4).rounded(.down))
        // References and concepts, three across.
        for (list, pictures) in [("references", p.references), ("concepts", p.concepts)] {
            let tiles = pictures.enumerated().map { i, pic -> (String, AnyObject) in
                let id = "\(list):\(pic.id.uuidString)"
                let item: Object3DTileItem = self.item(id) { Object3DTileItem(id: id) }
                put(item, \.key, pic.id.uuidString)
                put(item, \.index, i)
                put(item, \.chosen, list == "concepts" && p.chosenConcept == pic.id)
                put(item, \.help, list == "concepts" ? "Click to choose it" : "")
                self.setPicture(item, doc.url(pic.file))
                return (id, item)
            }
            self.store.setList(list, Self.rows(list, tiles.map(\.0)), items: tiles)
        }
        // The four views.
        let views = Object3DViewSide.allCases.map { side -> (String, AnyObject) in
            let id = "view:\(side.rawValue)"
            let item: Object3DTileItem = self.item(id) { Object3DTileItem(id: id) }
            let view = p.view(side)
            put(item, \.key, side.rawValue)
            put(item, \.title, side.title)
            put(item, \.detail, view?.method.title ?? "")
            put(item, \.help, view == nil ? "Click to choose a picture" : "")
            if let view { self.setPicture(item, doc.url(view.file)) } else { put(item, \.hasImage, false) }
            return (id, item)
        }
        self.store.setList("views", views.map(\.0), items: views)
        // Versions, their posters.
        let current = p.currentVersion
        let versions = p.versions.map { v -> (String, AnyObject) in
            let id = "version:\(v.number)"
            let item: Object3DTileItem = self.item(id) { Object3DTileItem(id: id) }
            put(item, \.index, v.number)
            put(item, \.key, String(v.number))
            put(item, \.title, "v\(v.number)")
            put(item, \.chosen, v.number == current?.number)
            put(item, \.help, v.note)
            self.setPoster(item, doc.glbURL(v))
            return (id, item)
        }
        self.store.setList("versions", versions.map(\.0), items: versions)
        // Properties.
        var props: [(String, String)] = []
        if let v = current {
            if let q = v.quads { props.append(("Quads", q.formatted())) } else { props.append(("Faces", v.faces.map { $0.formatted() } ?? "—")) }
            props.append(("Vertices", v.vertices.map { $0.formatted() } ?? "—"))
            props.append(("Size", Object3DFormat.sizeCM(v) ?? "—"))
            props.append(("Texture", v.textured.map { $0 ? "Yes" : "No" } ?? "—"))
            props.append(("Made", v.note + (v.parent.map { " · from v\($0)" } ?? "")))
            props.append(("Cost", v.costUSD.map { CostEstimate.format($0) } ?? "—"))
        }
        let propItems = props.map { title, value -> (String, AnyObject) in
            let id = "prop:\(title)"
            let item: Object3DTileItem = self.item(id) { Object3DTileItem(id: id) }
            put(item, \.title, title)
            put(item, \.detail, value)
            return (id, item)
        }
        self.store.setList("properties", propItems.map(\.0), items: propItems)
        // Pins on the shown version.
        let pins = current?.pins ?? []
        let pinItems = pins.enumerated().map { i, pin -> (String, AnyObject) in
            let id = pin.id.uuidString
            let item: Object3DPinItem = self.item("pin:" + id) { Object3DPinItem(id: id) }
            put(item, \.index, i)
            self.sync("pin.note." + id, item, \.note, pin.note) { [weak self] note in
                self?.objects?.updatePin(pin.id, note: note, resolved: nil, in: doc)
            }
            self.sync("pin.resolved." + id, item, \.resolved, pin.resolved) { [weak self] value in
                self?.objects?.updatePin(pin.id, note: nil, resolved: value, in: doc)
            }
            put(item, \.focus, self.newPin == pin.id)
            self.watch("pin:" + id, item.__observers(named: "*"))
            return ("pin:" + id, item)
        }
        self.store.setList("pins", pinItems.map(\.0), items: pinItems)
        put(self.ws, \.pinsEmpty, pins.isEmpty)
        let busy = self.objects?.host.agentIsBusy(doc)
        put(self.ws, \.askFixShown, busy != nil && pins.contains { !$0.resolved })
        put(self.ws, \.askFixEnabled, busy == false)
    }

    /// Tiles in rows of three: "row:<list>:<id>|<id>|<id>".
    static func rows(_ list: String, _ ids: [String]) -> [String] {
        stride(from: 0, to: ids.count, by: 3).map { i in "row:\(list):" + ids[i ..< min(i + 3, ids.count)].joined(separator: "|") }
    }

    // MARK: Helpers

    /// A field both sides write: the user's edit since the last sync goes into the object (`write`), else the
    /// object's value into the field.
    func sync<O: AnyObject, T: Hashable>(_ key: String, _ object: O, _ path: ReferenceWritableKeyPath<O, T>, _ value: T,
                                         write: (T) -> Void) {
        let shown = object[keyPath: path]
        if let last = self.shownValues[key]?.base as? T, shown != last {
            self.shownValues[key] = AnyHashable(shown)
            if shown != value { write(shown) }
        } else {
            if shown != value { object[keyPath: path] = value }
            self.shownValues[key] = AnyHashable(value)
        }
    }

    func item<T: AnyObject>(_ id: String, make: () -> T) -> T {
        if let item: T = self.store.item(id) { return item }
        let item = make()
        self.store.setItems([(id, item)])
        return item
    }

    func watch(_ id: String, _ observers: ModelObservers) {
        guard self.itemWatchers[id] == nil else { return }
        let watcher = ModelWatcher { [weak self] in self?.treeChanged() }
        observers.add(watcher, token: 0)
        self.itemWatchers[id] = watcher
    }

    private func setPicture(_ item: Object3DTileItem, _ url: URL) {
        self.load(url, key: "pic") { CharactersBridge.thumbnail(url, pixels: 256, square: true) } set: { [weak item] image in
            guard let item, item.image !== image else { return }
            item.image = image
            item.hasImage = true
        }
    }

    private func setPoster(_ item: Object3DTileItem, _ glb: URL) {
        let modified = (try? glb.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?.timeIntervalSince1970 ?? 0
        let key = "poster#\(glb.path)#\(modified)"
        if let hit = self.images[key] {
            if item.image !== hit { item.image = hit; item.hasImage = true }
            return
        }
        guard self.loading.insert(key).inserted else { return }
        Task { [weak self, weak item] in
            let poster = await Model3DPoster.image(for: glb, size: 256)
            guard let self else { return }
            self.loading.remove(key)
            guard let poster else { return }
            let image = NSImage(cgImage: poster, size: NSSize(width: 128, height: 128))
            self.images[key] = image
            if let item { item.image = image; item.hasImage = true }
        }
    }

    private func load(_ url: URL, key prefix: String, make: @escaping @Sendable () -> NSImage?, set: @escaping @MainActor (NSImage) -> Void) {
        let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?.timeIntervalSince1970 ?? 0
        let key = "\(prefix)#\(url.path)#\(modified)"
        if let hit = self.images[key] { return set(hit) }
        guard self.loading.insert(key).inserted else { return }
        Task { [weak self] in
            let image = await Task.detached(priority: .utility) { make() }.value
            guard let self else { return }
            self.loading.remove(key)
            guard let image else { return }
            self.images[key] = image
            set(image)
        }
    }

    // MARK: What the tree wrote

    package func fieldsChanged() { self.treeChanged() }

    func treeChanged() {
        guard !self.mirroring, let doc else { return }
        self.write {
            if self.gateID != nil {
                if !self.ws.gateShown {
                    self.closeGate()
                    doc.pendingGate = nil
                } else if let gate = doc.pendingGate {
                    SheetsBridge.readLines(self.store.gate.gate, of: gate)
                }
            }
            if let mode = Model3DViewMode(rawValue: self.ws.viewMode), mode != doc.viewMode { doc.viewMode = mode }
            self.mirrorBars(doc)
            self.syncPanel(doc)
            self.formsChanged(doc)
        }
    }

    // MARK: The cost sheet

    private func mirrorGate(_ doc: Object3DDocument) {
        guard let gate = doc.pendingGate else {
            self.closeGate()
            return
        }
        guard gate.id != self.gateID else { return }
        self.gateID = gate.id
        SheetsBridge.fill(self.store.gate.gate, with: gate)
        put(self.ws, \.gateShown, true)
    }

    private func closeGate() {
        self.gateID = nil
        put(self.store.gate.gate, \.shown, false)
        put(self.ws, \.gateShown, false)
    }

    package var gateOpen: Bool { self.gateID != nil && self.doc?.pendingGate != nil }

    @discardableResult package func runGate() -> Bool {
        guard let doc, let gate = doc.pendingGate else { return false }
        let plan = gate.estimate.plans.isEmpty ? nil : self.store.gate.gate.chosen
        self.write { self.closeGate() }
        if let plan { gate.choose(plan) }
        gate.run()
        doc.pendingGate = nil
        return true
    }

    @discardableResult package func cancelGate() -> Bool {
        guard let doc, doc.pendingGate != nil else { return false }
        doc.pendingGate = nil
        self.write { self.closeGate() }
        return true
    }

    // MARK: The Studio agent's anchors

    /// The workspace's and the panel's `object3d-*`, `objects-new` and `object-row:<name>`, from the tree's frames.
    func syncAnchors() {
        // Parts in an arm that went (no version: the tools; a version: the empty state) keep no frame.
        if !self.ws.hasVersion {
            for name in ["object3d-adjust", "object3d-quads", "object3d-pin-toggle", "object3d-loops-toggle", "object3d-detail-toggle",
                         "object3d-retopo-toggle", "object3d-compare", "object3d-export", "object3d-viewer", "object3d-viewer-compare"] {
                if self.store.frame(name) != nil { self.store.place(name, nil) }
            }
        } else {
            for name in ["object3d-empty", "object3d-make-empty"] where self.store.frame(name) != nil { self.store.place(name, nil) }
            if !self.ws.compareShown, self.store.frame("object3d-viewer-compare") != nil { self.store.place("object3d-viewer-compare", nil) }
        }
        if !self.ws.jobShown, self.store.frame("object3d-job") != nil { self.store.place("object3d-job", nil) }
        if self.ws.error.isEmpty, self.store.frame("object3d-error") != nil { self.store.place("object3d-error", nil) }
        let names = Set(self.store.frameNames.filter { self.store.frame($0) != nil })
        for name in names.subtracting(self.anchorNames) { self.anchor(name) }
        for gone in self.anchorNames.subtracting(names) { EditorAnchors.remove(gone) }
        self.anchorNames = names
    }

    private func anchor(_ name: String) {
        let store = self.store
        EditorAnchors.set(name, frame: {
            MainActor.assumeIsolated {
                guard let f = store.frame(name), f.z > 0, f.w > 0, let view = EditorBridge.canvasView, let window = view.window else { return nil }
                let y = view.isFlipped ? CGFloat(f.y) : view.bounds.height - CGFloat(f.y + f.w)
                return window.convertToScreen(view.convert(CGRect(x: CGFloat(f.x), y: y, width: CGFloat(f.z), height: CGFloat(f.w)), to: nil))
            }
        }, window: { MainActor.assumeIsolated { EditorBridge.canvasView?.window } })
    }
}
