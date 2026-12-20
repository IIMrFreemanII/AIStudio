import AppKit
import Foundation
import MetalGraphicsAutomation
import MetalGraphicsLib
import MGSurfaces

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// The results pane's and the viewer's commands (docs/Automation.md ▸ Results and the viewer), on the paths their
/// buttons, the strip and the keys take.
extension AIStudioAutomation {
    static var resultsCommands: [String: AutomationHost.Command] {
        [
            "results.inspect": { _ in try resultsInspect() },
            "results.show": { a in
                let (model, bridge) = try results()
                let outputs = model.active.outputs
                guard let r = a["id"].string.flatMap({ id in outputs.first { $0.id.uuidString == id } })
                    ?? a["index"].number.flatMap({ i in outputs.reversed().dropFirst(Int(i)).first }) else {
                    throw AutomationError("invalid_argument", "results.show needs id or index (0 the newest) of one of the tab's results (results.inspect).")
                }
                bridge.perform(a["open"].bool == true ? .showAndOpen(r.id.uuidString) : .show(r.id.uuidString))
                return try resultsInspect()
            },
            "results.reveal": { _ in
                let (model, bridge) = try results()
                try did(model.active.displayedURL != nil, "The pane shows no file.")
                bridge.perform(.reveal)
                return try resultsInspect()
            },
            "results.copy": { _ in
                let (model, bridge) = try results()
                try did(model.active.displayedImage != nil, "The pane shows no picture.")
                bridge.perform(.copyImage)
                return try resultsInspect()
            },
            "results.hide": { _ in
                let (_, bridge) = try results()
                bridge.perform(.hide)
                return try resultsInspect()
            },
            "viewer.open": { _ in
                let (model, bridge) = try results()
                try did(model.displayedResult != nil, "Nothing to open: the pane shows no result.")
                bridge.perform(.openViewer)
                return try resultsInspect()
            },
            "viewer.step": { a in
                let (model, bridge) = try results()
                try did(model.viewerResult != nil, "The viewer is closed (viewer.open).")
                guard let by = a["by"].number.map(Int.init), by != 0 else {
                    throw AutomationError("invalid_argument", "viewer.step needs by: 1 for the next result, -1 for the previous.")
                }
                bridge.perform(.step(by))
                return try resultsInspect()
            },
            "viewer.zoom": { a in
                let (model, _) = try results()
                try did(model.viewerResult != nil, "The viewer is closed (viewer.open).")
                let v = ResultsStore.shared.viewer
                switch a["to"].string {
                case "in": v.zoom = v.zoom.stepped(1, fit: v.fit)
                case "out": v.zoom = v.zoom.stepped(-1, fit: v.fit)
                case "actual": v.zoom = v.zoom.zoomed(to: 1 / max(v.fit, 0.001), fit: v.fit)
                case "fit": v.zoom = .fitted
                default: throw AutomationError("invalid_argument", "viewer.zoom needs to: in, out, actual or fit.")
                }
                return try resultsInspect()
            },
            "viewer.close": { _ in
                let (model, bridge) = try results()
                try did(model.viewerResult != nil, "The viewer is closed.")
                bridge.perform(.closeViewer)
                return try resultsInspect()
            },
        ]
    }

    /// The pane (what it shows, its title, the strip) and the viewer (its result, place, size and zoom).
    static func resultsInspect() throws -> AutomationValue {
        let (model, _) = try results()
        let p = ResultsStore.shared.model, v = ResultsStore.shared.viewer
        return [
            "pane": [
                "shown": .bool(model.showResultsPane), "collapsed": .bool(p.collapsed), "shows": .string(p.shows.rawValue),
                "title": .string(p.title), "canReveal": .bool(p.canReveal), "canOpenViewer": .bool(p.canOpenViewer),
                "results": .array(model.active.outputs.reversed().map { r in
                    ["id": .string(r.id.uuidString), "kind": .string(r.kind.rawValue), "file": .string(r.url?.lastPathComponent ?? "")]
                }),
            ],
            "viewer": [
                "shown": .bool(v.shown), "shows": .string(v.shows.rawValue), "title": .string(v.title),
                "position": .string(v.position), "size": .string(v.size), "zoom": .number(Double(v.zoom.zoom)),
                "percent": .number(Double(v.zoom.percent(fit: v.fit))), "canPrevious": .bool(v.canPrevious), "canNext": .bool(v.canNext),
            ],
        ]
    }

    private static func results() throws -> (AppModel, ResultsBridge) {
        let model = try ready()
        guard let bridge = ResultsBridge.current else { throw AutomationError("not_ready", "The main window has not opened yet.") }
        return (model, bridge)
    }
}
