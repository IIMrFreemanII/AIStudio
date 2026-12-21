import AIStudioLibrary
import Foundation
import MovieCore
import Observation
import Render3D
import Retopo
import RetopoIO
import Viewer3D

/// An open 3D object: the project as edited, the job running for it, and what the workspace shows.
@MainActor @Observable
package final class Object3DDocument: Identifiable {
    package let id: UUID
    package var project: Object3DProject
    /// What was last written to disk.
    @ObservationIgnored var saved: Object3DProject?
    /// The object's folder (files in the project are relative to it).
    package let folder: URL
    /// One job at a time (making, adjusting, importing).
    package var job: Object3DJob?
    package var error: String?
    /// Work waiting for the user's OK on its cost.
    package var pendingGate: CostGate?
    /// The version shown beside the current one (Compare); nil when not comparing.
    package var compareWith: Int?
    /// Clicking the model adds a pin.
    package var pinMode = false { didSet { if pinMode { guideMode = false; detailMode = false; retopoMode = false } } }
    /// Clicking the model draws a guide loop (exclusive with `pinMode`).
    package var guideMode = false {
        didSet {
            if guideMode { pinMode = false; detailMode = false; retopoMode = false }
            if !guideMode { guideDraft = []; guideStatus = nil }
        }
    }
    /// The guide curve being drawn: surface points in the model's own space.
    package var guideDraft: [SIMD3<Float>] = []
    /// Clicking the model stamps more or fewer quads there (exclusive with `pinMode` and `guideMode`).
    package var detailMode = false { didSet { if detailMode { pinMode = false; guideMode = false; retopoMode = false } } }
    /// Edit the quads by hand on top of the model (exclusive with the other three modes). Turning it off drops the session.
    package var retopoMode = false {
        didSet {
            if retopoMode { pinMode = false; guideMode = false; detailMode = false } else { retopo = nil }
        }
    }
    /// The open retopology session; nil until a cage is loaded.
    package var retopo: RetopoState?
    /// A cage is being loaded (or made) for the retopology.
    package var retopoLoading = false
    /// The stamp makes more quads (true) or fewer (false).
    package var detailMore = true
    /// Stamp radius as a fraction of the model's bounding radius.
    package var detailSize: Float = 0.08
    /// One line about the last "Find character loops" run; nil before one.
    package var guideStatus: String?
    /// "Find character loops" is running.
    package var findingLoops = false
    package var viewMode: Model3DViewMode = .textured
    package var lighting = Model3DLighting()
    /// The live viewer's handle (camera and shape); the main viewer fills it in.
    @ObservationIgnored package let viewHandle = Model3DViewHandle()
    /// The agent's last camera (used for renders when there is no live viewer).
    package var cameraShot: CameraShot?
    /// The object's agent chat, kept by the app (a chat document, also in its helper chats while the object is open);
    /// the app reads it back typed as `chat`.
    package var agentChat: AnyObject?

    package init(project: Object3DProject, saved: Object3DProject? = nil, folder: URL) {
        id = project.id
        self.project = project
        self.saved = saved
        self.folder = folder
    }

    package func url(_ relative: String) -> URL { folder.appendingPathComponent(relative) }
    package func glbURL(_ v: Object3DVersion) -> URL { url(v.glb) }
    package func usdzURL(_ v: Object3DVersion) -> URL? { v.usdz.map { url($0) } }

    /// Changed since it was written (the modification date set on save doesn't count).
    var isDirty: Bool {
        guard var s = saved else { return true }
        s.modified = project.modified
        return s != project
    }
    package var isBusy: Bool { job != nil }
}

/// Work running for an object: what it is, its latest status line, and how to stop it.
package struct Object3DJob {
    let id = UUID()
    package var title: String
    package var detail: String = ""
    /// Stops the work (Stop button).
    var cancel: (@MainActor () -> Void)?

    package init(title: String, detail: String = "", cancel: (@MainActor () -> Void)? = nil) {
        self.title = title; self.detail = detail; self.cancel = cancel
    }
}

/// Hunyuan3D settings for making a model from a picture.
package struct Object3DMakeSettings: Equatable {
    package var faces = 40000
    package var texture = true
    package var textureSize = "2048"   // "2048" | "4096"
    var seed = 0

    package init() {}
}

/// One mesh-ops change (all fields at once make one new version).
package struct Object3DAdjust: Equatable {
    package var rotate: [Double] = [0, 0, 0]   // degrees about X, Y, Z
    package var size: Double = 0               // metres along sizeAxis; 0 keeps
    package var sizeAxis = "height"            // height | width | depth | longest
    package var pivot = "keep"                 // keep | bottom | center | ground
    package var faces = 0                      // 0 keeps

    package init() {}

    /// Nothing would change.
    package var isEmpty: Bool {
        rotate.allSatisfy { $0 == 0 } && size <= 0 && pivot == "keep" && faces <= 0
    }

    /// "Rotated X 90° · height 120 cm · pivot at the bottom · 20,000 faces": only the parts that change.
    package var summary: String {
        var parts: [String] = []
        func num(_ v: Double) -> String {
            v == v.rounded() ? String(Int(v)) : String(format: "%.1f", v)
        }
        let axes = ["X", "Y", "Z"]
        let turned = (0..<min(3, rotate.count)).filter { rotate[$0] != 0 }.map { "\(axes[$0]) \(num(rotate[$0]))°" }
        if !turned.isEmpty { parts.append("Rotated " + turned.joined(separator: ", ")) }
        if size > 0 {
            let cm = (size * 100 * 10).rounded() / 10
            parts.append("\(sizeAxis) \(num(cm)) cm")
        }
        switch pivot {
        case "bottom": parts.append("pivot at the bottom")
        case "center": parts.append("pivot at the centre")
        case "ground": parts.append("on the ground")
        default: break
        }
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.locale = Locale(identifier: "en_US")
        if faces > 0 {
            parts.append("\(f.string(from: NSNumber(value: faces)) ?? "\(faces)") faces")
        }
        return parts.joined(separator: " · ")
    }
}

extension RetopoSettings {
    /// "Quad remesh, about 5,000 quads · symmetry X · no normal map · soft edges": the parts after the first only when
    /// they apply. `used` is the mirror plane the remesher found or was given.
    package func summary(used: SymmetryAxis?) -> String {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.locale = Locale(identifier: "en_US")
        var q = "Quad remesh, about \(f.string(from: NSNumber(value: targetQuads)) ?? "\(targetQuads)") quads"
        if let used {
            q += " · symmetry \(used.rawValue.uppercased())"
        } else if symmetry == .auto {
            q += " · no symmetry found"
        }
        if !normalMap { q += " · no normal map" }
        if !sharpEdges { q += " · soft edges" }
        if hardSurface { q += supportLoops ? " · hard surface with support loops" : " · hard surface" }
        if triangles { q += " · triangles" }
        if !guides.isEmpty { q += " · \(guides.count) guide loop\(guides.count == 1 ? "" : "s")" }
        if adaptive > 0 { q += " · adaptive" }
        if layout == .patches { q += " · patch layout" }
        if !density.isEmpty { q += " · \(density.count) detail stamp\(density.count == 1 ? "" : "s")" }
        if characterLoops { q += " · face and body loops" }
        return q
    }
}
