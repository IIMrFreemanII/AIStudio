import AIStudioAppCore
import AIStudioLibrary
import AppKit
import Foundation
import MetalGraphicsAutomation
import MGDesign
import Objects3D
import Render3D

extension SmokeTest {
    /// The 3D Objects studio on MetalGraphics (MGStudios): File ▸ New 3D Object puts an object in front, drawn by the
    /// window's tree (its panel row, the empty state, the agent's column), and going straight to a movie and back
    /// rebuilds the centre; a GLB lands as v1 in the tree's viewport; pins are added, noted, resolved and deleted; the
    /// Adjust form says what it would change; the Quads form's Remesh makes a version on this Mac; Compare, the
    /// versions, the guide loop and detail bars and retopology (started empty, a tool, Done) answer their commands;
    /// Make 3D, Make Views and Adjust's Apply are refused without a GPU server (nothing paid runs); Move to Trash asks,
    /// then deletes the objects the check made.
    @MainActor
    static func checkObjects3DSurface(
        _ model: AppModel, check: (Bool, String) -> Void,
        run: (String, AutomationValue) async -> AutomationValue?,
        commands: [String: AutomationHost.Command]
    ) async {
        guard Objects3DBridge.current != nil else { return check(false, "the window has a 3D objects bridge") }
        let objects = model.objects3D
        var made: [UUID] = []
        defer { for id in made where objects.objectSummaries.contains(where: { $0.id == id }) { objects.deleteObject3D(id) } }
        func refuses(_ name: String, _ args: AutomationValue, _ code: String) async {
            do {
                _ = try await commands[name]!(args)
                check(false, "\(name) refuses \(args)")
            } catch let error as AutomationError {
                check(error.code == code, "\(name) refuses \(args) (\(error.code): \(error.message))")
            } catch {
                check(false, "\(name): \(error)")
            }
        }
        func anchored(_ names: [String]) async -> Bool {
            for _ in 0..<80 {
                if names.allSatisfy({ MGTestAnchors.frame($0) != nil }) { return true }
                try? await Task.sleep(for: .milliseconds(50))
            }
            return false
        }
        func settle(_ ms: Int = 300) async { try? await Task.sleep(for: .milliseconds(ms)) }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("smoke-objects3d-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        _ = await run("window.panel", ["panel": "objects"])
        var r = await run("object3d.new", .object([:]))
        guard let doc = objects.activeObject, let id = r?["object"]["id"].string, id == doc.id.uuidString else {
            return check(false, "File ▸ New 3D Object puts a new object in front")
        }
        made.append(doc.id)
        check(await anchored(["object3d-view", "object3d-empty", "object3d-panel", "objects-new", "object-row:\(doc.project.name)"]),
              "the workspace's empty state, its panel and the 3D Objects panel's row are the tree's")
        check(r?["objects"].array?.contains { $0["id"].string == id && $0["active"].bool == true } == true, "the panel lists it, selected")
        if let w = await run("window.inspect", .object([:])) { check(w["front"].string == "object", "window.inspect: the object is in front") }
        await refuses("object3d.press", ["button": "make"], "invalid_state")
        await refuses("object3d.version", ["number": 9], "invalid_state")
        await refuses("object3d.press", ["button": "nope"], "invalid_argument")

        // Straight to a movie and back: each centre is built.
        if let m = await run("movie.new", .object([:])), let movieID = m["movie"]["id"].string {
            if let w = await run("window.inspect", .object([:])) { check(w["front"].string == "movie", "a movie in front instead") }
            check(await anchored(["movie-view"]), "the movie's workspace is built in the centre")
            _ = await run("object3d.open", ["id": .string(id)])
            check(await anchored(["object3d-view"]) && MGTestAnchors.frame("movie-view") == nil, "back to the object: its workspace is built again")
            _ = await run("movie.trash", ["id": .string(movieID)])
            _ = await run("movie.trash", ["confirm": true])
        }

        // A GLB (with a USDZ beside it, so it lands without the server) as v1.
        let glb = dir.appendingPathComponent("sphere.glb")
        do {
            try sphereGLB(segments: 48, rings: 24, to: glb)
            try FileManager.default.copyItem(at: glb, to: dir.appendingPathComponent("sphere.usdz"))
        } catch { return check(false, "a GLB to import: \(error)") }
        objects.importModel(glb, into: doc)
        await settle()
        r = await run("object3d.inspect", .object([:]))
        check(r?["object"]["versions"].array?.count == 1 && r?["object"]["current"].number == 1, "the GLB is v1, shown")
        var live = false
        for _ in 0..<100 {
            if let v = await run("viewer3d.inspect", .object([:]))?["viewers"].array?.first(where: { $0["id"].string == "object" }),
               v["live"].bool == true { live = true; break }
            await settle(100)
        }
        check(live, "the object's viewer shows it in the tree's viewport")
        check(await anchored(["object3d-viewer", "object3d-adjust", "object3d-quads", "object3d-pin-toggle", "object3d-compare",
                              "object3d-export", "object3d-version:1", "model3d-lighting"]),
              "the viewer, its tools, the Lighting menu and the version's tile are on screen")
        if let v = await run("viewer3d.lighting", ["viewer": "object", "view": "clay"]) {
            check(v["view"].string == "clay" && doc.viewMode == .clay, "the object's view is the object's own (clay)")
        }
        _ = await run("viewer3d.lighting", ["viewer": "object", "view": "textured"])

        // Pins.
        r = await run("object3d.pin", ["mode": true, "add": [0, 0.5, 0], "normal": [0, 1, 0]])
        let pinID = r?["object"]["pins"].array?.first?["id"].string ?? ""
        check(r?["object"]["modes"]["pin"].bool == true && !pinID.isEmpty, "Pin on, a click on the model pins it")
        r = await run("object3d.pin", ["id": .string(pinID), "note": "handle melted", "resolved": true])
        check(r?["object"]["pins"].array?.first?["note"].string == "handle melted" && r?["object"]["pins"].array?.first?["resolved"].bool == true,
              "its note and Resolved are saved")
        check(await anchored(["object3d-pin:0"]), "the pin is listed in the panel")
        r = await run("object3d.pin", ["id": .string(pinID), "delete": true, "mode": false])
        check(r?["object"]["pins"].array?.isEmpty == true && r?["object"]["modes"]["pin"].bool == false, "the pin is deleted, Pin off")

        // Adjust: what it would make; Apply needs the server.
        r = await run("object3d.press", ["button": "adjust"])
        check(r?["object"]["forms"]["adjust"].bool == true, "Adjust… opens its form")
        r = await run("object3d.set", ["fields": ["adjustSize": "120", "adjustPivot": "bottom"]])
        let summary = r?["object"]["forms"]["adjustSummary"].string ?? ""
        check(r?["object"]["forms"]["adjustCanApply"].bool == true && summary.contains("120 cm") && summary.contains("bottom"),
              "the form says what it would change (\(summary))")
        r = await run("object3d.press", ["button": "applyAdjust"])
        check(r?["object"]["error"].string?.contains("GPU server") == true, "Apply is refused without a GPU server (\(r?["object"]["error"] ?? .null))")
        _ = await run("object3d.press", ["button": "dismissError"])

        // Quads: our own remesh on this Mac makes v2.
        r = await run("object3d.press", ["button": "quads"])
        check(r?["object"]["forms"]["quads"].bool == true, "Quads… opens its form")
        _ = await run("object3d.set", ["fields": ["quadsTarget": "100"]])
        r = await run("object3d.inspect", .object([:]))
        check(r?["object"]["forms"]["quadsCanRemesh"].bool == false, "a target under 500 quads can't remesh")
        _ = await run("object3d.set", ["fields": ["quadsTarget": "600"]])
        _ = await run("object3d.press", ["button": "remesh"])
        for _ in 0..<300 where doc.isBusy || doc.project.versions.count < 2 {
            await settle(100)
            if doc.error != nil { break }
        }
        check(doc.project.versions.count == 2 && doc.project.current == 2, "Remesh made v2 on this Mac\(doc.error.map { ": \($0)" } ?? "")")

        // Compare, the versions.
        r = await run("object3d.compare", ["with": 1])
        let compared = await anchored(["object3d-viewer-compare"])
        check(r?["object"]["compare"].number == 1 && compared, "Compare shows v1 beside it")
        r = await run("object3d.compare", ["with": 0])
        check(r?["object"]["compare"] == .null, "Compare Off")
        r = await run("object3d.version", ["number": 1])
        check(r?["object"]["current"].number == 1, "a click on v1's tile shows it")

        // The guide loops' and detail bars, retopology.
        r = await run("object3d.press", ["button": "loops"])
        check(r?["object"]["modes"]["guide"].bool == true, "Loops shows the guide loops' bar")
        await refuses("object3d.press", ["button": "guide:close"], "invalid_state")
        _ = await run("object3d.press", ["button": "guide:done"])
        r = await run("object3d.press", ["button": "detail"])
        check(r?["object"]["modes"]["detail"].bool == true && r?["object"]["modes"]["guide"].bool == false, "Detail turns Loops off")
        _ = await run("object3d.set", ["fields": ["detailMore": false, "detailSize": "0.15"]])
        check(!doc.detailMore && doc.detailSize == 0.15, "the detail bar's pickers set the stamp")
        _ = await run("object3d.press", ["button": "detail:done"])
        r = await run("object3d.retopo", ["mode": true])
        check(r?["object"]["retopo"]["state"].string == "start", "Retopo shows how to start")
        r = await run("object3d.retopo", ["do": "start:empty"])
        check(r?["object"]["retopo"]["state"].string == "editing" && r?["object"]["retopo"]["tool"].string == "draw",
              "Start Empty opens a cage with the Draw tool (\(r?["object"]["retopo"] ?? .null))")
        check(Viewer3DBridge.current?.slots["object"]?.edit != nil && Viewer3DBridge.current?.slots["object"]?.host?.editing == true,
              "the viewport sends its presses to the retopology")
        r = await run("object3d.retopo", ["do": "tool:select"])
        check(r?["object"]["retopo"]["tool"].string == "select", "the tool picker")
        await refuses("object3d.retopo", ["do": "save"], "invalid_state")
        r = await run("object3d.retopo", ["do": "done"])
        check(r?["object"]["modes"]["retopo"].bool == false && Viewer3DBridge.current?.slots["object"]?.edit == nil,
              "Done with no edits closes it; the viewport orbits again")

        // Make 3D and Make Views: their forms, refused without a server.
        if let png = Self.smokePNG(dir.appendingPathComponent("concept.png")) { objects.addConcept(png, to: doc) }
        await settle()
        check(await anchored(["object3d-concept:0", "object3d-make"]), "the concept and Make 3D… are on the panel")
        r = await run("object3d.press", ["button": "make"])
        check(r?["object"]["forms"]["make"].bool == true, "Make 3D… opens its popover")
        r = await run("object3d.press", ["button": "runMake"])
        check(r?["object"]["error"].string?.contains("GPU server") == true && r?["object"]["gate"].bool == false,
              "Make is refused without a GPU server: no cost sheet, nothing runs")
        _ = await run("object3d.press", ["button": "dismissError"])
        r = await run("object3d.press", ["button": "makeViews"])
        check(r?["object"]["forms"]["makeViews"].bool == true, "Make Views… opens its popover")
        _ = await run("object3d.press", ["button": "runMakeViews"])
        await settle()
        check(doc.error?.contains("GPU server") == true, "Make Views is refused without a GPU server")
        _ = await run("object3d.press", ["button": "dismissError"])

        // The panel's fields, the shell.
        r = await run("object3d.set", ["fields": ["brief": "a smoke sphere", "name": "Smoke Sphere"]])
        check(doc.project.brief == "a smoke sphere" && doc.project.name == "Smoke Sphere", "the brief and the name write the object")
        r = await run("object3d.press", ["button": "toggleChat"])
        check(r?["object"]["chatHidden"].bool == true, "the sidebar button hides the agent")
        _ = await run("object3d.press", ["button": "toggleChat"])

        // Close, then Move to Trash asks first.
        r = await run("object3d.open", ["id": .string(id), "close": true])
        check(r?["object"] == .null && !objects.objects.contains { $0.id == doc.id }, "Close closes it")
        r = await run("object3d.trash", ["id": .string(id)])
        check(r?["trash"].string == "Smoke Sphere", "Move to Trash… asks first")
        r = await run("object3d.trash", ["confirm": true])
        check(r?["objects"].array?.contains { $0["id"].string == id } == false, "…and deletes it")
    }

    /// A 64-pixel PNG (a concept to model).
    static func smokePNG(_ url: URL) -> URL? {
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 64, bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor(calibratedRed: 0.8, green: 0.5, blue: 0.3, alpha: 1).setFill()
        NSRect(x: 0, y: 0, width: 64, height: 64).fill()
        NSGraphicsContext.restoreGraphicsState()
        guard (try? rep.representation(using: .png, properties: [:])?.write(to: url)) != nil else { return nil }
        return url
    }
}
