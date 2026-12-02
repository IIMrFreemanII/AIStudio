import AIStudioLibrary
import AppKit
import Foundation
import Render3D
import SwiftUI

/// A GLB ready for the live viewer: on the GPU, with a picking BVH and its size.
struct LiveModel3D: @unchecked Sendable {
    let gpu: GPUModel
    let picking: PickingMesh
    let bounds: Bounds3D
    let faces: Int
    let vertices: Int
}

/// Loads GLBs for the live viewer off the main thread and keeps the last 8 (by path + modification date), so Compare
/// and reopening don't load twice. nil when there's no Metal 4 GPU (RenderDevice.shared) or the file can't be read.
enum Model3DLiveCache {
    static let capacity = 8
    private static let lock = NSLock()
    /// Oldest first; keys and models are parallel arrays (a handful of rows, so a linear scan is the right size).
    nonisolated(unsafe) private static var keys: [String] = []
    nonisolated(unsafe) private static var models: [LiveModel3D] = []

    static func key(_ glb: URL) -> String {
        let date = (try? glb.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?
            .timeIntervalSince1970 ?? 0
        return "\(glb.standardizedFileURL.path)|\(date)"
    }

    /// The cached copy of this file, if the cache holds it (no reordering).
    static func cached(_ glb: URL) -> LiveModel3D? {
        let k = key(glb)
        lock.lock()
        defer { lock.unlock() }
        return keys.firstIndex(of: k).map { models[$0] }
    }

    static func load(_ glb: URL) async -> LiveModel3D? {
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
@MainActor final class Model3DViewHandle {
    weak var view: Render3DView?
    /// Where the viewer's camera is (or is going, in a running move).
    var camera: Camera3D? { view?.cameraGoal.camera }
    var orbit: OrbitCamera? { view?.cameraGoal }
    var bounds: Bounds3D? { view?.model?.bounds }
    /// Moves the viewer's camera to `shot` around the model; false without a viewer and model.
    @discardableResult func move(to shot: CameraShot) -> Bool {
        guard let view, let bounds else { return false }
        view.move(to: shot.orbit(bounds, fieldOfView: view.camera.fieldOfView))
        return true
    }
    /// The viewer's width / height; 1 when unknown.
    var aspect: Float {
        guard let b = view?.bounds, b.width > 0, b.height > 0 else { return 1 }
        return Float(b.width / b.height)
    }
}

extension Model3DViewMode {
    var renderMode: RenderSettings.ViewMode {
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
struct Model3DLighting: Equatable, Sendable {
    var environment: BundledEnvironment = .studio
    var rig: LightRig = .studio
    var ground = true
    /// Traced shadows, occlusion and reflections; ignored on a GPU without ray tracing. Callers set `samples`.
    var rayTracing = true
    /// While the camera moves: denoised ray-traced frames (MetalFX) instead of raster ones.
    var rayTraceWhileMoving = true
    /// MetalFX frame interpolation of those moving frames when they can't keep up with the display (auto mode).
    var smoothMotion = true
    /// Post effects (off by default): depth of field focused on the orbit target, a soft bloom, a vignette.
    var depthOfField = false
    var bloom = false
    var vignette = false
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
struct Model3DLightingMenu: View {
    @Binding var lighting: Model3DLighting

    var body: some View {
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

/// The live viewer: Render3DView in SwiftUI. `mode` maps to RenderSettings.viewMode (textured → .lit, clay, wireframe,
/// normals); environment .studio, background .transparent (the app's own backdrop shows through, as before).
/// Pins become markers: resolved green, open orange (MG's systemGreen/systemOrange as linear colours).
/// `onPick` (nil = no picking) gets the hit's position and normal. F frames the model: the view registers with
/// FocusKey.shared (Design/FocusKey.swift), so the smallest area under the pointer wins.
struct Model3DLiveView: NSViewRepresentable {
    let model: LiveModel3D
    let mode: Model3DViewMode
    var pins: [Object3DPin] = []
    var onPick: ((SIMD3<Float>, SIMD3<Float>) -> Void)?
    var handle: Model3DViewHandle? = nil
    var lighting = Model3DLighting()
    /// Ray-tracing refinement progress (samples done, target), on the main thread once per frame.
    var onAccumulation: ((Int, Int) -> Void)? = nil
    /// Samples the viewer refines to while it is still.
    static let refineSamples = 64
    /// The last report of any viewer, for the smokes.
    nonisolated(unsafe) static var lastAccumulation: (done: Int, target: Int)?

    /// Render3DView is final, so this holds it and does the FocusKey registration for it.
    final class Container: NSView {
        let live: Render3DView
        init(device: RenderDevice) {
            live = Render3DView(device: device)
            super.init(frame: .zero)
            live.frame = bounds
            live.autoresizingMask = [.width, .height]
            addSubview(live)
        }
        @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

        override func viewDidMoveToWindow() {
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

    final class Coordinator {
        var gpuID: ObjectIdentifier?
        var mode: Model3DViewMode?
        var lighting: Model3DLighting?
        var pins: [Object3DPin] = []
        var picks = false
        var onPick: ((SIMD3<Float>, SIMD3<Float>) -> Void)?
        var onAccumulation: ((Int, Int) -> Void)?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> Container {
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
        return container
    }

    func updateNSView(_ container: Container, context: Context) {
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
        if c.pins != pins {
            c.pins = pins
            view.markers = Self.markers(pins)
        }
        c.onPick = onPick
        let picks = onPick != nil
        if c.picks != picks {
            c.picks = picks
            view.onPick = picks ? { [c] hit in c.onPick?(hit.position, hit.normal) } : nil
        }
    }

    static func dismantleNSView(_ container: Container, coordinator: Coordinator) {
        FocusKey.shared.unregister(container)
    }

    private static let green = linear(.systemGreen), orange = linear(.systemOrange)

    private static func linear(_ color: NSColor) -> SIMD4<Float> {
        let space = NSColorSpace(cgColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!)!
        let c = color.usingColorSpace(space) ?? color
        return SIMD4(Float(c.redComponent), Float(c.greenComponent), Float(c.blueComponent), 1)
    }

    /// One marker row per pin with a position (a batch, one array).
    static func markers(_ pins: [Object3DPin]) -> [Marker3D] {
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
}
