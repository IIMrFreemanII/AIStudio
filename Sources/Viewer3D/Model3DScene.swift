import AIStudioLibrary
import AppKit
import Foundation
import Render3D
import Retopo
import simd

// The live viewer's model, camera handle, view modes, lighting and markers: plain data and Render3D, no UI. The
// viewer itself is the app's (`Render3DViewportHost` in a MetalGraphics tree).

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


/// What the live viewer's handle reads: the viewport showing the model (the app's `Render3DViewportHost` adapter).
@MainActor package protocol Model3DViewSource: AnyObject {
    /// The camera now, and where it is heading (the end of a running move).
    var orbitCamera: OrbitCamera { get }
    var orbitGoal: OrbitCamera { get }
    /// The viewer's size in points.
    var viewSize: SIMD2<Float> { get }
    /// The model shown: its bounds and its triangles for picking (nil while none is loaded).
    var liveModel: LiveModel3D? { get }
    func moveCamera(to goal: OrbitCamera)
}

/// A way for the bar's stills, the agent's tools and the retopology to reach the live viewer's camera and shape.
@MainActor package final class Model3DViewHandle {
    package init() {}
    package weak var source: (any Model3DViewSource)?
    /// The viewer is showing a model.
    package var isLive: Bool { source?.liveModel != nil }
    /// Where the viewer's camera is (or is going, in a running move).
    package var camera: Camera3D? { source.map { $0.orbitGoal.camera } }
    package var orbit: OrbitCamera? { source?.orbitGoal }
    package var bounds: Bounds3D? { source?.liveModel?.bounds }
    /// The model's triangles, for the retopology's visibility tests.
    package var picking: PickingMesh? { source?.liveModel?.picking }
    /// Moves the viewer's camera to `shot` around the model; false without a viewer and model.
    @discardableResult package func move(to shot: CameraShot) -> Bool {
        guard let source, let bounds else { return false }
        source.moveCamera(to: shot.orbit(bounds, fieldOfView: source.orbitCamera.fieldOfView))
        return true
    }
    /// World to clip space for the current camera and view size (what CagePick wants).
    package var viewProjection: simd_float4x4? {
        source.map { Render3DFrameDriver.viewProjection(camera: $0.orbitCamera.camera, viewSize: $0.viewSize) }
    }
    package var viewportSize: SIMD2<Float>? { source?.viewSize }
    /// The camera's current position (not its goal).
    package var cameraPosition: SIMD3<Float>? { source?.orbitCamera.camera.position }
    /// The world-space ray through a point of the view (points, y up).
    package func ray(_ point: CGPoint) -> (origin: SIMD3<Float>, direction: SIMD3<Float>)? {
        source.map { Render3DFrameDriver.ray(through: SIMD2(Float(point.x), Float(point.y)), camera: $0.orbitCamera.camera,
                                             viewSize: $0.viewSize) }
    }
    /// The model surface under a point of the view, through the model's picking mesh.
    package func surfaceHit(_ point: CGPoint) -> PickHit? {
        guard let picking, let r = ray(point) else { return nil }
        return picking.intersect(origin: r.origin, direction: r.direction)
    }
    /// The viewer's width / height; 1 when unknown.
    package var aspect: Float {
        guard let s = source?.viewSize, s.x > 0, s.y > 0 else { return 1 }
        return s.x / s.y
    }
}

package enum Model3DViewMode: String, CaseIterable, Identifiable {
    case textured, clay, wireframe, normals
    case baseColor = "base_color", roughness, metallic, occlusion = "ao", uvChecker = "uv_checker"
    package var id: String { rawValue }
    package var title: String {
        switch self {
        case .textured: return "Textured"
        case .clay: return "Clay"
        case .wireframe: return "Wireframe"
        case .normals: return "Normals"
        case .baseColor: return "Base Color"
        case .roughness: return "Roughness"
        case .metallic: return "Metallic"
        case .occlusion: return "AO"
        case .uvChecker: return "UV Checker"
        }
    }
    /// The views in the bars' segmented picker.
    package static let main: [Model3DViewMode] = [.textured, .clay, .wireframe, .normals]
    /// The material views, in the bars' Inspect menu.
    package static let inspect: [Model3DViewMode] = [.baseColor, .roughness, .metallic, .occlusion, .uvChecker]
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
    package var rayTraceWhileMoving = true
    /// MetalFX frame interpolation of those moving frames when they can't keep up with the display (auto mode).
    package var smoothMotion = true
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
    package func apply(to s: inout RenderSettings) {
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


/// The ray-tracing samples a still viewer refines to, and the last report of any viewer (the smokes read it).
package enum Model3DLive {
    package static let refineSamples = 64
    package nonisolated(unsafe) static var lastAccumulation: (done: Int, target: Int)?
}

/// The viewer's markers: pins, guide loops (drawn and found), the loop being drawn and detail stamps.
package enum Model3DMarkers {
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

/// A line of a viewer's menu: a section's header, a choice or a separator.
package enum Model3DMenuLine: Equatable, Sendable {
    case header(String)
    case item(id: String, title: String, checked: Bool, enabled: Bool)
    case separator
}

extension Model3DLighting {
    /// Ray tracing works on this GPU.
    package static var rayTracingSupported: Bool { RenderDevice.shared?.supportsRayTracing ?? false }

    /// The Lighting menu: the environment, the light rig, the ground shadow, ray tracing and the lens effects.
    package var menu: [Model3DMenuLine] {
        let rt = Self.rayTracingSupported
        var out: [Model3DMenuLine] = [.header("Environment")]
        for e in BundledEnvironment.allCases {
            out.append(.item(id: "environment:\(e.rawValue)", title: e.title, checked: environment == e, enabled: true))
        }
        out.append(.header("Lights"))
        for r in LightRig.allCases { out.append(.item(id: "rig:\(r.rawValue)", title: r.title, checked: rig == r, enabled: true)) }
        out.append(.separator)
        out.append(.item(id: "ground", title: "Ground shadow", checked: ground, enabled: true))
        out.append(.item(id: "rayTracing", title: "Ray tracing", checked: rayTracing && rt, enabled: rt))
        out.append(.item(id: "whileMoving", title: "Ray trace while moving", checked: rayTraceWhileMoving && rayTracing && rt,
                         enabled: rayTracing && rt))
        out.append(.item(id: "smooth", title: "Smooth motion (frame interpolation)",
                         checked: smoothMotion && rayTraceWhileMoving && rayTracing && rt, enabled: rayTraceWhileMoving && rayTracing && rt))
        out.append(.header("Effects"))
        out.append(.item(id: "depthOfField", title: "Depth of field (focus on the model)", checked: depthOfField, enabled: true))
        out.append(.item(id: "bloom", title: "Bloom", checked: bloom, enabled: true))
        out.append(.item(id: "vignette", title: "Vignette", checked: vignette, enabled: true))
        return out
    }

    /// The menu's help.
    package static var menuHelp: String {
        rayTracingSupported ? "The environment, the lights, the ground shadow, ray tracing and lens effects"
            : "The environment, the lights, the shadow on the ground and lens effects. Ray tracing needs a GPU with ray tracing"
    }

    /// Chooses a Lighting entry by its id (`menu`'s); false for an id that isn't one, or is off.
    @discardableResult package mutating func choose(_ id: String) -> Bool {
        let rt = Self.rayTracingSupported
        if id.hasPrefix("environment:") {
            guard let e = BundledEnvironment(rawValue: String(id.dropFirst(12))) else { return false }
            environment = e
            return true
        }
        if id.hasPrefix("rig:") {
            guard let r = LightRig(rawValue: String(id.dropFirst(4))) else { return false }
            rig = r
            return true
        }
        switch id {
        case "ground": ground.toggle()
        case "rayTracing": guard rt else { return false }; rayTracing.toggle()
        case "whileMoving": guard rt && rayTracing else { return false }; rayTraceWhileMoving.toggle()
        case "smooth": guard rt && rayTracing && rayTraceWhileMoving else { return false }; smoothMotion.toggle()
        case "depthOfField": depthOfField.toggle()
        case "bloom": bloom.toggle()
        case "vignette": vignette.toggle()
        default: return false
        }
        return true
    }

    /// The settings a live viewer draws with: these lights, `mode`'s view, a transparent background (the app's own
    /// backdrop shows through), refining to `Model3DLive.refineSamples` while still.
    package func viewerSettings(_ mode: Model3DViewMode) -> RenderSettings {
        var s = RenderSettings()
        s.background = .transparent
        apply(to: &s)
        s.rayTracing.samples = Model3DLive.refineSamples
        s.viewMode = mode.renderMode
        return s
    }
}

extension Model3DViewMode {
    /// The Inspect menu: the material views.
    package static func inspectMenu(_ current: Model3DViewMode) -> [Model3DMenuLine] {
        inspect.map { .item(id: $0.rawValue, title: $0.title, checked: current == $0, enabled: true) }
    }
}
