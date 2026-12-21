import Foundation
import MetalGraphicsAutomation
import MetalGraphicsLib
import MGStudios
import MGSurfaces

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// The editor's sheets' commands (docs/Automation.md ▸ The editor's sheets): the XY plot and the mask editor, on the
/// paths their controls take.
extension AIStudioAutomation {
    static var sheetsCommands: [String: AutomationHost.Command] {
        [
            "plot.open": { _ in
                let bridge = try sheets()
                bridge.openPlot()
                return try plotInspect()
            },
            "plot.inspect": { _ in try plotInspect() },
            "gate.inspect": { _ in try gateInspect() },
            "gate.choose": { a in
                _ = try sheets()
                let g = gateModel()
                try did(g.shown, "No cost sheet is open.")
                guard let parallel = a["parallel"].number.map(Int.init), g.plans.contains(where: { $0.parallel == parallel }) else {
                    throw AutomationError("invalid_argument", "gate.choose needs parallel, one of the plans' (gate.inspect lists them).")
                }
                // A click on the plan.
                g.chosen = parallel
                try await Task.sleep(for: .milliseconds(50))
                return try gateInspect()
            },
            "gate.run": { _ in
                let bridge = try sheets()
                if !SheetsStore.shared.gate.shown, let movies = MoviesBridge.current, movies.gateOpen {
                    // The movie's cost sheet, over its workspace.
                    try did(movies.runGate(), "No cost sheet is open.")
                    return try gateInspect()
                }
                if !SheetsStore.shared.gate.shown, let objects = Objects3DBridge.current, objects.gateOpen {
                    // The 3D object's cost sheet, over its workspace (a paid run: only on one the user means).
                    try did(objects.runGate(), "No cost sheet is open.")
                    return try gateInspect()
                }
                try did(SheetsStore.shared.gate.shown && bridge.runGate(), "No cost sheet is open.")
                return try gateInspect()
            },
            "gate.cancel": { _ in
                let bridge = try sheets()
                if !SheetsStore.shared.gate.shown, let movies = MoviesBridge.current, movies.gateOpen {
                    try did(movies.cancelGate(), "No cost sheet is open.")
                } else if !SheetsStore.shared.gate.shown, let objects = Objects3DBridge.current, objects.gateOpen {
                    try did(objects.cancelGate(), "No cost sheet is open.")
                } else {
                    try did(SheetsStore.shared.gate.shown, "No cost sheet is open.")
                    bridge.cancelGate()
                }
                try await Task.sleep(for: .milliseconds(50))
                return try gateInspect()
            },
            "plot.set": { a in
                _ = try sheets()
                let p = SheetsStore.shared.plot
                try did(p.shown, "The XY plot is closed (plot.open).")
                let y = a["axis"].string == "y"
                if let input = a["input"].string {
                    guard input.isEmpty && y || p.candidates.contains(where: { $0.key == input || $0.label == input }) else {
                        throw AutomationError("invalid_argument", "No input \(input) to plot (plot.inspect lists them).")
                    }
                    let key = p.candidates.first { $0.key == input || $0.label == input }?.key ?? ""
                    if y { p.yKey = key } else { p.xKey = key }
                }
                if let values = a["values"].string { if y { p.yText = values } else { p.xText = values } }
                if let replace = a["replace"].bool { if y { p.yReplace = replace } else { p.xReplace = replace } }
                try await Task.sleep(for: .milliseconds(50))
                return try plotInspect()
            },
            "plot.queue": { _ in
                let bridge = try sheets()
                try did(SheetsStore.shared.plot.shown && bridge.queuePlot(), "The plot is closed, or an axis doesn't read (plot.inspect says why).")
                return try plotInspect()
            },
            "plot.cancel": { _ in
                let bridge = try sheets()
                try did(SheetsStore.shared.plot.shown, "The XY plot is closed.")
                bridge.closePlot()
                return try plotInspect()
            },
            "maskEditor.open": { a in
                let model = try ready()
                guard let node = a["node"].string ?? model.referenceImageNode?.id, let n = model.editorGraph[node],
                      ["LoadImage", "LoadMask"].contains(n.type), case .value(.string(let stored))? = n.inputs["path"], !stored.isEmpty else {
                    throw AutomationError("invalid_argument", "maskEditor.open needs node, a Load Image with a picture (the reference image when left out).")
                }
                // The inspector's Paint Mask….
                model.maskEditorTarget = MaskEditorTarget(imageNode: node, imagePath: model.resolvedPath(stored))
                try await Task.sleep(for: .milliseconds(100))
                return try maskInspect()
            },
            "maskEditor.inspect": { _ in try maskInspect() },
            "maskEditor.stroke": { a in
                _ = try sheets()
                let m = SheetsStore.shared.mask
                try did(m.shown, "The mask editor is closed (maskEditor.open).")
                guard let pts = a["points"].array?.compactMap({ p -> SIMD2<Float>? in
                    guard let xy = p.array, xy.count == 2, let x = xy[0].number, let y = xy[1].number else { return nil }
                    return SIMD2(Float(x), Float(y))
                }), !pts.isEmpty else {
                    throw AutomationError("invalid_argument", "maskEditor.stroke needs points: [[x, y], …], 0…1 across the picture from its top left.")
                }
                // A drag on the picture: one stroke.
                m.strokes.append(MaskStroke(points: pts, width: Float(a["width"].number ?? Double(m.brush)), erase: a["erase"].bool ?? m.erasing))
                return try maskInspect()
            },
            "maskEditor.brush": { a in
                _ = try sheets()
                let m = SheetsStore.shared.mask
                try did(m.shown, "The mask editor is closed (maskEditor.open).")
                if let size = a["size"].number { m.brush = min(max(Float(size), 0.01), 0.25) }
                if let erasing = a["erasing"].bool { m.erasing = erasing }
                return try maskInspect()
            },
            "maskEditor.undo": { _ in
                _ = try sheets()
                let m = SheetsStore.shared.mask
                try did(m.shown && !m.strokes.isEmpty, "No stroke to undo.")
                _ = m.strokes.popLast()
                return try maskInspect()
            },
            "maskEditor.clear": { _ in
                _ = try sheets()
                let m = SheetsStore.shared.mask
                try did(m.shown, "The mask editor is closed.")
                m.strokes = []
                m.base = nil
                return try maskInspect()
            },
            "maskEditor.use": { _ in
                let bridge = try sheets()
                let m = SheetsStore.shared.mask
                try did(m.shown && m.canUse, "Nothing painted to use (maskEditor.stroke).")
                try did(bridge.useMask(), m.error.isEmpty ? "The mask could not be saved." : m.error)
                return try maskInspect()
            },
            "maskEditor.cancel": { _ in
                let bridge = try sheets()
                try did(SheetsStore.shared.mask.shown, "The mask editor is closed.")
                bridge.closeMask()
                return try maskInspect()
            },
        ]
    }

    static func plotInspect() throws -> AutomationValue {
        _ = try sheets()
        let p = SheetsStore.shared.plot
        return [
            "shown": .bool(p.shown),
            "inputs": .array(p.candidates.map { ["key": .string($0.key), "label": .string($0.label), "text": .bool($0.isText)] }),
            "x": ["input": .string(p.title(p.xKey, none: false)), "values": .string(p.xText), "replace": .bool(p.xReplace),
                  "reads": .string(p.xInfo), "failed": .bool(p.xFailed)],
            "y": ["input": .string(p.title(p.yKey, none: true)), "values": .string(p.yText), "replace": .bool(p.yReplace),
                  "reads": .string(p.yInfo), "failed": .bool(p.yFailed)],
            "summary": .string(p.summary), "ready": .bool(p.ready),
        ]
    }

    /// The cost sheet up: the window's, else the movie's (`MoviesBridge`) or the 3D object's (`Objects3DBridge`).
    static func gateModel() -> CostGateModel {
        if !SheetsStore.shared.gate.shown, MoviesBridge.current?.gateOpen == true { return MoviesStore.shared.gate.gate }
        if !SheetsStore.shared.gate.shown, Objects3DBridge.current?.gateOpen == true { return Objects3DStore.shared.gate.gate }
        return SheetsStore.shared.gate
    }

    static func gateInspect() throws -> AutomationValue {
        _ = try sheets()
        let g = gateModel()
        return [
            "shown": .bool(g.shown), "title": .string(g.title),
            "plans": .array(g.plans.map { ["parallel": .number(Double($0.parallel)), "title": .string($0.title)] }),
            "chosen": .number(Double(g.chosen)),
            "lines": .array(g.lines.map { ["label": .string($0.label), "jobs": .string($0.count), "gpu": .string($0.gpu),
                                           "time": .string($0.time), "cost": .string($0.cost)] }),
            "total": .string(g.totalCost), "run": .string(g.runTitle), "notes": .string(g.notes),
        ]
    }

    static func maskInspect() throws -> AutomationValue {
        _ = try sheets()
        let m = SheetsStore.shared.mask
        var value: [String: AutomationValue] = [
            "shown": .bool(m.shown), "strokes": .number(Double(m.strokes.count)), "hasBase": .bool(m.base != nil),
            "brush": .number(Double(m.brush)), "erasing": .bool(m.erasing), "canUse": .bool(m.canUse),
        ]
        // Only when saving failed: a client takes an `error` key for a failed call.
        if !m.error.isEmpty { value["saveError"] = .string(m.error) }
        return .object(value)
    }

    private static func sheets() throws -> SheetsBridge {
        guard let bridge = SheetsBridge.current else { throw AutomationError("not_ready", "The main window has not opened yet.") }
        return bridge
    }
}
