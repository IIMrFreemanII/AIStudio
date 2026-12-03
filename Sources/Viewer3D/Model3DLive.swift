import AIStudioLibrary
import AppKit
import Foundation
import MGDesign
import Render3D
import Retopo
import SwiftUI
import simd

/// A GLB ready for the live viewer: on the GPU, with a picking BVH and its size.
package struct LiveModel3D: @unchecked Sendable {
    package let gpu: GPUModel
    package let picking: PickingMesh
    package let bounds: Bounds3D
    package let faces: Int
    package let vertices: Int
}

/// Loads GLBs for the live viewer off the main thread and keeps the last 8 (by path + modification date), so Compare
/// and reopening don't load twice. nil when there's no Metal 4 GPU (RenderDevice.shared) or the file can't be read.
package enum Model3DLiveCache {
    package static let capacity = 8
    private static let lock = NSLock()
    /// Oldest first; keys and models are parallel arrays (a handful of rows, so a linear scan is the right size).
    nonisolated(unsafe) private static var keys: [String] = []
    nonisolated(unsafe) private static var models: [LiveModel3D] = []

    package static func key(_ glb: URL) -> String {
        let date = (try? glb.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?
            .timeIntervalSince1970 ?? 0
        return "\(glb.standardizedFileURL.path)|\(date)"
    }

    /// The cached copy of this file, if the cache holds it (no reordering).
    package static func cached(_ glb: URL) -> LiveModel3D? {
        let k = key(glb)
        lock.lock()
        defer { lock.unlock() }
        return keys.firstIndex(of: k).map { models[$0] }
    }

    package static func load(_ glb: URL) async -> LiveModel3D? {
        guard let device = RenderDevice.shared else { return nil }
        let k = key(glb)
        lock.lock()
        if let i = keys.firstIndex(of: k) {
            // Most recently used goes last.
            let key = keys.remove(at: i), model = models.remove(at: i)
            keys.append(key)
            models.append(model)
            lock.unlock()
            return model
        }
        lock.unlock()
        let loaded = await Task.detached(priority: .userInitiated) { () -> LiveModel3D? in
            guard let asset = try? GLTFLoader.load(contentsOf: glb), !asset.bounds.isEmpty,
                  let gpu = try? GPUModel(asset, device: device) else { return nil }
            return LiveModel3D(gpu: gpu, picking: PickingMesh(asset), bounds: asset.bounds,
                               faces: asset.faceCount, vertices: asset.vertexCount)
        }.value
        guard let loaded else { return nil }
        lock.lock()
        if !keys.contains(k) {
            keys.append(k)
            models.append(loaded)
            if keys.count > capacity {
                keys.removeFirst(keys.count - capacity)
                models.removeFirst(models.count - capacity)
            }
        }
        lock.unlock()
        return loaded
    }
}

/// A way for the bar's stills to reach the live viewer's camera and shape.
@MainActor package final class Model3DViewHandle {
    package init() {}
    package weak var view: Render3DView?
    /// Where the viewer's camera is (or is going, in a running move).
    package var camera: Camera3D? { view?.cameraGoal.camera }
    package var orbit: OrbitCamera? { view?.cameraGoal }
    var bounds: Bounds3D? { view?.model?.bounds }
    /// Moves the viewer's camera to `shot` around the model; false without a viewer and model.
    @discardableResult package func move(to shot: CameraShot) -> Bool {
        guard let view, let bounds else { return false }
        view.move(to: shot.orbit(bounds, fieldOfView: view.camera.fieldOfView))
        return true
    }
    /// World to clip space for the current camera and view size (what CagePick wants).
    package var viewProjection: simd_float4x4? { view?.viewProjection }
    package var viewportSize: SIMD2<Float>? { view.map { $0.viewportSize } }
    /// The camera's current position (not its goal).
    package var cameraPosition: SIMD3<Float>? { view?.camera.camera.position }
    /// The world-space ray through a point of the view (AppKit y up).
    package func ray(_ point: CGPoint) -> (origin: SIMD3<Float>, direction: SIMD3<Float>)? { view?.ray(through: point) }
    /// The model surface under a point of the view, through the view's picking mesh.
    package func surfaceHit(_ point: CGPoint) -> PickHit? {
        guard let view, let picking = view.picking else { return nil }
        let r = view.ray(through: point)
        return picking.intersect(origin: r.origin, direction: r.direction)
    }
    /// The viewer's width / height; 1 when unknown.
    var aspect: Float {
        guard let b = view?.bounds, b.width > 0, b.height > 0 else { return 1 }
        return Float(b.width / b.height)
    }
}

extension Model3DViewMode {
    package var renderMode: RenderSettings.ViewMode {
        switch self {
        case .textured: return .lit
        case .clay: return .clay
        case .wireframe: return .wireframe
        case .normals: return .normals
        case .baseColor: return .baseColor
        case .roughness: return .roughness
        case .metallic: return .metallic
        case .occlusion: return .occlusion
        case .uvChecker: return .uvChecker
        }
    }
}

/// The viewer's lighting choice: plain data, applied to RenderSettings.
package struct Model3DLighting: Equatable, Sendable {
    package var environment: BundledEnvironment = .studio
    package var rig: LightRig = .studio
    package var ground = true
    /// Traced shadows, occlusion and reflections; ignored on a GPU without ray tracing. Callers set `samples`.
    package var rayTracing = true
    /// While the camera moves: denoised ray-traced frames (MetalFX) instead of raster ones.
    var rayTraceWhileMoving = true
    /// MetalFX frame interpolation of those moving frames when they can't keep up with the display (auto mode).
    var smoothMotion = true
    /// Post effects (off by default): depth of field focused on the orbit target, a soft bloom, a vignette.
    package var depthOfField = false
    package var bloom = false
    package var vignette = false

    package init(environment: BundledEnvironment = .studio, rig: LightRig = .studio, ground: Bool = true,
                 rayTracing: Bool = true, rayTraceWhileMoving: Bool = true, smoothMotion: Bool = true,
                 depthOfField: Bool = false, bloom: Bool = false, vignette: Bool = false) {
        self.environment = environment; self.rig = rig; self.ground = ground; self.rayTracing = rayTracing
        self.rayTraceWhileMoving = rayTraceWhileMoving; self.smoothMotion = smoothMotion
        self.depthOfField = depthOfField; self.bloom = bloom; self.vignette = vignette
    }
    func apply(to s: inout RenderSettings) {
        s.environment = environment
        s.lightRig = rig
        s.ground.enabled = ground
        s.rayTracing.enabled = rayTracing && (RenderDevice.shared?.supportsRayTracing ?? false)
        s.rayTracing.whileMoving = rayTraceWhileMoving
        s.rayTracing.frameInterpolation = smoothMotion ? .auto : .off
        s.post.depthOfField.enabled = depthOfField
        s.post.bloom.enabled = bloom
        s.post.vignette.enabled = vignette
    }
}

/// The "Lighting" menu: environment, light rig, the ground shadow, ray tracing and the post effects.
package struct Model3DLightingMenu: View {
    @Binding package var lighting: Model3DLighting
    package init(lighting: Binding<Model3DLighting>) { _lighting = lighting }

    package var body: some View {
        let l = lighting
        let binding = $lighting
        let supported = RenderDevice.shared?.supportsRayTracing ?? false
        MGMenuButton("Lighting") {
            MGMenuItem.header("Environment")
            for e in BundledEnvironment.allCases {
                MGMenuItem.button(e.title, checked: l.environment == e) { binding.wrappedValue.environment = e }
            }
            MGMenuItem.header("Lights")
            for r in LightRig.allCases {
                MGMenuItem.button(r.title, checked: l.rig == r) { binding.wrappedValue.rig = r }
            }
            MGMenuItem.divider
            MGMenuItem.button("Ground shadow", checked: l.ground) { binding.wrappedValue.ground.toggle() }
            MGMenuItem.button("Ray tracing", checked: l.rayTracing && supported, enabled: supported) {
                binding.wrappedValue.rayTracing.toggle()
            }
            MGMenuItem.button("Ray trace while moving", checked: l.rayTraceWhileMoving && l.rayTracing && supported,
                              enabled: l.rayTracing && supported) {
                binding.wrappedValue.rayTraceWhileMoving.toggle()
            }
            MGMenuItem.button("Smooth motion (frame interpolation)",
                              checked: l.smoothMotion && l.rayTraceWhileMoving && l.rayTracing && supported,
                              enabled: l.rayTraceWhileMoving && l.rayTracing && supported) {
                binding.wrappedValue.smoothMotion.toggle()
            }
            MGMenuItem.header("Effects")
            MGMenuItem.button("Depth of field (focus on the model)", checked: l.depthOfField) {
                binding.wrappedValue.depthOfField.toggle()
            }
            MGMenuItem.button("Bloom", checked: l.bloom) { binding.wrappedValue.bloom.toggle() }
            MGMenuItem.button("Vignette", checked: l.vignette) { binding.wrappedValue.vignette.toggle() }
        }
        .mgHelp(supported ? "The environment, the lights, the ground shadow, ray tracing and lens effects"
                          : "The environment, the lights, the shadow on the ground and lens effects. Ray tracing needs a GPU with ray tracing")
        .mgTestAnchor("model3d-lighting")
    }
}

/// Edit gestures of the viewer (retopology): see Render3DView's onEditPress, onEditDrag, onEditRelease and onClick.
package struct Model3DEditHooks {
    package var press: (CGPoint, NSEvent.ModifierFlags) -> Bool
    package var drag: (CGPoint) -> Void
    package var release: (CGPoint) -> Void
    package var click: (CGPoint, NSEvent.ModifierFlags) -> Void
    package init(press: @escaping (CGPoint, NSEvent.ModifierFlags) -> Bool, drag: @escaping (CGPoint) -> Void,
                 release: @escaping (CGPoint) -> Void, click: @escaping (CGPoint, NSEvent.ModifierFlags) -> Void) {
        self.press = press; self.drag = drag; self.release = release; self.click = click
    }
}

/// The live viewer: Render3DView in SwiftUI. `mode` maps to RenderSettings.viewMode (textured → .lit, clay, wireframe,
/// normals); environment .studio, background .transparent (the app's own backdrop shows through, as before).
/// Pins become markers: resolved green, open orange (MG's systemGreen/systemOrange as linear colours).
/// `onPick` (nil = no picking) gets the hit's position and normal. F frames the model: the view registers with
/// FocusKey.shared (Design/FocusKey.swift), so the smallest area under the pointer wins.
package struct Model3DLiveView: NSViewRepresentable {
    let model: LiveModel3D
    let mode: Model3DViewMode
    var pins: [Object3DPin] = []
    /// Guide curves and the curve being drawn, shown as dots along the surface (positions in the model's own space).
    var guides = GuideCurves()
    var guideDraft: [SIMD3<Float>] = []
    /// Detail stamps, shown as rings of dots (model space).
    var density = DensityPaint()
    var onPick: ((SIMD3<Float>, SIMD3<Float>) -> Void)?
    var handle: Model3DViewHandle? = nil
    var lighting = Model3DLighting()
    /// Overlay line segments (the retopology cage) and extra markers appended to the viewer's own.
    var lines = Lines3D()
    var extraMarkers: [Marker3D] = []
    /// Edit gestures; nil = the view orbits and picks as usual.
    var edit: Model3DEditHooks? = nil
    /// Ray-tracing refinement progress (samples done, target), on the main thread once per frame.
    var onAccumulation: ((Int, Int) -> Void)? = nil

    package init(model: LiveModel3D, mode: Model3DViewMode, pins: [Object3DPin] = [], guides: GuideCurves = GuideCurves(),
                 guideDraft: [SIMD3<Float>] = [], density: DensityPaint = DensityPaint(),
                 onPick: ((SIMD3<Float>, SIMD3<Float>) -> Void)? = nil, handle: Model3DViewHandle? = nil,
                 lighting: Model3DLighting = Model3DLighting(), lines: Lines3D = Lines3D(), extraMarkers: [Marker3D] = [],
                 edit: Model3DEditHooks? = nil, onAccumulation: ((Int, Int) -> Void)? = nil) {
        self.model = model; self.mode = mode; self.pins = pins; self.guides = guides; self.guideDraft = guideDraft
        self.density = density; self.onPick = onPick; self.handle = handle; self.lighting = lighting; self.lines = lines
        self.extraMarkers = extraMarkers; self.edit = edit; self.onAccumulation = onAccumulation
    }
    /// Samples the viewer refines to while it is still.
    static let refineSamples = 64
    /// The last report of any viewer, for the smokes.
    package nonisolated(unsafe) static var lastAccumulation: (done: Int, target: Int)?

    /// Render3DView is final, so this holds it and does the FocusKey registration for it.
    package final class Container: NSView {
        let live: Render3DView
        init(device: RenderDevice) {
            live = Render3DView(device: device)
            super.init(frame: .zero)
            live.frame = bounds
            live.autoresizingMask = [.width, .height]
            addSubview(live)
        }
        @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

        package override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil {
                FocusKey.shared.register(self) { [weak self] in
                    guard let live = self?.live, live.model != nil else { return false }
                    live.frameModel()
                    return true
                }
            } else {
                FocusKey.shared.unregister(self)
            }
        }
    }

    package final class Coordinator {
        var gpuID: ObjectIdentifier?
        var mode: Model3DViewMode?
        var lighting: Model3DLighting?
        var pins: [Object3DPin] = []
        var guides = GuideCurves()
        var guideDraft: [SIMD3<Float>] = []
        var density = DensityPaint()
        var picks = false
        var lines = Lines3D()
        var extraMarkers: [Marker3D] = []
        var edit: Model3DEditHooks?
        var onPick: ((SIMD3<Float>, SIMD3<Float>) -> Void)?
        var onAccumulation: ((Int, Int) -> Void)?
    }

    package func makeCoordinator() -> Coordinator { Coordinator() }

    package func makeNSView(context: Context) -> Container {
        // Only reached with a device: callers check RenderDevice.shared first.
        let container = Container(device: RenderDevice.shared!)
        var s = RenderSettings()
        s.background = .transparent
        lighting.apply(to: &s)
        s.rayTracing.samples = Self.refineSamples
        container.live.settings = s
        context.coordinator.lighting = lighting
        let c = context.coordinator
        container.live.onAccumulation = { [c] done, target in
            Model3DLiveView.lastAccumulation = (done, target)
            c.onAccumulation?(done, target)
        }
        container.live.onEditPress = { [c] p, m in c.edit?.press(p, m) ?? false }
        container.live.onEditDrag = { [c] p in c.edit?.drag(p) }
        container.live.onEditRelease = { [c] p in c.edit?.release(p) }
        container.live.onClick = { [c] p, m in c.edit?.click(p, m) }
        return container
    }

    package func updateNSView(_ container: Container, context: Context) {
        let c = context.coordinator
        let view = container.live
        handle?.view = view
        if c.gpuID != ObjectIdentifier(model.gpu) {
            c.gpuID = ObjectIdentifier(model.gpu)
            view.model = model.gpu
            view.picking = model.picking
        }
        if c.mode != mode {
            c.mode = mode
            var s = view.settings
            s.viewMode = mode.renderMode
            view.settings = s
        }
        if c.lighting != lighting {
            c.lighting = lighting
            var s = view.settings
            lighting.apply(to: &s)
            s.rayTracing.samples = Self.refineSamples
            view.settings = s
        }
        c.onAccumulation = onAccumulation
        c.edit = edit
        if c.lines != lines {
            c.lines = lines
            view.lines = lines
        }
        if c.pins != pins || c.guides != guides || c.guideDraft != guideDraft || c.density != density
            || c.extraMarkers != extraMarkers {
            c.extraMarkers = extraMarkers
            c.pins = pins
            c.guides = guides
            c.guideDraft = guideDraft
            c.density = density
            view.markers = Self.markers(pins: pins, guides: guides, draft: guideDraft, density: density, bounds: model.bounds,
                                     extraMarkers: extraMarkers)
        }
        c.onPick = onPick
        let picks = onPick != nil
        if c.picks != picks {
            c.picks = picks
            view.onPick = picks ? { [c] hit in c.onPick?(hit.position, hit.normal) } : nil
        }
    }

    package static func dismantleNSView(_ container: Container, coordinator: Coordinator) {
        FocusKey.shared.unregister(container)
    }

    private static let green = linear(.systemGreen), orange = linear(.systemOrange)
    private static let drawnBlue = linear(.systemBlue), foundPurple = linear(.systemPurple),
                       draftYellow = linear(.systemYellow)

    private static func linear(_ color: NSColor) -> SIMD4<Float> {
        let space = NSColorSpace(cgColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!)!
        let c = color.usingColorSpace(space) ?? color
        return SIMD4(Float(c.redComponent), Float(c.greenComponent), Float(c.blueComponent), 1)
    }

    /// One marker row per pin with a position (a batch, one array).
    package static func markers(_ pins: [Object3DPin]) -> [Marker3D] {
        var out = [Marker3D]()
        out.reserveCapacity(pins.count)
        for pin in pins where pin.position.count == 3 {
            let p = pin.position
            let n = pin.normal.count == 3 ? pin.normal : [0, 1, 0]
            out.append(Marker3D(position: SIMD3(Float(p[0]), Float(p[1]), Float(p[2])),
                                normal: SIMD3(Float(n[0]), Float(n[1]), Float(n[2])),
                                color: pin.resolved ? green : orange))
        }
        return out
    }

    /// Dot size and spacing of a guide line, relative to the default marker radius.
    static let guideDotScale: Float = 0.35, guideDotSpacing: Float = 0.6, draftPointScale: Float = 0.6

    /// Every marker of the viewer in one batch: the pins, then guide dots (a dot every 0.6 × the marker radius along
    /// each straight segment, the loop's closing segment included) and the draft curve's points. A dot's normal is
    /// the direction from the model's centre to it, which is close enough to lift it off the surface.
    package static func markers(pins: [Object3DPin], guides: GuideCurves, draft: [SIMD3<Float>],
                        density: DensityPaint = DensityPaint(), bounds: Bounds3D,
                        extraMarkers: [Marker3D] = []) -> [Marker3D] {
        var out = baseMarkers(pins: pins, guides: guides, draft: draft, density: density, bounds: bounds)
        out.append(contentsOf: extraMarkers)
        return out
    }

    private static func baseMarkers(pins: [Object3DPin], guides: GuideCurves, draft: [SIMD3<Float>], density: DensityPaint,
                                bounds: Bounds3D) -> [Marker3D] {
        var out = markers(pins)
        if guides.isEmpty && draft.isEmpty && density.isEmpty { return out }
        let radius = Marker3D.defaultRadius(boundsRadius: bounds.radius)
        let step = max(radius * guideDotSpacing, 1e-6)
        let centre = bounds.center
        func dot(_ p: SIMD3<Float>, _ color: SIMD4<Float>, _ scale: Float) {
            let d = p - centre
            let len = simd_length(d)
            out.append(Marker3D(position: p, normal: len > 1e-9 ? d / len : SIMD3(0, 1, 0), color: color, scale: scale))
        }
        func segment(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ color: SIMD4<Float>) {
            let n = max(1, Int((simd_length(b - a) / step).rounded(.up)))
            for k in 0..<n { dot(a + (b - a) * (Float(k) / Float(n)), color, guideDotScale) }
        }
        for c in 0..<guides.count {
            let r = guides.range(c)
            guard r.count >= 2 else { continue }
            let color = guides.labels[c].isEmpty ? drawnBlue : foundPurple
            for i in r.lowerBound..<(r.upperBound - 1) { segment(guides.point(i), guides.point(i + 1), color) }
            if guides.closed[c] { segment(guides.point(r.upperBound - 1), guides.point(r.lowerBound), color) }
            else { dot(guides.point(r.upperBound - 1), color, guideDotScale) }
        }
        if draft.count >= 2 { for i in 0..<(draft.count - 1) { segment(draft[i], draft[i + 1], draftYellow) } }
        for p in draft { dot(p, draftYellow, draftPointScale) }
        // Each detail stamp: a ring of dots on the plane through its centre, perpendicular to the approximate normal.
        for s in 0..<density.count {
            let p = density.point(s), r = density.radius[s]
            let color = density.factor[s] > 1 ? green : orange
            let d = p - centre
            let len = simd_length(d)
            let n = len > 1e-9 ? d / len : SIMD3<Float>(0, 1, 0)
            let ref: SIMD3<Float> = abs(n.y) < 0.9 ? SIMD3(0, 1, 0) : SIMD3(1, 0, 0)
            let u = simd_normalize(simd_cross(n, ref)), w = simd_cross(n, u)
            for k in 0..<detailRingDots {
                let a = 2 * Float.pi * Float(k) / Float(detailRingDots)
                out.append(Marker3D(position: p + (u * cos(a) + w * sin(a)) * r, normal: n, color: color, scale: 0.3))
            }
            out.append(Marker3D(position: p, normal: n, color: color, scale: 0.5))
        }
        return out
    }
    static let detailRingDots = 20
}
