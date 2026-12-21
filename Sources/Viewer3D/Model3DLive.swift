import AIStudioLibrary
import AppKit
import Foundation
import MGDesign
import Render3D
import Retopo
import SwiftUI
import simd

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
    static var refineSamples: Int { Model3DLive.refineSamples }

    /// Render3DView is final, so this holds it and does the FocusKey registration for it.
    package final class Container: NSView, Model3DViewSource {
        let live: Render3DView
        /// The model shown (the handle's bounds and picking).
        package var liveModel: LiveModel3D?
        package var orbitCamera: OrbitCamera { live.camera }
        package var orbitGoal: OrbitCamera { live.cameraGoal }
        package var viewSize: SIMD2<Float> { live.viewportSize }
        package func moveCamera(to goal: OrbitCamera) { live.move(to: goal) }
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
            Model3DLive.lastAccumulation = (done, target)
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
        handle?.source = container
        if c.gpuID != ObjectIdentifier(model.gpu) {
            c.gpuID = ObjectIdentifier(model.gpu)
            view.model = model.gpu
            view.picking = model.picking
            container.liveModel = model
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
            view.markers = Model3DMarkers.markers(pins: pins, guides: guides, draft: guideDraft, density: density, bounds: model.bounds,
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

}
