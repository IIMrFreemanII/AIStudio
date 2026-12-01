import AIStudioLibrary
import AppKit
import AVFoundation
import Render3D
import SceneKit
import SwiftUI
import UniformTypeIdentifiers

enum Model3DViewMode: String, CaseIterable, Identifiable {
    case textured, clay, wireframe, normals
    var id: String { rawValue }
    var title: String {
        switch self {
        case .textured: return "Textured"
        case .clay: return "Clay"
        case .wireframe: return "Wireframe"
        case .normals: return "Normals"
        }
    }
}

// MARK: scene building shared by the viewer, the poster and the turntable

/// A loaded model: the scene, its bounding sphere and its size in faces and vertices.
struct Model3DLoaded: @unchecked Sendable {
    let scene: SCNScene
    let center: SCNVector3
    let radius: CGFloat
    let faces: Int
    let vertices: Int
}

enum Model3DScene {
    /// Elevation of the poster, viewer and turntable cameras, and the poster's angle right of the front.
    static let elevation: CGFloat = 15 * .pi / 180
    static let azimuth: CGFloat = 45 * .pi / 180
    static let fieldOfView: CGFloat = 40

    static func load(_ usdz: URL) -> Model3DLoaded? {
        guard let scene = try? SCNScene(url: usdz, options: nil) else { return nil }
        let (center, radius) = bounds(of: scene.rootNode)
        guard radius > 0 else { return nil }
        var faces = 0, vertices = 0
        scene.rootNode.enumerateHierarchy { node, _ in
            guard let g = node.geometry else { return }
            for e in g.elements { faces += e.primitiveCount }
            for s in g.sources(for: .vertex) { vertices += s.vectorCount }
        }
        addAmbientLight(to: scene)
        return Model3DLoaded(scene: scene, center: center, radius: radius, faces: faces, vertices: vertices)
    }

    static func addAmbientLight(to scene: SCNScene) {
        let light = SCNLight()
        light.type = .ambient
        light.intensity = 400
        light.color = NSColor(white: 1, alpha: 1)
        let node = SCNNode()
        node.name = "model3d-ambient"
        node.light = light
        scene.rootNode.addChildNode(node)
    }

    /// The bounding sphere of the geometry (not counting lights and cameras), in root coordinates.
    static func bounds(of root: SCNNode) -> (SCNVector3, CGFloat) {
        var lo = SCNVector3(CGFloat.greatestFiniteMagnitude, .greatestFiniteMagnitude, .greatestFiniteMagnitude)
        var hi = SCNVector3(-CGFloat.greatestFiniteMagnitude, -.greatestFiniteMagnitude, -.greatestFiniteMagnitude)
        var any = false
        root.enumerateHierarchy { node, _ in
            guard let g = node.geometry else { return }
            let (a, b) = g.boundingBox
            for x in [a.x, b.x] { for y in [a.y, b.y] { for z in [a.z, b.z] {
                let p = node.convertPosition(SCNVector3(x, y, z), to: root)
                lo = SCNVector3(min(lo.x, p.x), min(lo.y, p.y), min(lo.z, p.z))
                hi = SCNVector3(max(hi.x, p.x), max(hi.y, p.y), max(hi.z, p.z))
                any = true
            } } }
        }
        guard any else { return (SCNVector3Zero, 0) }
        let c = SCNVector3((lo.x + hi.x) / 2, (lo.y + hi.y) / 2, (lo.z + hi.z) / 2)
        let r = sqrt(pow(hi.x - lo.x, 2) + pow(hi.y - lo.y, 2) + pow(hi.z - lo.z, 2)) / 2
        return (c, r)
    }

    /// How far a camera with `fieldOfView` stands from a bounding sphere of `radius` to fit it, with a little margin.
    static func framingDistance(radius: CGFloat) -> CGFloat { radius / sin(fieldOfView * .pi / 360) * 1.08 }

    /// A camera node framing the bounding sphere from `azimuth` right of the front (+Z) at `elevation`.
    static func camera(for m: Model3DLoaded, azimuth: CGFloat = Model3DScene.azimuth) -> SCNNode {
        let cam = SCNCamera()
        cam.fieldOfView = fieldOfView
        let distance = framingDistance(radius: m.radius)
        cam.zNear = Double(max(distance - m.radius * 4, distance * 0.01))
        cam.zFar = Double(distance + m.radius * 8)
        let node = SCNNode()
        node.name = "model3d-camera"
        node.camera = cam
        node.position = SCNVector3(m.center.x + distance * cos(elevation) * sin(azimuth),
                                   m.center.y + distance * sin(elevation),
                                   m.center.z + distance * cos(elevation) * cos(azimuth))
        node.look(at: m.center, up: SCNVector3(0, 1, 0), localFront: SCNVector3(0, 0, -1))
        return node
    }

    static func cgImage(_ image: NSImage) -> CGImage? {
        var rect = CGRect(origin: .zero, size: image.size)
        return image.cgImage(forProposedRect: &rect, context: nil, hints: nil)
    }

    /// One frame of the model from `camera`, `size`×`size`; `background` nil is transparent.
    static func render(_ m: Model3DLoaded, camera: SCNNode, size: Int, background: NSColor?) -> CGImage? {
        guard let device = MTLCreateSystemDefaultDevice() else { return nil }
        let renderer = SCNRenderer(device: device, options: nil)
        renderer.scene = m.scene
        m.scene.background.contents = background ?? NSColor.clear
        if camera.parent == nil { m.scene.rootNode.addChildNode(camera) }
        renderer.pointOfView = camera
        renderer.autoenablesDefaultLighting = true
        let image = renderer.snapshot(atTime: 0, with: CGSize(width: size, height: size), antialiasingMode: .multisampling4X)
        return cgImage(image)
    }
}

// MARK: poster

enum Model3DPoster {
    /// The USDZ to show for `url`: url itself when its extension is "usdz"; else the sibling with extension "usdz"
    /// when it exists; else nil.
    static func usdz(for url: URL) -> URL? {
        if url.pathExtension.lowercased() == "usdz" { return url }
        let sibling = url.deletingPathExtension().appendingPathExtension("usdz")
        return FileManager.default.fileExists(atPath: sibling.path) ? sibling : nil
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [String: CGImage] = [:]

    private static func key(_ url: URL, _ size: Int) -> String {
        let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?.timeIntervalSince1970 ?? 0
        return "\(url.standardizedFileURL.path)|\(date)|\(size)"
    }

    /// A poster already rendered for this file (memory cache keyed by path + modification date), or nil.
    static func cached(_ url: URL) -> CGImage? {
        guard let usdz = usdz(for: url) else { return nil }
        lock.lock(); defer { lock.unlock() }
        return cache[key(usdz, 512)]
    }

    /// Renders (off the main thread, with SCNRenderer on the default Metal device) a size×size poster of the model:
    /// camera at a three-quarter view, framing the bounding sphere, default lighting plus a soft ambient light,
    /// transparent background. Caches it. nil when there's no USDZ or loading fails.
    static func image(for url: URL, size: Int = 512) async -> CGImage? {
        guard let usdz = usdz(for: url) else { return nil }
        let k = key(usdz, size)
        lock.lock(); let hit = cache[k]; lock.unlock()
        if let hit { return hit }
        let image = await Task.detached(priority: .utility) { () -> CGImage? in
            guard let m = Model3DScene.load(usdz) else { return nil }
            return Model3DScene.render(m, camera: Model3DScene.camera(for: m), size: size, background: nil)
        }.value
        if let image { lock.lock(); cache[k] = image; lock.unlock() }
        return image
    }
}

// MARK: thumbnail

/// A thumbnail: the poster, aspect-fit; while rendering (or when there's no USDZ) a cube placeholder.
struct Model3DThumb: View {
    let url: URL
    @State private var poster: CGImage?

    var body: some View {
        Rectangle().fill(MG.fill)
            .overlay {
                if let poster {
                    Image(decorative: poster, scale: 1).resizable().aspectRatio(contentMode: .fit).padding(4)
                } else {
                    Image(systemName: "cube").font(.system(size: 22, weight: .light)).foregroundStyle(MG.tertiaryLabel)
                }
            }
            .task(id: url) {
                poster = Model3DPoster.cached(url)
                if poster == nil { poster = await Model3DPoster.image(for: url) }
            }
    }
}

// MARK: viewer

struct Model3DView: View {
    let url: URL
    var controls: Bool = true

    @Environment(MGPresenter.self) private var presenter: MGPresenter?
    @State private var loaded: Model3DLoaded?
    @State private var live: LiveModel3D?
    @State private var loading = true
    @State private var mode: Model3DViewMode = .textured
    @State private var turntable: String?

    private var usdz: URL? { Model3DPoster.usdz(for: url) }
    private var glb: URL? {
        if url.pathExtension.lowercased() == "glb" { return url }
        let sibling = url.deletingPathExtension().appendingPathExtension("glb")
        return FileManager.default.fileExists(atPath: sibling.path) ? sibling : nil
    }

    /// The live Metal viewer takes a GLB when there's a Metal 4 GPU; else the SceneKit viewer takes the USDZ.
    private var wantsLive: Bool { glb != nil && RenderDevice.shared != nil }
    private var faces: (faces: Int, vertices: Int)? {
        if let live { return (live.faces, live.vertices) }
        return loaded.map { ($0.faces, $0.vertices) }
    }

    var body: some View {
        if usdz != nil || wantsLive {
            VStack(spacing: 0) {
                ZStack {
                    if let live {
                        Model3DLiveView(model: live, mode: mode)
                    } else if let loaded {
                        Model3DSceneView(model: loaded, mode: mode)
                    }
                    if loading { ProgressView().controlSize(.small) }
                    if !loading && live == nil && loaded == nil {
                        MGEmptyState(symbol: "exclamationmark.triangle", title: "Couldn't load the model",
                                     message: "\((glb ?? usdz)?.lastPathComponent ?? url.lastPathComponent) can't be read.")
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                if controls { bar }
            }
            .task(id: url) {
                loading = true
                loaded = nil
                live = nil
                if wantsLive, let glb { live = await Model3DLiveCache.load(glb) }
                if live == nil, let usdz {
                    loaded = await Task.detached(priority: .userInitiated) { Model3DScene.load(usdz) }.value
                }
                loading = false
            }
        } else {
            VStack(spacing: 0) {
                MGEmptyState(symbol: "cube", title: "No model to show",
                             message: "This model has no GLB or USDZ beside it.")
                if controls {
                    HStack { Spacer(); revealButton }.padding(8)
                }
            }
        }
    }

    private var revealButton: some View {
        Button { NSWorkspace.shared.activateFileViewerSelecting([url]) } label: { Image(systemName: "folder") }
            .buttonStyle(.mg(.bordered)).controlSize(.small).mgHelp("Show in Finder")
    }

    private var bar: some View {
        HStack(spacing: 10) {
            MGSegmentedPicker(selection: $mode, options: Model3DViewMode.allCases.map { ($0, $0.title) })
                .frame(width: 280)
            if let turntable {
                Text(turntable).font(.mgCallout).foregroundStyle(MG.secondaryLabel).lineLimit(1)
            } else if let size = faces {
                Text("\(size.faces.formatted()) faces · \(size.vertices.formatted()) vertices")
                    .font(.mgCallout).foregroundStyle(MG.secondaryLabel).lineLimit(1)
            }
            Spacer(minLength: 8)
            Group {
                Button("Turntable…") { if let usdz { exportTurntable(usdz) } }
                    .disabled(turntable != nil || usdz == nil || faces == nil)
                    .mgHelp("Save a 4 second MP4 of the model turning around")
                if let glb {
                    Button("Export GLB…") { save(glb, type: UTType(filenameExtension: "glb")) }
                }
                if let usdz {
                    Button("Export USDZ…") { save(usdz, type: .usdz) }
                    Button("Open USDZ") { NSWorkspace.shared.open(usdz) }
                        .mgHelp("Open in Preview / Quick Look")
                }
                revealButton
            }
            .buttonStyle(.mg(.bordered)).controlSize(.small)
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(MG.barOverContent)
        .overlay(alignment: .top) { Rectangle().fill(MG.separator).frame(height: 1) }
    }

    // MARK: actions

    private func fail(_ title: String, _ error: Error) {
        if let presenter {
            presenter.alert(title, message: "\(error.localizedDescription)", actions: [MGAlertAction(label: "OK")])
        } else {
            let alert = NSAlert()
            alert.messageText = title
            alert.informativeText = "\(error.localizedDescription)"
            alert.runModal()
        }
    }

    private func save(_ source: URL, type: UTType?) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = source.lastPathComponent
        if let type { panel.allowedContentTypes = [type] }
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        do {
            if FileManager.default.fileExists(atPath: dest.path) { try FileManager.default.removeItem(at: dest) }
            try FileManager.default.copyItem(at: source, to: dest)
        } catch {
            fail("Couldn't save \(dest.lastPathComponent)", error)
        }
    }

    private func exportTurntable(_ usdz: URL) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.mpeg4Movie]
        panel.nameFieldStringValue = url.deletingPathExtension().lastPathComponent + "-turntable.mp4"
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        turntable = "Turntable 0%"
        Task {
            do {
                try await Model3DTurntable.export(usdz: usdz, to: dest) { fraction in
                    Task { @MainActor in turntable = "Turntable \(Int(fraction * 100))%" }
                }
                turntable = nil
            } catch {
                turntable = nil
                fail("Couldn't make the turntable", error)
            }
        }
    }
}

// MARK: turntable

enum Model3DTurntable {
    struct Failure: LocalizedError {
        let errorDescription: String?
    }

    static let seconds = 4, fps = 30, size = 1024
    /// The app's dark surface colour (`MG.contentBackground`, dark).
    static let background = NSColor(srgbRed: 0.1216, green: 0.1216, blue: 0.1412, alpha: 1)

    static func export(usdz: URL, to dest: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        try await Task.detached(priority: .userInitiated) {
            guard let m = Model3DScene.load(usdz) else { throw Failure(errorDescription: "The model can't be loaded.") }
            if FileManager.default.fileExists(atPath: dest.path) { try FileManager.default.removeItem(at: dest) }
            let writer = try AVAssetWriter(outputURL: dest, fileType: .mp4)
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: size, AVVideoHeightKey: size,
            ])
            input.expectsMediaDataInRealTime = false
            let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: size, kCVPixelBufferHeightKey as String: size,
            ])
            writer.add(input)
            guard writer.startWriting() else { throw writer.error ?? Failure(errorDescription: "Can't start writing.") }
            writer.startSession(atSourceTime: .zero)

            let total = seconds * fps
            for i in 0..<total {
                let angle = Model3DScene.azimuth + 2 * .pi * CGFloat(i) / CGFloat(total)
                let cam = Model3DScene.camera(for: m, azimuth: angle)
                guard let frame = Model3DScene.render(m, camera: cam, size: size, background: background) else {
                    writer.cancelWriting()
                    throw Failure(errorDescription: "Rendering failed at frame \(i + 1).")
                }
                cam.removeFromParentNode()
                while !input.isReadyForMoreMediaData {
                    if writer.status == .failed { throw writer.error ?? Failure(errorDescription: "Writing failed.") }
                    try await Task.sleep(nanoseconds: 5_000_000)
                }
                guard let pool = adaptor.pixelBufferPool else { throw Failure(errorDescription: "No pixel buffer pool.") }
                var buffer: CVPixelBuffer?
                CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
                guard let buffer else { throw Failure(errorDescription: "No pixel buffer.") }
                CVPixelBufferLockBaseAddress(buffer, [])
                if let ctx = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: size, height: size,
                                       bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                       space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                       bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) {
                    ctx.draw(frame, in: CGRect(x: 0, y: 0, width: size, height: size))
                }
                CVPixelBufferUnlockBaseAddress(buffer, [])
                guard adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: CMTimeScale(fps))) else {
                    throw writer.error ?? Failure(errorDescription: "Writing frame \(i + 1) failed.")
                }
                progress(Double(i + 1) / Double(total))
            }
            input.markAsFinished()
            await writer.finishWriting()
            if writer.status != .completed { throw writer.error ?? Failure(errorDescription: "Writing failed.") }
        }.value
    }
}

// MARK: the SceneKit view

/// An SCNView that reports a click (press and release within 4 pt) on the model: where it landed and its normal.
/// The camera: a drag orbits (SceneKit's own control); a trackpad's two-finger scroll pans; a pinch, ⌘-scroll or a
/// mouse's scroll wheel zooms toward the point orbited around; F frames the model again from where the camera looks.
final class Model3DPickingView: SCNView {
    var onPick: ((SCNVector3, SCNVector3) -> Void)?
    private var downAt: NSPoint?
    /// The model's bounding sphere, for zoom limits and F.
    var modelCenter = SCNVector3Zero
    var modelRadius: CGFloat = 1

    /// The camera frames the model by the view's narrower side, so a tall, narrow view (Compare) doesn't crop it.
    func fitCamera() {
        pointOfView?.camera?.projectionDirection = bounds.height > bounds.width ? .horizontal : .vertical
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        fitCamera()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            FocusKey.shared.register(self) { [weak self] in
                guard let self, self.pointOfView != nil else { return false }
                self.frameModel()
                return true
            }
        } else {
            FocusKey.shared.unregister(self)
        }
    }

    // MARK: camera

    /// The point the camera orbits around.
    var orbitTarget: SCNVector3 { defaultCameraController.target }

    /// How far the camera is from the point it orbits around.
    var cameraDistance: CGFloat {
        guard let pov = pointOfView else { return 0 }
        return (pov.worldPosition - orbitTarget).length
    }

    override func scrollWheel(with event: NSEvent) {
        guard pointOfView != nil else { return super.scrollWheel(with: event) }
        if event.hasPreciseScrollingDeltas && !event.modifierFlags.contains(.command) {
            pan(by: CGSize(width: event.scrollingDeltaX, height: event.scrollingDeltaY))
        } else {
            let k: CGFloat = event.hasPreciseScrollingDeltas ? 0.01 : 0.1
            zoom(by: exp(event.scrollingDeltaY * k))
        }
    }

    override func magnify(with event: NSEvent) {
        guard pointOfView != nil else { return super.magnify(with: event) }
        zoom(by: 1 + event.magnification)
    }

    /// Moves the camera and the point it orbits around across the view, so the model follows the fingers by `d` points
    /// (x right, y down).
    func pan(by d: CGSize) {
        guard let pov = pointOfView, let cam = pov.camera else { return }
        let side = cam.projectionDirection == .horizontal ? bounds.width : bounds.height
        guard side > 0 else { return }
        let perPoint = 2 * cameraDistance * tan(cam.fieldOfView * .pi / 360) / side
        let move = pov.worldRight * (-d.width * perPoint) + pov.worldUp * (d.height * perPoint)
        pov.worldPosition = pov.worldPosition + move
        defaultCameraController.target = orbitTarget + move
    }

    /// Brings the camera toward the point it orbits around (`factor` > 1 magnifies), between a fifth of the model's
    /// radius and 25 radii away.
    func zoom(by factor: CGFloat) {
        guard let pov = pointOfView, factor > 0 else { return }
        let offset = pov.worldPosition - orbitTarget
        let distance = offset.length
        guard distance > 0 else { return }
        let next = min(max(distance / factor, modelRadius * 0.2), modelRadius * 25)
        pov.worldPosition = orbitTarget + offset * (next / distance)
    }

    /// Frames the model again (orbiting around its centre, at the opening distance), looking from the same direction.
    func frameModel(animated: Bool = true) {
        guard let pov = pointOfView else { return }
        var dir = pov.worldPosition - orbitTarget
        if dir.length < 1e-9 { dir = pov.worldFront * -1 }
        let distance = Model3DScene.framingDistance(radius: modelRadius)
        let up = pov.worldUp
        SCNTransaction.begin()
        SCNTransaction.animationDuration = animated ? 0.3 : 0
        pov.worldPosition = modelCenter + dir * (distance / dir.length)
        pov.look(at: modelCenter, up: up, localFront: SCNVector3(0, 0, -1))
        SCNTransaction.commit()
        defaultCameraController.target = modelCenter
    }

    /// A click in the viewer takes the keyboard from a text field (the chat's), so F reaches the viewer.
    override var acceptsFirstResponder: Bool { true }

    override func mouseDown(with event: NSEvent) {
        downAt = convert(event.locationInWindow, from: nil)
        if window?.firstResponder !== self { window?.makeFirstResponder(self) }
        super.mouseDown(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        super.mouseUp(with: event)
        let at = convert(event.locationInWindow, from: nil)
        guard let onPick, let down = downAt, hypot(at.x - down.x, at.y - down.y) < 4 else { return }
        downAt = nil
        let hits = hitTest(at, options: [.searchMode: SCNHitTestSearchMode.closest.rawValue, .ignoreHiddenNodes: true])
        for hit in hits {
            var n: SCNNode? = hit.node
            var isPin = false
            while let node = n { if node.name == "model3d-pins" { isPin = true; break }; n = node.parent }
            if isPin { continue }
            onPick(hit.worldCoordinates, hit.worldNormal)
            return
        }
    }
}

/// The model in a SceneKit view with a view mode; optional pin markers and click picking (pins on the model).
struct Model3DSceneView: NSViewRepresentable {
    let model: Model3DLoaded
    let mode: Model3DViewMode
    var pins: [Object3DPin] = []
    var onPick: ((_ position: SCNVector3, _ normal: SCNVector3) -> Void)? = nil

    final class Coordinator {
        var sceneID: ObjectIdentifier?
        var pinsKey: [String] = []
        var applied: Model3DViewMode?
        var originals: [(SCNGeometry, [SCNMaterial])] = []
        lazy var clay: SCNMaterial = {
            let m = SCNMaterial()
            m.lightingModel = .physicallyBased
            m.diffuse.contents = NSColor(white: 0.78, alpha: 1)
            m.roughness.contents = 0.8
            m.metalness.contents = 0.0
            m.isDoubleSided = true
            return m
        }()
        lazy var normals: SCNMaterial = {
            let m = clay.copy() as! SCNMaterial
            m.lightingModel = .constant
            m.shaderModifiers = [.fragment: "_output.color = float4(_surface.normal * 0.5 + 0.5, 1.0);"]
            return m
        }()

        func collect(_ root: SCNNode) {
            originals = []
            var seen = Set<ObjectIdentifier>()
            root.enumerateHierarchy { node, _ in
                guard node.name != "model3d-pins", node.parent?.name != "model3d-pins", let g = node.geometry, seen.insert(ObjectIdentifier(g)).inserted else { return }
                originals.append((g, g.materials))
            }
        }

        func apply(_ mode: Model3DViewMode, to view: SCNView) {
            guard applied != mode else { return }
            applied = mode
            for (g, mats) in originals {
                switch mode {
                case .textured: g.materials = mats
                case .clay, .wireframe: g.materials = [clay]
                case .normals: g.materials = [normals]
                }
            }
            view.debugOptions = mode == .wireframe ? [.renderAsWireframe] : []
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> SCNView {
        let view = Model3DPickingView(frame: .zero)
        view.allowsCameraControl = true
        view.autoenablesDefaultLighting = true
        view.antialiasingMode = .multisampling4X
        view.backgroundColor = .clear
        view.wantsLayer = true
        view.layer?.isOpaque = false
        return view
    }

    func updateNSView(_ view: SCNView, context: Context) {
        let c = context.coordinator
        if c.sceneID != ObjectIdentifier(model.scene) {
            c.sceneID = ObjectIdentifier(model.scene)
            c.applied = nil
            c.pinsKey = []
            model.scene.background.contents = NSColor.clear
            view.scene = model.scene
            c.collect(model.scene.rootNode)
            let cam = Model3DScene.camera(for: model)
            // Zooming in and out goes past the near and far planes framed for the opening view.
            cam.camera?.automaticallyAdjustsZRange = true
            model.scene.rootNode.addChildNode(cam)
            view.pointOfView = cam
            if let v = view as? Model3DPickingView {
                v.modelCenter = model.center
                v.modelRadius = model.radius
                v.fitCamera()
            }
            view.defaultCameraController.target = model.center
        }
        c.apply(mode, to: view)
        (view as? Model3DPickingView)?.onPick = onPick
        updatePins(c)
    }

    /// Rebuilds the markers under "model3d-pins" when the pins (position, resolved) change.
    private func updatePins(_ c: Coordinator) {
        let key = pins.map { "\($0.id)|\($0.resolved)|\($0.position)" }
        guard key != c.pinsKey else { return }
        c.pinsKey = key
        let root = model.scene.rootNode
        root.childNode(withName: "model3d-pins", recursively: false)?.removeFromParentNode()
        guard !pins.isEmpty else { return }
        let holder = SCNNode()
        holder.name = "model3d-pins"
        for pin in pins where pin.position.count == 3 {
            let r = model.radius * 0.018
            let sphere = SCNSphere(radius: r)
            let m = SCNMaterial()
            m.lightingModel = .constant
            m.diffuse.contents = pin.resolved ? NSColor.systemGreen : NSColor.systemOrange
            sphere.materials = [m]
            let node = SCNNode(geometry: sphere)
            // On the surface rather than half inside it: moved out along the surface's normal by most of its radius
            // (seen from the side, a marker centred on the spot hid behind raised parts such as a lock plate).
            let n = pin.normal.count == 3 ? pin.normal : [0, 0, 0]
            let len = max((n[0] * n[0] + n[1] * n[1] + n[2] * n[2]).squareRoot(), 1e-9)
            let lift = len > 1e-6 ? Double(r) * 0.8 / len : 0
            node.position = SCNVector3(pin.position[0] + n[0] * lift, pin.position[1] + n[1] * lift, pin.position[2] + n[2] * lift)
            holder.addChildNode(node)
        }
        root.addChildNode(holder)
    }
}

// MARK: vector math for the camera

extension SCNVector3 {
    static func + (a: SCNVector3, b: SCNVector3) -> SCNVector3 { SCNVector3(a.x + b.x, a.y + b.y, a.z + b.z) }
    static func - (a: SCNVector3, b: SCNVector3) -> SCNVector3 { SCNVector3(a.x - b.x, a.y - b.y, a.z - b.z) }
    static func * (a: SCNVector3, k: CGFloat) -> SCNVector3 { SCNVector3(a.x * k, a.y * k, a.z * k) }
    var length: CGFloat { (x * x + y * y + z * z).squareRoot() }
}
