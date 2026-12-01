import AIStudioLibrary
import AppKit
import Foundation
import NodesRemote
import SceneKit

extension SmokeTest {
    /// With AISTUDIO_SMOKE_SNAPSHOTS=<folder>: the main window in dark and light as `<name>-dark.png` / `-light.png`
    /// (SceneKit draws with Metal, which cacheDisplay leaves out: each SCNView's own frame is painted over it).
    static func object3DSnapshots(name: String) async {
        guard let dir = ProcessInfo.processInfo.environment["AISTUDIO_SMOKE_SNAPSHOTS"],
              let w = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil && $0.frame.width > 600 }) else { return }
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let old = w.appearance
        for (scheme, look) in [("dark", NSAppearance.Name.darkAqua), ("light", .aqua)] {
            w.appearance = NSAppearance(named: look)
            try? await Task.sleep(for: .milliseconds(1000))
            guard let v = w.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { continue }
            v.cacheDisplay(in: v.bounds, to: rep)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            func scenes(_ view: NSView) -> [SCNView] { (view as? SCNView).map { [$0] } ?? view.subviews.flatMap(scenes) }
            for s in scenes(v) where !s.isHiddenOrHasHiddenAncestor {
                var r = s.convert(s.bounds, to: v)
                if v.isFlipped { r.origin.y = v.bounds.height - r.maxY }
                s.snapshot().draw(in: r)
            }
            NSGraphicsContext.restoreGraphicsState()
            try? rep.representation(using: .png, properties: [:])?
                .write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name)-\(scheme).png"))
        }
        w.appearance = old
    }

    /// `--smoke-object3d <gpu server url>`: the 3D object workspace against the local fake GPU server (fake Hunyuan3D
    /// returns a textured cube; mesh-ops is the real CPU worker): concept, make, adjust, linear history, pins, import,
    /// compare, the error for nothing to model from, then closing and deleting.
    static func runObject3D(_ model: AppModel, url: String) async -> Bool {
        func say(_ s: String) { print("[smoke-object3d] \(s)"); fflush(stdout) }
        var ok = true
        func check(_ cond: Bool, _ what: String) {
            say((cond ? "ok   " : "FAIL ") + what)
            if !cond { ok = false }
        }
        func onScreen(_ anchor: String) -> Bool { MGTestAnchors.frame(anchor) != nil }
        func settle(_ ms: Int = 600) async { try? await Task.sleep(for: .milliseconds(ms)) }
        func waitForJob(_ doc: Object3DDocument, seconds: Int = 60) async {
            try? await Task.sleep(for: .milliseconds(200))
            for _ in 0..<(seconds * 10) where doc.job != nil { try? await Task.sleep(for: .milliseconds(100)) }
        }

        // 1. Server, and no cost sheet.
        let conn = ServerConnection(name: "Smoke GPU", kind: .gpu, baseURL: url)
        model.connections.save(conn, token: "smoke")
        await model.connections.test(conn.id)
        guard case .gpuOnline? = model.connections.status[conn.id] else { say("server not reachable"); return false }
        try? FileManager.default.removeItem(at: model.gpuTimingsURL)
        let defaults = UserDefaults.standard
        let savedAsk = defaults.object(forKey: AppModel.objectAskOverKey)
        defaults.set(1.0, forKey: AppModel.objectAskOverKey)
        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appendingPathComponent("smoke-object3d-\(UUID().uuidString)")
        try? fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer {
            if let savedAsk { defaults.set(savedAsk, forKey: AppModel.objectAskOverKey) }
            else { defaults.removeObject(forKey: AppModel.objectAskOverKey) }
            try? fm.removeItem(at: scratch)
        }

        func png(_ name: String, red: CGFloat) -> URL {
            let u = scratch.appendingPathComponent(name)
            if let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 64, bitsPerSample: 8,
                                          samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                          colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) {
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
                NSColor(calibratedRed: red, green: 0.5, blue: 0.3, alpha: 1).setFill()
                NSRect(x: 0, y: 0, width: 64, height: 64).fill()
                NSGraphicsContext.restoreGraphicsState()
                try? rep.representation(using: .png, properties: [:])?.write(to: u)
            }
            return u
        }

        func snapshots() async { await object3DSnapshots(name: "object3d") }

        // 2. A new object in front.
        let doc = model.newObject3D()
        await settle()
        check(model.frontItem == .object3d(doc.id), "the new object is in front")
        check(onScreen("object3d-view") && onScreen("object3d-empty") && onScreen("object3d-chat"),
              "the workspace shows its empty state and the agent chat")
        check(onScreen("object3d-panel") && onScreen("object3d-ask-over"), "the panel and the Ask over menu are there")
        check(model.objectSummaries.contains { $0.id == doc.id } || { model.reloadObjects(); return model.objectSummaries.contains { $0.id == doc.id } }(),
              "the 3D Objects list has it")

        // 3. Pictures.
        model.addConcept(png("concept.png", red: 0.8), to: doc)
        model.addReferences([png("ref.png", red: 0.2)], to: doc)
        await settle()
        check(doc.project.concepts.count == 1 && doc.project.chosenConcept == doc.project.concepts.first?.id,
              "one concept, chosen")
        check(doc.project.references.count == 1, "one reference")
        check(onScreen("object3d-concept:0") && onScreen("object3d-reference:0") && onScreen("object3d-make"),
              "the concept, the reference and Make 3D are on the panel")

        // 4. Make.
        model.makeModel(doc, settings: Object3DMakeSettings())
        await waitForJob(doc)
        await settle(1000)
        let v1 = doc.project.version(1)
        check(doc.error == nil, "the model was made\(doc.error.map { ": \($0)" } ?? "")")
        check(doc.project.versions.count == 1 && doc.project.current == 1 && v1?.origin == .generated,
              "one generated version, shown")
        check(v1.map { fm.fileExists(atPath: doc.glbURL($0).path) && (doc.usdzURL($0).map { fm.fileExists(atPath: $0.path) } ?? false) } == true,
              "its GLB and USDZ exist")
        check((v1?.faces ?? 0) > 0, "it has faces: \(v1?.faces ?? 0)")
        check(onScreen("object3d-viewer") && onScreen("object3d-version:1") && onScreen("object3d-adjust")
              && onScreen("object3d-pin-toggle") && onScreen("object3d-compare"),
              "the viewer, its tools and the version tile are on screen")

        // 5. Adjust: height 1.2 m, pivot at the bottom.
        var a = Object3DAdjust()
        a.size = 1.2
        a.pivot = "bottom"
        model.adjust(doc, a)
        await waitForJob(doc)
        let v2 = doc.project.version(2)
        check(doc.error == nil && doc.project.versions.count == 2 && doc.project.current == 2 && v2?.parent == 1
              && v2?.origin == .adjusted, "adjusted: v2 from v1\(doc.error.map { ": \($0)" } ?? "")")
        check(abs((v2?.size?[1] ?? 0) - 1.2) < 0.001 && (v2?.note.contains("120 cm") ?? false),
              "v2 is 120 cm high: \(v2?.size ?? []) · \(v2?.note ?? "")")

        // 6. Linear history: back to v1, adjust again.
        model.showVersion(1, in: doc)
        var g = Object3DAdjust()
        g.pivot = "ground"
        model.adjust(doc, g)
        await waitForJob(doc)
        let v3 = doc.project.version(3)
        check(doc.error == nil && doc.project.versions.count == 3 && v3?.parent == 1 && doc.project.version(2) != nil,
              "v3 continues from v1 and v2 stays\(doc.error.map { ": \($0)" } ?? "")")

        // 7. Pins.
        let pinID = model.addPin(position: [0, 0.5, 0], normal: [0, 1, 0], to: doc)
        check(pinID != nil, "a pin was added")
        if let pinID {
            model.updatePin(pinID, note: "handle melted", resolved: nil, in: doc)
            model.updatePin(pinID, note: nil, resolved: true, in: doc)
        }
        await settle()
        let reloaded = try? model.objectStore.load(doc.id)
        let pin = reloaded?.pins(of: 3).first
        check(pin?.note == "handle melted" && pin?.resolved == true && pin?.position == [0, 0.5, 0] && reloaded == doc.project,
              "the pin is saved with its note and resolved flag")
        check(onScreen("object3d-pin:0"), "the pin is listed in the panel")

        // 8. Import a GLB without its USDZ.
        let loose = scratch.appendingPathComponent("loose", isDirectory: true)
        try? fm.createDirectory(at: loose, withIntermediateDirectories: true)
        if let v2 {
            let target = loose.appendingPathComponent("chair.glb")
            try? fm.copyItem(at: doc.glbURL(v2), to: target)
            model.importModel(target, into: doc)
            await waitForJob(doc)
        }
        let v4 = doc.project.version(4)
        check(doc.error == nil && v4?.origin == .imported && v4?.usdz != nil
              && (v4?.usdz.map { fm.fileExists(atPath: doc.url($0).path) } ?? false),
              "imported: v4 with a USDZ from the mesh tools\(doc.error.map { ": \($0)" } ?? "")")

        check(v2.flatMap { doc.usdzURL($0) }.flatMap { Model3DScene.load($0) }.map { $0.faces > 0 } == true,
              "the USDZ loads in SceneKit with faces")

        // 9. Compare.
        doc.compareWith = 2
        await settle(1200)
        check(onScreen("object3d-viewer") && onScreen("object3d-viewer-compare"), "compare shows two viewers")
        await snapshots()

        // 10. Nothing to model from.
        let empty = model.newObject3D()
        model.makeModel(empty, settings: Object3DMakeSettings())
        check(empty.error?.lowercased().contains("add a picture") == true, "an empty object says to add a picture first")

        // 11. Close and delete.
        let ids = [doc.id, empty.id]
        for id in ids { model.closeObject3D(id) }
        check(!model.objects.contains { ids.contains($0.id) }, "both objects are closed")
        for id in ids { model.deleteObject3D(id) }
        check(!model.objectSummaries.contains { ids.contains($0.id) }, "both are gone from the list")

        say(ok ? "all ok" : "FAILED")
        return ok
    }
}
