import AIStudioAppCore
import AppKit
import Foundation
import ImageIO
import MetalGraphicsAutomation
import MLXDiffusionCore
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
        // The library's image.* on the pane's picture: zoomed, panned and fitted as the pointer does.
        await settle()
        if let r = await run("image.list", .object([:])) {
            check(r["viewers"].array?.contains(.string("Result")) == true, "image.list has the pane's picture (\(r["viewers"]))")
        }
        if let r = await run("image.zoom", ["viewer": "Result", "to": 2]) {
            check(r["zoom"].number == 2, "image.zoom zooms the pane's picture")
        }
        if let r = await run("image.pan", ["viewer": "Result", "by": [10, 5]]) {
            check(r["fitted"].bool == false, "image.pan moves it")
        }
        if let r = await run("image.zoom", ["viewer": "Result", "to": "fit"]) {
            check(r["fitted"].bool == true, "…and image.zoom fits it again")
        }
        await refuses("image.split", ["viewer": "Result", "to": 0.3], "out of a split compare")
        _ = await run("viewer.open", .object([:]))
        await settle()
        if let r = await run("results.inspect", .object([:])) {
            check(r["viewer"]["shown"].bool == true && r["viewer"]["position"].string == "1 of 2" && r["viewer"]["size"].string == "64 × 48",
                  "viewer.open opens it in the viewer, with its place and size")
        }
        if let r = await run("image.inspect", ["viewer": "Viewer"]) {
            check(r["viewer"].string == "Viewer" && r["mode"].string == "single", "image.inspect reads the viewer's picture")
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
        // The library's media.* on a sound result: played, paused and sought as its controls do.
        let soundURL = dir.appendingPathComponent("result-sound.wav")
        // Long enough that its second half outlasts a command's wait for the windows to go idle (2 s; a player at work
        // never does).
        try? await MediaIO.writeAudio(MediaOps.tone(frequency: 440, seconds: 8, sampleRate: 48000), to: soundURL)
        let sound = NodeResult(node: "save", kind: .audio, image: nil, url: soundURL)
        tab.outputs = results + [sound]
        model.show(sound, in: tab)
        try? await Task.sleep(for: .milliseconds(800))
        if let r = await run("media.list", .object([:])) {
            check(r["players"].array?.contains(.string("Result")) == true, "media.list has the pane's player (\(r["players"]))")
        }
        if let r = await run("media.inspect", ["player": "Result"]) {
            check(r["kind"].string == "audio" && (r["duration"].number ?? 0) > 1.5, "media.inspect reads the sound (\(r["duration"]))")
        }
        if let r = await run("media.seek", ["player": "Result", "fraction": 0.5]) {
            check(abs((r["position"].number ?? 0) - (r["duration"].number ?? 0) / 2) < 0.1, "media.seek moves to the middle (\(r["position"]) s)")
        }
        if let r = await run("media.play", ["player": "Result"]) { check(r["playing"].bool == true, "media.play plays it") }
        if let r = await run("media.pause", ["player": "Result"]) { check(r["playing"].bool == false, "media.pause pauses it") }
        if let r = await run("media.toggle", ["player": "Result"]) { check(r["playing"].bool == true, "media.toggle plays it again") }
        _ = await run("media.pause", ["player": "Result"])
        await refuses("media.seek", ["player": "Result"], "with nowhere to go")
        _ = await run("results.hide", .object([:]))
        check(!model.showResultsPane, "results.hide hides the pane")
    }
}
