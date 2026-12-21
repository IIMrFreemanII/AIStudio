import AIStudioLibrary
import AppKit
import Foundation
import ImageIO
import MetalGraphicsLib
import MGSurfaces
import Render3D
import Render3DViewport
import UniformTypeIdentifiers
import Viewer3D
import simd

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// The 3D viewers drawn by MetalGraphics (`Viewer3DStore`), on main (docs/metalgraphics-migration-plan.md, phase 5.8):
/// one `Render3DViewportHost` per viewer, made the first time the viewer shows a model, whose viewport the tree asks
/// for by the viewer's id. It loads the GLB off main (`Model3DLiveCache`), hands the host the model, the settings for
/// the view mode and lighting, the markers and lines, and turns the host's clicks and edit gestures into the owner's
/// picks and edits. The results pane's, the viewer's, the chats' and a file's viewers keep their own view mode and
/// lighting; the 3D object's (`Objects3DBridge`) sets them from the object.
@MainActor
package final class Viewer3DBridge {
    package static var current: Viewer3DBridge?
    package static let result = "result", viewer = "viewer", chatViewer = "chat-viewer", file = "file"
    package static let object = "object", objectCompare = "object-compare"

    private weak var app: AppModel?
    let store: Viewer3DStore
    package private(set) var slots: [String: Viewer3DSlot] = [:]
    private var watchers: [ModelWatcher] = []
    private var anchorNames: Set<String> = []
    private let hosts = HostRegistry()

    @discardableResult package static func ensure(model: AppModel) -> Viewer3DBridge {
        if let current { return current }
        let bridge = Viewer3DBridge(model: model)
        current = bridge
        return bridge
    }

    init(model: AppModel, store: Viewer3DStore = .shared) {
        self.app = model
        self.store = store
        let hosts = self.hosts
        store.setViewportMaker { id in
            guard let host = hosts.host(id) else {
                return EmptyElement().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            return host.makeViewport().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        store.setActions(perform: { [weak self] action in _ = self?.perform(action) })
        let frames = ModelWatcher { [weak self] in self?.syncAnchors() }
        store.frameChanges.add(frames, token: 0)
        self.watchers.append(frames)
        for id in [Self.result, Self.viewer, Self.chatViewer, Self.file] { _ = self.slot(id) }
    }

    /// The viewer's slot, made the first time.
    package func slot(_ id: String) -> Viewer3DSlot {
        if let slot = self.slots[id] { return slot }
        let slot = Viewer3DSlot(id: id, pane: self.store.pane(id), hosts: self.hosts)
        self.slots[id] = slot
        let watcher = ModelWatcher { [weak slot] in slot?.paneChanged() }
        slot.pane.__observers(named: "*").add(watcher, token: 0)
        self.watchers.append(watcher)
        return slot
    }

    /// Shows a model (a .glb, a .usdz with a .glb beside it) in one of the plain viewers, or nothing.
    package func show(_ url: URL?, in id: String) {
        self.slot(id).show(url)
    }

    // MARK: Posters

    private static var postersMaking: Set<String> = []

    /// A 3D model's poster for a card (the transcript's): `<file>.poster.png` beside it, rendered the first time it
    /// is asked for (off main, one at a time); "" until it is there, then `ready` runs.
    package static func posterPath(_ model: URL, ready: @escaping @MainActor () -> Void) -> String {
        let poster = model.appendingPathExtension("poster.png")
        if FileManager.default.fileExists(atPath: poster.path) { return poster.path }
        guard postersMaking.insert(poster.path).inserted else { return "" }
        Task {
            if let image = await Model3DPoster.image(for: model, size: 256),
               let dest = CGImageDestinationCreateWithURL(poster as CFURL, UTType.png.identifier as CFString, 1, nil) {
                CGImageDestinationAddImage(dest, image, nil)
                CGImageDestinationFinalize(dest)
            }
            postersMaking.remove(poster.path)
            if FileManager.default.fileExists(atPath: poster.path) { ready() }
        }
        return ""
    }

    // MARK: Actions

    @discardableResult package func perform(_ action: Viewer3DAction) -> Bool {
        switch action {
        case .mode(let id, let raw):
            guard let mode = Model3DViewMode(rawValue: raw) else { return false }
            self.slot(id).setMode(mode)
            return true
        case .lighting(let id, let entry):
            return self.slot(id).chooseLighting(entry)
        case .render(let id, let what):
            return self.slot(id).render(what, fail: { [weak self] in self?.app?.lastError = $0 })
        case .exportGLB(let id):
            guard let glb = self.slot(id).glb else { return false }
            self.save(glb, type: UTType(filenameExtension: "glb"))
            return true
        case .exportUSDZ(let id):
            guard let usdz = self.slot(id).usdz else { return false }
            self.save(usdz, type: .usdz)
            return true
        case .openUSDZ(let id):
            guard let usdz = self.slot(id).usdz else { return false }
            NSWorkspace.shared.open(usdz)
            return true
        case .reveal(let id):
            guard let url = self.slot(id).shown else { return false }
            NSWorkspace.shared.activateFileViewerSelecting([url])
            return true
        }
    }

    /// Export GLB… / Export USDZ…: a copy where the save panel says (as the SwiftUI viewer did).
    private func save(_ source: URL, type: UTType?) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = source.lastPathComponent
        if let type { panel.allowedContentTypes = [type] }
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        do {
            if FileManager.default.fileExists(atPath: dest.path) { try FileManager.default.removeItem(at: dest) }
            try FileManager.default.copyItem(at: source, to: dest)
        } catch {
            self.app?.lastError = "Couldn't save \(dest.lastPathComponent): \(error.localizedDescription)"
        }
    }

    // MARK: The Studio agent's anchors

    /// `model3d-lighting` (any viewer's Lighting menu on screen), from the tree's frames.
    private func syncAnchors() {
        let names = Set(self.store.frameNames.filter { self.store.frame($0) != nil })
        let lighting = names.filter { $0.hasPrefix("model3d-lighting:") }.sorted()
        var wanted: Set<String> = []
        if let first = lighting.first {
            wanted.insert("model3d-lighting")
            self.anchor("model3d-lighting", first)
        }
        for name in names where !name.hasPrefix("model3d-lighting:") {
            wanted.insert(name)
            if !self.anchorNames.contains(name) { self.anchor(name, name) }
        }
        for gone in self.anchorNames.subtracting(wanted) { EditorAnchors.remove(gone) }
        self.anchorNames = wanted
    }

    private func anchor(_ name: String, _ frameName: String) {
        let store = self.store
        EditorAnchors.set(name, frame: {
            MainActor.assumeIsolated {
                guard let f = store.frame(frameName), f.z > 0, f.w > 0, let view = EditorBridge.canvasView, let window = view.window else { return nil }
                let y = view.isFlipped ? CGFloat(f.y) : view.bounds.height - CGFloat(f.y + f.w)
                return window.convertToScreen(view.convert(CGRect(x: CGFloat(f.x), y: y, width: CGFloat(f.z), height: CGFloat(f.w)), to: nil))
            }
        }, window: { MainActor.assumeIsolated { EditorBridge.canvasView?.window } })
    }
}

/// The hosts by viewer id, for the window threads that build the viewports.
final class HostRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var hosts: [String: Render3DViewportHost] = [:]

    func host(_ id: String) -> Render3DViewportHost? { self.lock.withLock { self.hosts[id] } }
    func set(_ id: String, _ host: Render3DViewportHost) { self.lock.withLock { self.hosts[id] = host } }
}

/// One viewer: its host, the model it shows, its view and lighting, and what its clicks and edits do (main thread).
@MainActor
package final class Viewer3DSlot: Model3DViewSource {
    package let id: String
    let pane: Model3DPaneModel
    private let hosts: HostRegistry
    /// Made the first time a model is shown; nil without a Metal 4 GPU.
    package private(set) var host: Render3DViewportHost?
    /// The file shown (a .glb or a .usdz), its GLB and its USDZ.
    package private(set) var shown: URL?
    package private(set) var glb: URL?
    package private(set) var usdz: URL?
    package private(set) var liveModel: LiveModel3D?
    private var loadingURL: URL?
    package private(set) var mode: Model3DViewMode = .textured
    package private(set) var lighting = Model3DLighting()
    /// Set by an owner that keeps the view and lighting itself (the 3D object): told instead of keeping them here.
    package var onMode: ((Model3DViewMode) -> Void)?
    package var onLighting: ((Model3DLighting) -> Void)?
    /// A click on the model: the surface's position and normal (nil: clicks don't pick).
    package var onPick: ((SIMD3<Float>, SIMD3<Float>) -> Void)? { didSet { self.wireClicks() } }
    /// The retopology's gestures (nil: the viewer orbits and picks).
    package var edit: Model3DEditHooks? { didSet { self.host?.editing = self.edit != nil } }
    /// Ray-traced refinement (done, target) while it runs; nil when done.
    package private(set) var refine: (done: Int, target: Int)?
    package var onRefine: (((done: Int, target: Int)?) -> Void)?
    /// A model finished loading (or failed to).
    package var onLoad: (() -> Void)?
    /// A still or turntable being rendered: its status line.
    package private(set) var job: String?
    private var markers: [Marker3D] = []
    private var lines = Lines3D()
    private var mirroringPane = false
    // An edit gesture in progress
    private var editCaptured = false
    private var editLast = SIMD2<Float>.zero
    private var editPress = SIMD2<Float>.zero
    private var editModifiers: UInt = 0

    init(id: String, pane: Model3DPaneModel, hosts: HostRegistry) {
        self.id = id
        self.pane = pane
        self.hosts = hosts
        self.mirrorPane()
    }

    // MARK: Model3DViewSource

    package var orbitCamera: OrbitCamera { self.host?.camera ?? OrbitCamera(target: .zero, distance: 1, yaw: 0, pitch: 0, radius: 1) }
    package var orbitGoal: OrbitCamera { self.host?.cameraGoal ?? self.orbitCamera }
    package var viewSize: SIMD2<Float> { self.host?.viewSize ?? SIMD2(1, 1) }
    package func moveCamera(to goal: OrbitCamera) { self.host?.move(to: goal) }

    // MARK: What it shows

    /// Shows `url` (a .glb, or a .usdz with its .glb beside it); nil shows nothing and lets the model go.
    package func show(_ url: URL?) {
        let standard = url?.standardizedFileURL
        guard standard != self.shown else { return }
        self.shown = standard
        self.glb = standard.flatMap(Self.glb(for:))
        self.usdz = standard.flatMap(Self.usdz(for:))
        self.load()
    }

    /// The GLB to show and, for the 3D object, its view, lighting, markers and lines (each only when it changed).
    package func set(glb: URL?, mode: Model3DViewMode, lighting: Model3DLighting, markers: [Marker3D] = [],
                     lines: Lines3D = Lines3D()) {
        if self.mode != mode || self.lighting != lighting {
            self.mode = mode
            self.lighting = lighting
            self.applySettings()
        }
        if markers != self.markers || lines != self.lines {
            self.markers = markers
            self.lines = lines
            self.host?.update { $0.markers = markers; $0.lines = lines }
        }
        let standard = glb?.standardizedFileURL
        if standard != self.shown {
            self.shown = standard
            self.glb = standard
            self.usdz = standard.flatMap(Self.usdz(for:))
            self.load()
        }
        self.mirrorPane()
    }

    private func load() {
        guard let glb, FileManager.default.fileExists(atPath: glb.path) else {
            self.liveModel = nil
            self.loadingURL = nil
            self.host?.update { $0.model = nil; $0.picking = nil }
            self.mirrorPane()
            return
        }
        guard RenderDevice.shared != nil else {
            self.mirrorPane()
            return
        }
        if self.host == nil { self.makeHost() }
        self.loadingURL = glb
        self.mirrorPane()
        Task { [weak self] in
            let live = await Model3DLiveCache.load(glb)
            guard let self, self.loadingURL == glb else { return }
            self.loadingURL = nil
            self.liveModel = live
            self.host?.update {
                $0.model = live?.gpu
                $0.picking = live?.picking
                $0.markers = self.markers
                $0.lines = self.lines
            }
            self.mirrorPane()
            self.onLoad?()
        }
    }

    private func makeHost() {
        guard let host = try? Render3DViewportHost() else { return }
        self.host = host
        self.hosts.set(self.id, host)
        host.settings = self.lighting.viewerSettings(self.mode)
        host.editing = self.edit != nil
        host.onAccumulation = { [weak self] done, target in
            Model3DLive.lastAccumulation = (done, target)
            guard let self else { return }
            let next: (done: Int, target: Int)? = done < target ? (done, target) : nil
            guard self.refine?.done != next?.done || self.refine?.target != next?.target else { return }
            self.refine = next
            self.onRefine?(next)
            self.mirrorStatus()
        }
        host.onEdit = { [weak self] event in self?.handle(event) }
        host.onError = { error in NSLog("Viewer3D: \(error.localizedDescription)") }
        self.wireClicks()
    }

    private func wireClicks() {
        guard let host else { return }
        if self.onPick != nil {
            host.onClick = { [weak self] click in
                guard let self, let hit = click.hit else { return }
                self.onPick?(hit.position, hit.normal)
            }
        } else {
            host.onClick = nil
        }
    }

    private func applySettings() {
        self.host?.settings = self.lighting.viewerSettings(self.mode)
    }

    /// A retopology gesture: a press the tool takes is an edit; one it refuses orbits, and is a click if it never
    /// moved (as `Render3DView`'s `onEditPress` and `onClick`).
    private func handle(_ event: Render3DViewportHost.EditEvent) {
        guard let edit else { return }
        func cg(_ p: SIMD2<Float>) -> CGPoint { CGPoint(x: CGFloat(p.x), y: CGFloat(p.y)) }
        switch event {
        case .press(let p, let modifiers):
            self.editPress = p
            self.editLast = p
            self.editModifiers = modifiers
            self.editCaptured = edit.press(cg(p), NSEvent.ModifierFlags(rawValue: modifiers))
        case .drag(let p):
            if self.editCaptured {
                edit.drag(cg(p))
            } else {
                // The viewport's points are y up here; an orbit's delta is y down.
                self.host?.orbit(by: SIMD2(p.x - self.editLast.x, self.editLast.y - p.y))
            }
            self.editLast = p
        case .release(let p, let dragged):
            if self.editCaptured {
                edit.release(cg(p))
            } else if !dragged {
                edit.click(cg(self.editPress), NSEvent.ModifierFlags(rawValue: self.editModifiers))
            }
            self.editCaptured = false
        case .click(let p, let modifiers):
            edit.click(cg(p), NSEvent.ModifierFlags(rawValue: modifiers))
        }
    }

    // MARK: The bar

    package func setMode(_ mode: Model3DViewMode) {
        if let onMode {
            onMode(mode)
            return
        }
        guard mode != self.mode else { return }
        self.mode = mode
        self.applySettings()
        self.mirrorPane()
    }

    package func chooseLighting(_ entry: String) -> Bool {
        var next = self.lighting
        guard next.choose(entry) else { return false }
        if let onLighting {
            onLighting(next)
            return true
        }
        self.lighting = next
        self.applySettings()
        self.mirrorPane()
        return true
    }

    /// The tree's segmented control wrote the pane's mode.
    func paneChanged() {
        guard !self.mirroringPane, let mode = Model3DViewMode(rawValue: self.pane.mode), mode != self.mode else { return }
        self.setMode(mode)
    }

    /// Render ▸ a still or a turntable, saved where the save panel says.
    package func render(_ what: String, fail: @escaping @MainActor (String) -> Void) -> Bool {
        guard let glb, self.liveModel != nil, self.job == nil else { return false }
        let base = (self.shown ?? glb).deletingPathExtension().lastPathComponent
        let mode = self.mode, lighting = self.lighting
        if what.hasPrefix("turntable-"), let size = Int(what.dropFirst(10)) {
            let panel = NSSavePanel()
            panel.allowedContentTypes = [.mpeg4Movie]
            panel.nameFieldStringValue = base + "-turntable.mp4"
            guard panel.runModal() == .OK, let dest = panel.url else { return true }
            self.setJob("Turntable 0%")
            Task {
                do {
                    try await Model3DTurntable.export(glb: glb, to: dest, size: size, mode: mode, lighting: lighting) { fraction in
                        Task { @MainActor [weak self] in if self?.job != nil { self?.setJob("Turntable \(Int(fraction * 100))%") } }
                    }
                    self.setJob(nil)
                } catch {
                    self.setJob(nil)
                    fail("Couldn't make the turntable: \(error.localizedDescription)")
                }
            }
            return true
        }
        let parts = what.split(separator: "-")
        guard parts.count == 2, let px = Int(parts[1]), let camera = self.host.map({ $0.cameraGoal.camera }) else { return false }
        let format: Model3DStill.Format = parts[0] == "exr" ? .exr : .png
        let panel = NSSavePanel()
        let ext = format == .png ? "png" : "exr"
        if let type = format == .png ? UTType.png : UTType(filenameExtension: "exr") { panel.allowedContentTypes = [type] }
        panel.nameFieldStringValue = base + "-still." + ext
        guard panel.runModal() == .OK, let dest = panel.url else { return true }
        let aspect = self.viewSize.y > 0 ? self.viewSize.x / self.viewSize.y : 1
        let (width, height) = Model3DStill.size(long: px, aspect: aspect)
        self.setJob("Rendering still…")
        Task {
            do {
                try await Task.detached(priority: .userInitiated) {
                    try Model3DStill.export(glb: glb, camera: camera, width: width, height: height, mode: mode,
                                            lighting: lighting, format: format, to: dest)
                }.value
                self.setJob(nil)
            } catch {
                self.setJob(nil)
                fail("Couldn't render the still: \(error.localizedDescription)")
            }
        }
        return true
    }

    /// A still of the model from the viewer's camera into `dest` (PNG), as Render ▸ Still does without its panel.
    package func capture(to dest: URL, long: Int) async throws -> (width: Int, height: Int) {
        guard let glb, self.liveModel != nil, let host else {
            throw Model3DOffscreen.Failure(errorDescription: "The viewer shows no model.")
        }
        let camera = host.cameraGoal.camera
        let aspect = self.viewSize.y > 0 ? self.viewSize.x / self.viewSize.y : 1
        let (width, height) = Model3DStill.size(long: long, aspect: aspect)
        let mode = self.mode, lighting = self.lighting
        try await Task.detached(priority: .userInitiated) {
            try Model3DStill.export(glb: glb, camera: camera, width: width, height: height, mode: mode,
                                    lighting: lighting, samples: 16, format: .png, to: dest)
        }.value
        return (width, height)
    }

    private func setJob(_ job: String?) {
        self.job = job
        put(self.pane, \.busy, job != nil)
        self.mirrorStatus()
    }

    // MARK: Into the pane

    private func mirrorPane() {
        self.mirroringPane = true
        defer { self.mirroringPane = false }
        let hasFile = self.glb != nil || self.usdz != nil
        let supported = RenderDevice.shared != nil
        let loading = self.loadingURL != nil
        put(self.pane, \.live, self.liveModel != nil && self.host != nil && !loading)
        put(self.pane, \.loading, loading)
        let (title, message): (String, String)
        if self.shown == nil {
            (title, message) = ("", "")
        } else if !hasFile {
            (title, message) = ("No model to show", "This model has no GLB or USDZ beside it.")
        } else if self.glb == nil {
            (title, message) = ("No GLB for this model", "Open the USDZ to see it in Quick Look.")
        } else if !supported {
            (title, message) = ("3D needs Apple silicon", Model3DOffscreen.unsupported)
        } else if !loading && self.liveModel == nil {
            (title, message) = ("Couldn't load the model", "\(self.glb?.lastPathComponent ?? "") can't be read.")
        } else {
            (title, message) = ("", "")
        }
        put(self.pane, \.emptyTitle, title)
        put(self.pane, \.emptyMessage, message)
        put(self.pane, \.mode, self.mode.rawValue)
        put(self.pane, \.inspect, Self.entries(Model3DViewMode.inspectMenu(self.mode)))
        put(self.pane, \.lighting, Self.entries(self.lighting.menu))
        put(self.pane, \.lightingHelp, Model3DLighting.menuHelp)
        put(self.pane, \.hasGLB, self.glb != nil)
        put(self.pane, \.hasUSDZ, self.usdz != nil)
        put(self.pane, \.canReveal, self.shown != nil)
        self.mirrorStatus()
    }

    private func mirrorStatus() {
        let status: String
        if let job { status = job }
        else if let refine { status = "Ray tracing \(refine.done)/\(refine.target)" }
        else if let live = self.liveModel { status = "\(live.faces.formatted()) faces · \(live.vertices.formatted()) vertices" }
        else { status = "" }
        put(self.pane, \.status, status)
    }

    static func entries(_ lines: [Model3DMenuLine]) -> [Viewer3DMenuEntry] {
        lines.map { line in
            switch line {
            case .header(let title): .header(title)
            case .separator: .separator
            case .item(let id, let title, let checked, let enabled): .item(id, title, checked: checked, enabled: enabled)
            }
        }
    }

    /// url itself when it's a .glb, else the sibling .glb when it exists.
    static func glb(for url: URL) -> URL? {
        if url.pathExtension.lowercased() == "glb" { return url }
        let sibling = url.deletingPathExtension().appendingPathExtension("glb")
        return FileManager.default.fileExists(atPath: sibling.path) ? sibling : nil
    }

    /// url itself when it's a .usdz, else the sibling .usdz when it exists.
    static func usdz(for url: URL) -> URL? {
        if url.pathExtension.lowercased() == "usdz" { return url }
        let sibling = url.deletingPathExtension().appendingPathExtension("usdz")
        return FileManager.default.fileExists(atPath: sibling.path) ? sibling : nil
    }
}
