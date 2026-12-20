import AIStudioAppCore
import AppKit
import Foundation
import ImageIO
import MetalGraphicsAutomation
import UniformTypeIdentifiers

extension SmokeTest {
    /// The results pane and the viewer (MetalGraphics), on two pictures made here: what the pane shows, the strip, the
    /// viewer's place, steps and zoom. Reveal and Copy are checked where they refuse: they would open Finder and change
    /// the clipboard.
    @MainActor
    static func checkResults(
        _ model: AppModel, check: (Bool, String) -> Void,
        run: (String, AutomationValue) async -> AutomationValue?,
        commands: [String: AutomationHost.Command]
    ) async {
        guard ResultsBridge.current != nil else { return check(false, "the window's model has a results bridge") }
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
        let shown = model.showResultsPane
        defer {
            model.viewerResult = nil
            model.showResultsPane = shown
            model.closeTab(tab.id)
        }
        await settle()
        if let r = await run("results.inspect", .object([:])) {
            check(r["pane"]["shows"].string == "empty" && r["pane"]["collapsed"].bool == true, "a new tab's pane has nothing yet")
        }
        await refuses("results.reveal", .object([:]), "with no file shown")
        await refuses("results.copy", .object([:]), "with no picture shown")
        await refuses("viewer.open", .object([:]), "with no result")

        // Two results, the newer shown.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("smoke-results-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var results: [NodeResult] = []
        for (i, color) in [CGColor(red: 0.9, green: 0.4, blue: 0.2, alpha: 1), CGColor(red: 0.2, green: 0.5, blue: 0.9, alpha: 1)].enumerated() {
            guard let ctx = CGContext(data: nil, width: 64, height: 48, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { continue }
            ctx.setFillColor(color)
            ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 48))
            guard let image = ctx.makeImage() else { continue }
            let url = dir.appendingPathComponent("result-\(i).png")
            if let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) {
                CGImageDestinationAddImage(dest, image, nil)
                CGImageDestinationFinalize(dest)
            }
            results.append(NodeResult(node: "save", kind: .image, image: image, url: url))
        }
        guard results.count == 2 else { return check(false, "two pictures to show") }
        tab.outputs = results
        model.show(results[1], in: tab)
        await settle()
        if let r = await run("results.inspect", .object([:])) {
            check(r["pane"]["shows"].string == "image" && r["pane"]["title"].string == "result-1.png"
                  && r["pane"]["results"].array?.count == 2, "the pane shows the newer result, and both in the strip")
        }
        _ = await run("results.show", ["index": 1])
        check(tab.displayedURL == results[0].url, "results.show shows an older one, as a click on the strip does")
        _ = await run("viewer.open", .object([:]))
        await settle()
        if let r = await run("results.inspect", .object([:])) {
            check(r["viewer"]["shown"].bool == true && r["viewer"]["position"].string == "1 of 2" && r["viewer"]["size"].string == "64 × 48",
                  "viewer.open opens it in the viewer, with its place and size")
        }
        _ = await run("viewer.step", ["by": 1])
        check(model.viewerResult?.url == results[1].url, "viewer.step goes to the next")
        _ = await run("viewer.zoom", ["to": "in"])
        if let r = await run("results.inspect", .object([:])) { check((r["viewer"]["zoom"].number ?? 1) > 1, "viewer.zoom zooms in") }
        _ = await run("viewer.zoom", ["to": "actual"])
        _ = await run("viewer.zoom", ["to": "fit"])
        if let r = await run("results.inspect", .object([:])) { check(r["viewer"]["zoom"].number == 1, "and fits again") }
        await refuses("viewer.zoom", ["to": "sideways"], "an unknown zoom")
        _ = await run("viewer.close", .object([:]))
        check(model.viewerResult == nil, "viewer.close closes it")
        await refuses("viewer.step", ["by": 1], "with the viewer closed")
        await refuses("viewer.close", .object([:]), "with the viewer closed")
        _ = await run("results.hide", .object([:]))
        check(!model.showResultsPane, "results.hide hides the pane")
    }
}
