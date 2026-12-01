import AppKit
import SwiftUI

/// SwiftUI wrapper. Pass a model (nil = empty), settings and an optional camera binding. When the binding holds a
/// camera it drives the view's camera, and gestures, animations and re-framing write back into it. The coordinator
/// holds the NSView, so the app can call `frameModel()` (the F key) later.
public struct Render3DSceneView: NSViewRepresentable {
    var model: GPUModel?
    var settings: RenderSettings
    var camera: Binding<OrbitCamera?>

    public init(model: GPUModel?, settings: RenderSettings = .init(), camera: Binding<OrbitCamera?> = .constant(nil)) {
        self.model = model
        self.settings = settings
        self.camera = camera
    }

    /// Holds the view so callers can reach it (`frameModel()`), and the current binding for write-backs.
    @MainActor public final class Coordinator {
        public fileprivate(set) var view: Render3DView?
        fileprivate var camera: Binding<OrbitCamera?> = .constant(nil)
        /// True while SwiftUI is inside `updateNSView`, where a binding must not be written synchronously.
        fileprivate var updating = false

        /// F: animates the camera to frame the model.
        public func frameModel(animated: Bool = true) { view?.frameModel(animated: animated) }

        fileprivate func write(_ camera: OrbitCamera) {
            if updating {
                let binding = self.camera
                DispatchQueue.main.async { binding.wrappedValue = camera }
            } else {
                self.camera.wrappedValue = camera
            }
        }
    }

    public func makeCoordinator() -> Coordinator { Coordinator() }

    public func makeNSView(context: Context) -> Render3DView {
        let device = RenderDevice.shared!   // callers only show this view on a Metal 4 Mac
        let view = Render3DView(device: device)
        context.coordinator.view = view
        view.onCameraChange = { [weak coordinator = context.coordinator] in coordinator?.write($0) }
        return view
    }

    public func updateNSView(_ view: Render3DView, context: Context) {
        let coordinator = context.coordinator
        coordinator.camera = camera
        coordinator.updating = true
        defer { coordinator.updating = false }
        let modelChanged = view.model !== model
        view.model = model          // re-frames (and reports the new camera) when the bounds change
        view.settings = settings
        if !modelChanged, let wanted = camera.wrappedValue, wanted != view.camera { view.camera = wanted }
    }
}
