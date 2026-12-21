import AIStudioLibrary
import AppKit
import Foundation
import MetalGraphicsAutomation
import MetalGraphicsLib
import MGSurfaces
import Render3D
import Viewer3D

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// The 3D viewers' commands (docs/Automation.md ▸ 3D viewer), on the paths their controls take: the camera as a drag
/// and F move it, the bar's views and Lighting menu, and a still of what the viewer shows. A viewer is named by its id
/// (`result`, `viewer`, `chat-viewer`, `file`, `object`, `object-compare`); without one, the first that shows a model.
extension AIStudioAutomation {
    static var viewer3DCommands: [String: AutomationHost.Command] {
        [
            "viewer3d.inspect": { _ in try viewer3DInspect() },
            "viewer3d.orbit": { a in
                let slot = try viewer3DSlot(a)
                let frames = slot.host?.framesDrawn ?? 0
                guard let host = slot.host, let bounds = slot.liveModel?.bounds else {
                    throw AutomationError("invalid_state", "The viewer shows no model yet.")
                }
                if a["dx"].number != nil || a["dy"].number != nil {
                    // A drag across the viewport, in points (y down).
                    host.orbit(by: SIMD2(Float(a["dx"].number ?? 0), Float(a["dy"].number ?? 0)))
                } else {
                    // The camera moved to a shot around the model, as the agent's set_camera does.
                    var shot = CameraShot(host.cameraGoal)
                    if let v = a["azimuth"].number { shot.azimuth = Float(v) }
                    if let v = a["elevation"].number { shot.elevation = Float(v) }
                    if let v = a["zoom"].number { shot.zoom = Float(v) }
                    shot = CameraShot(azimuth: shot.azimuth, elevation: shot.elevation, zoom: shot.zoom)
                    host.move(to: shot.orbit(bounds, fieldOfView: host.cameraGoal.fieldOfView), animated: a["animated"].bool ?? false)
                }
                return try await viewer3DSettled(slot, since: frames)
            },
            "viewer3d.frame": { a in
                let slot = try viewer3DSlot(a)
                let frames = slot.host?.framesDrawn ?? 0
                guard let host = slot.host, slot.liveModel != nil else {
                    throw AutomationError("invalid_state", "The viewer shows no model yet.")
                }
                // F in the viewport.
                host.frameModel(animated: a["animated"].bool ?? false)
                return try await viewer3DSettled(slot, since: frames)
            },
            "viewer3d.lighting": { a in
                let slot = try viewer3DSlot(a)
                let frames = slot.host?.framesDrawn ?? 0
                let bridge = try viewer3DBridge()
                if let view = a["view"].string {
                    // The bar's segmented control, or the Inspect menu.
                    try did(bridge.perform(.mode(slot.id, view)),
                            "view is textured, clay, wireframe, normals, base_color, roughness, metallic, ao or uv_checker.")
                }
                if let entry = a["entry"].string {
                    // An entry of the Lighting menu.
                    try did(bridge.perform(.lighting(slot.id, entry)),
                            "\(entry) is not one of the Lighting menu's entries, or it is off (viewer3d.inspect lists them).")
                }
                return try await viewer3DSettled(slot, since: frames)
            },
            "viewer3d.capture": { a in
                let slot = try viewer3DSlot(a)
                let long = Int(a["size"].number ?? 1024)
                guard (64...4096).contains(long) else { throw AutomationError("invalid_argument", "size is 64…4096 pixels.") }
                // Render ▸ Still from the viewer's camera, into a temporary file (no save panel).
                let dest = FileManager.default.temporaryDirectory.appendingPathComponent("viewer3d-\(UUID().uuidString).png")
                do {
                    let (w, h) = try await slot.capture(to: dest, long: long)
                    return ["path": .string(dest.path), "width": .number(Double(w)), "height": .number(Double(h)),
                            "viewer": viewer3DState(slot)]
                } catch {
                    throw AutomationError("invalid_state", error.localizedDescription)
                }
            },
        ]
    }

    static func viewer3DBridge() throws -> Viewer3DBridge {
        guard let bridge = Viewer3DBridge.current else { throw AutomationError("not_ready", "The main window has not opened yet.") }
        return bridge
    }

    /// The viewer named by `viewer`, else the first that shows a model.
    static func viewer3DSlot(_ a: AutomationValue) throws -> Viewer3DSlot {
        let bridge = try viewer3DBridge()
        if let id = a["viewer"].string {
            guard let slot = bridge.slots[id] else {
                throw AutomationError("not_found", "No viewer \(id): \(bridge.slots.keys.sorted().joined(separator: ", ")).")
            }
            return slot
        }
        let order = [Viewer3DBridge.object, Viewer3DBridge.objectCompare, Viewer3DBridge.viewer, Viewer3DBridge.chatViewer,
                     Viewer3DBridge.result, Viewer3DBridge.file]
        guard let slot = order.compactMap({ bridge.slots[$0] }).first(where: { $0.liveModel != nil }) else {
            throw AutomationError("invalid_state", "No viewer shows a model (viewer3d.inspect).")
        }
        return slot
    }

    /// The window drew the change (its next frame takes the camera and settings), and the camera settled (a move
    /// animates 0.25 s); then the viewer as it is.
    private static func viewer3DSettled(_ slot: Viewer3DSlot, since frames: Int) async throws -> AutomationValue {
        for _ in 0..<80 {
            try await Task.sleep(for: .milliseconds(25))
            if let host = slot.host, host.framesDrawn > frames, host.camera == host.cameraGoal { break }
        }
        return viewer3DState(slot)
    }

    static func viewer3DState(_ slot: Viewer3DSlot) -> AutomationValue {
        let pane = slot.pane
        var out: [String: AutomationValue] = [
            "id": .string(slot.id), "file": slot.shown.map { .string($0.path) } ?? .null,
            "live": .bool(pane.live), "loading": .bool(pane.loading), "empty": .string(pane.emptyTitle),
            "view": .string(slot.mode.rawValue), "status": .string(pane.status), "busy": .bool(pane.busy),
            "lighting": .array(pane.lighting.filter { $0.kind == .item }.map { e in
                ["entry": .string(e.id), "title": .string(e.title), "checked": .bool(e.checked), "enabled": .bool(e.enabled)]
            }),
            "editing": .bool(slot.edit != nil), "picks": .bool(slot.onPick != nil),
        ]
        if let live = slot.liveModel {
            out["faces"] = .number(Double(live.faces))
            out["vertices"] = .number(Double(live.vertices))
        }
        if let host = slot.host {
            let c = host.camera
            let shot = CameraShot(c)
            out["camera"] = ["azimuth": .number(Double(shot.azimuth)), "elevation": .number(Double(shot.elevation)),
                             "zoom": .number(Double(shot.zoom)), "distance": .number(Double(c.distance)),
                             "target": .array([c.target.x, c.target.y, c.target.z].map { .number(Double($0)) })]
            let acc = host.accumulation
            out["samples"] = ["done": .number(Double(acc.done)), "target": .number(Double(acc.target))]
            out["size"] = .array([host.viewSize.x, host.viewSize.y].map { .number(Double($0)) })
            out["framesDrawn"] = .number(Double(host.framesDrawn))
        }
        return .object(out)
    }

    static func viewer3DInspect() throws -> AutomationValue {
        let bridge = try viewer3DBridge()
        return ["viewers": .array(bridge.slots.keys.sorted().compactMap { bridge.slots[$0].map(viewer3DState) })]
    }
}
