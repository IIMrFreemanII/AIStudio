import AIStudioAppCore
import AppKit
import Foundation
import GraphRuntime
import MGSurfaces
import ImageIO
import MetalGraphicsAutomation
import MovieCore
import UniformTypeIdentifiers

extension SmokeTest {
    /// The editor's sheets (MetalGraphics): the XY plot reads its axes as they are typed, and the mask editor takes
    /// strokes, undo, the brush and cancel. Queue Plot and Use Mask are checked where they refuse: nothing is queued
    /// or saved.
    @MainActor
    static func checkSheets(
        _ model: AppModel, check: (Bool, String) -> Void,
        run: (String, AutomationValue) async -> AutomationValue?,
        commands: [String: AutomationHost.Command]
    ) async {
        guard SheetsBridge.current != nil else { return check(false, "the window's model has a sheets bridge") }
        func settle() async { try? await Task.sleep(for: .milliseconds(300)) }
        func refuses(_ name: String, _ arguments: AutomationValue, _ what: String) async {
            do {
                _ = try await commands[name]!(arguments)
                check(false, "\(name) refuses \(what)")
            } catch let error as AutomationError {
                check(true, "\(name) refuses \(what) (\(error.code))")
            } catch {
                check(false, "\(name): \(error)")
            }
        }
        let tab = model.newTab()
        defer { model.closeTab(tab.id) }
        await settle()

        // The XY plot.
        if let r = await run("plot.open", .object([:])) {
            check(r["shown"].bool == true && (r["inputs"].array?.isEmpty == false), "plot.open shows the sheet with the inputs to vary")
            check(r["x"]["input"].string?.contains("seed") == true && r["ready"].bool == true && r["summary"].string?.contains("4 images") == true,
                  "X starts on the Sampler's seed, four of them")
        }
        if let r = await run("plot.set", ["values": "lots"]) {
            check(r["x"]["failed"].bool == true && r["ready"].bool == false, "values that don't read say why, and can't be queued")
        }
        await refuses("plot.queue", .object([:]), "while an axis doesn't read")
        await refuses("plot.set", ["input": "No such input"], "an unknown input")
        _ = await run("plot.set", ["values": "1-2"])
        _ = await run("plot.inspect", .object([:]))
        _ = await run("plot.cancel", .object([:]))
        check(SheetsStore.shared.plot.shown == false, "plot.cancel closes it")
        await refuses("plot.cancel", .object([:]), "with it closed")

        // A cost sheet, on a gate made here: its Run only notes that it ran.
        await refuses("gate.run", .object([:]), "with no cost sheet open")
        var ran: [Int] = []
        let estimate = CostEstimate(title: "Upscale 4 images", plans: [
            CostEstimate.Plan(parallel: 1, lines: [CostEstimate.Line(label: "Upscale", count: 4, gpu: "L4", seconds: 240, usd: 0.08)], wallSeconds: 240),
            CostEstimate.Plan(parallel: 2, lines: [CostEstimate.Line(label: "Upscale", count: 4, gpu: "L4", seconds: 300, usd: 0.11)], wallSeconds: 150),
        ], chosen: 1, notes: ["Prices are estimates."])
        model.pendingCostGate = CostGate(estimate: estimate, run: { ran.append(0) }, choose: { ran.append($0) })
        await settle()
        if let r = await run("gate.inspect", .object([:])) {
            check(r["shown"].bool == true && r["plans"].array?.count == 2 && r["chosen"].number == 1,
                  "a run waiting on its cost shows the sheet, one GPU each chosen")
            check(r["run"].string == "Run (≈ $0.08)" && r["lines"].array?.first?["time"].string == "4:00", "with its lines and price")
        }
        if let r = await run("gate.choose", ["parallel": 2]) {
            check(r["run"].string == "Run (≈ $0.11)", "choosing two GPUs shows that plan's price")
        }
        _ = await run("gate.run", .object([:]))
        await settle()
        check(ran == [2, 0] && model.pendingCostGate == nil && !SheetsStore.shared.gate.shown,
              "Run closes the sheet, tells the plan, then runs")
        model.pendingCostGate = CostGate(estimate: estimate, run: { ran.append(-1) })
        await settle()
        _ = await run("gate.cancel", .object([:]))
        await settle()
        check(!ran.contains(-1) && model.pendingCostGate == nil, "Cancel closes it and runs nothing")
        model.studioRunGate = CostGate(estimate: estimate, run: {})
        await settle()
        check(SheetsStore.shared.gate.shown, "Studio's run gate shows the same sheet")
        model.studioRunGate = nil
        await settle()
        check(!SheetsStore.shared.gate.shown, "and the app clearing it closes it")

        // The mask editor, on a picture made here.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("smoke-mask-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("picture.png")
        if let ctx = CGContext(data: nil, width: 96, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
                               space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
            ctx.setFillColor(CGColor(red: 0.3, green: 0.6, blue: 0.4, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: 96, height: 64))
            if let image = ctx.makeImage(), let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) {
                CGImageDestinationAddImage(dest, image, nil)
                CGImageDestinationFinalize(dest)
            }
        }
        model.addNode(type: "LoadImage", at: GraphPoint(x: 40, y: 600), undoManager: nil)
        guard let node = model.selection.first else { return check(false, "a Load Image to paint over") }
        model.setLiteral(.string(url.path), node: node, input: "path", undoManager: nil)
        await refuses("maskEditor.stroke", ["points": [[0.5, 0.5]]], "with the editor closed")
        if let r = await run("maskEditor.open", ["node": .string(node)]) {
            check(r["shown"].bool == true && r["strokes"].number == 0, "maskEditor.open opens it on the picture, as Paint Mask… does")
        }
        await refuses("maskEditor.use", .object([:]), "with nothing painted")
        // The library's mask.* paints through the painter itself, as a drag does.
        if let r = await run("mask.list", .object([:])) {
            check(r["masks"].array?.contains { $0.string == "Mask" } == true, "mask.list finds the editor's painter")
        }
        _ = await run("mask.stroke", ["mask": "Mask", "points": [[0.4, 0.4], [0.5, 0.45]]])
        _ = await run("mask.inspect", ["mask": "Mask"])
        for _ in 0 ..< 20 where SheetsStore.shared.mask.strokes.isEmpty { try? await Task.sleep(for: .milliseconds(50)) }
        check(SheetsStore.shared.mask.strokes.count == 1, "a stroke on the painter (mask.stroke) is the editor's")
        _ = await run("maskEditor.undo", .object([:]))
        await refuses("maskEditor.undo", .object([:]), "with no stroke")
        _ = await run("maskEditor.stroke", ["points": [[0.2, 0.2], [0.6, 0.5]]])
        _ = await run("maskEditor.stroke", ["points": [[0.5, 0.8]], "erase": true])
        if let r = await run("maskEditor.inspect", .object([:])) {
            check(r["strokes"].number == 2 && r["canUse"].bool == true, "strokes are painted, and Use Mask can save them")
        }
        _ = await run("maskEditor.undo", .object([:]))
        _ = await run("maskEditor.brush", ["size": 0.1, "erasing": true])
        if let r = await run("maskEditor.inspect", .object([:])) {
            check(r["strokes"].number == 1 && r["erasing"].bool == true, "Undo Stroke takes the last one back; the brush becomes the eraser")
        }
        _ = await run("maskEditor.clear", .object([:]))
        check(SheetsStore.shared.mask.strokes.isEmpty, "Clear clears it")
        _ = await run("maskEditor.cancel", .object([:]))
        await settle()
        check(!SheetsStore.shared.mask.shown && model.maskEditorTarget == nil, "maskEditor.cancel closes it")
    }
}
