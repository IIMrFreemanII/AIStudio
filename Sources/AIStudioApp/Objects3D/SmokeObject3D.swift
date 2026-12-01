import AIStudioLibrary
import AppKit
import Foundation
import NodesRemote
import Render3D
import SceneKit
import SwiftUI
import simd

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
            func lives(_ view: NSView) -> [Render3DView] { (view as? Render3DView).map { [$0] } ?? view.subviews.flatMap(lives) }
            for l in lives(v) where !l.isHiddenOrHasHiddenAncestor {
                var r = l.convert(l.bounds, to: v)
                if v.isFlipped { r.origin.y = v.bounds.height - r.maxY }
                if let image = try? l.snapshot() { NSImage(cgImage: image, size: r.size).draw(in: r) }
            }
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

    static func liveViews(_ view: NSView) -> [Render3DView] {
        (view as? Render3DView).map { [$0] } ?? view.subviews.flatMap(liveViews)
    }

    /// The live 3D viewer's camera controls, on the first visible viewer in the main window.
    static func checkViewerCamera(_ check: (Bool, String) -> Void) async {
        guard let w = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil && $0.frame.width > 600 }),
              let v = liveViews(w.contentView!).first(where: { !$0.isHiddenOrHasHiddenAncestor && $0.model != nil }),
              let bounds = v.model?.bounds else {
            check(false, "a live 3D viewer with a model is on screen")
            return
        }
        func near(_ a: Float, _ b: Float) -> Bool { abs(a - b) <= max(abs(b), 1e-6) * 1e-3 }
        func nearV(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> Bool { simd_length(a - b) <= bounds.radius * 1e-3 }
        func scroll(_ dx: Int32, _ dy: Int32, precise: Bool, command: Bool = false) -> NSEvent? {
            let e = CGEvent(scrollWheelEvent2Source: nil, units: precise ? .pixel : .line, wheelCount: 2,
                            wheel1: dy, wheel2: dx, wheel3: 0)
            e?.setIntegerValueField(.scrollWheelEventIsContinuous, value: precise ? 1 : 0)
            if command { e?.flags = .maskCommand }
            return e.flatMap { NSEvent(cgEvent: $0) }
        }
        let radius = bounds.radius
        let framed = Camera3D.framingDistance(radius: radius)
        let c0 = v.camera
        check(near(c0.distance, framed) && nearV(c0.target, bounds.center),
              "the viewer opens framed (distance \(c0.distance) vs \(framed))")

        if let e = scroll(40, 0, precise: true) { v.scrollWheel(with: e) }
        let moved = simd_length(v.camera.target - c0.target)
        check(moved > radius * 0.01 && near(v.camera.distance, c0.distance),
              "a two-finger scroll pans without zooming (moved \(moved), distance \(v.camera.distance) vs \(c0.distance))")
        // The camera's right axis: from yaw (the view's own basis is private).
        let yaw = v.camera.yaw
        let right = SIMD3<Float>(cos(yaw), 0, -sin(yaw))
        check(simd_dot(right, v.camera.target - c0.target) < 0, "fingers to the right move the model right (the target moves along −right)")

        let d0 = v.camera.distance
        if let e = scroll(0, 3, precise: false) { v.scrollWheel(with: e) }
        check(v.camera.distance < d0 * 0.9, "the mouse wheel zooms in")
        let beforeCmd = v.camera.distance
        if let e = scroll(0, -40, precise: true, command: true) { v.scrollWheel(with: e) }
        check(v.camera.distance > beforeCmd * 1.1, "⌘-scroll zooms out")
        v.camera = v.camera.zoomed(by: 1000)
        check(near(v.camera.distance, radius * 0.2), "zooming in stops at a fifth of the radius")
        v.camera = v.camera.zoomed(by: 0.0001)
        check(near(v.camera.distance, radius * 25), "zooming out stops at 25 radii")

        let centre = v.convert(NSPoint(x: v.bounds.midX, y: v.bounds.midY), to: nil)
        func key(_ chars: String, _ flags: NSEvent.ModifierFlags = []) -> NSEvent? {
            NSEvent.keyEvent(with: .keyDown, location: centre, modifierFlags: flags, timestamp: 0,
                             windowNumber: w.windowNumber, context: nil, characters: chars,
                             charactersIgnoringModifiers: chars, isARepeat: false, keyCode: 3)
        }
        check(key("f", .command).map { !FocusKey.shared.handle($0, pointer: centre) } == true, "⌘F isn't taken")
        let outside = NSPoint(x: -50, y: -50)
        check(key("f").map { !FocusKey.shared.handle($0, pointer: outside) } == true, "F outside the viewer isn't taken")
        // The chat's field has the keyboard when the workspace opens; a click in the viewer takes it.
        check(v.acceptsFirstResponder && w.makeFirstResponder(v), "the viewer takes the keyboard (as a click does)")
        let taken = key("f").map { FocusKey.shared.handle($0, pointer: centre) } == true
        // F animates (0.25 s).
        try? await Task.sleep(for: .milliseconds(700))
        check(taken && nearV(v.camera.target, bounds.center) && near(v.camera.distance, framed),
              "F frames the model again (distance \(v.camera.distance) vs \(framed))")

        func texts(_ view: NSView) -> [NSView] {
            let editable = (view as? NSTextView)?.isEditable ?? (view as? NSTextField)?.isEditable ?? false
            return editable && !view.isHiddenOrHasHiddenAncestor ? [view] : view.subviews.flatMap(texts)
        }
        if let field = texts(w.contentView!).first {
            let old = w.firstResponder
            w.makeFirstResponder(field)
            v.camera = v.camera.zoomed(by: 2)
            let typed = key("f").map { FocusKey.shared.handle($0, pointer: centre) } == true
            check(!typed && !near(v.camera.distance, framed), "F while typing in a text field is left to the field")
            w.makeFirstResponder(old)
            v.frameModel(animated: false)
        } else {
            check(false, "a text field to type in is on screen")
        }
    }

    /// A `Model3DView` hosted offscreen shows a live viewer once loaded, and its snapshot has pixels.
    static func checkOffscreenModelView(glb: URL, _ check: (Bool, String) -> Void) async {
        let host = NSHostingView(rootView: Model3DView(url: glb, controls: false))
        let win = NSWindow(contentRect: NSRect(x: -3000, y: -3000, width: 400, height: 400), styleMask: .borderless,
                           backing: .buffered, defer: false)
        win.contentView = host
        win.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        var found: Render3DView?
        for _ in 0..<50 {
            try? await Task.sleep(for: .milliseconds(100))
            host.layoutSubtreeIfNeeded()
            if let v = liveViews(host).first, v.model != nil { found = v; break }
        }
        check(found != nil, "a Model3DView on a GLB shows a Render3DView once loaded")
        if let v = found {
            try? await Task.sleep(for: .milliseconds(300))
            var opaque = 0
            if let image = try? v.snapshot(), let data = image.dataProvider?.data, let p = CFDataGetBytePtr(data) {
                let n = image.width * image.height
                for i in 0..<n where p[i * 4 + 3] > 0 { opaque += 1 }
            }
            check(opaque > 100, "its snapshot has non-transparent pixels (\(opaque))")
        }
        win.orderOut(nil)
        win.contentView = nil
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

        // 7b. The workspace viewer is the live one, with the pin as a marker, picking on, and agreeing with the USDZ.
        if let w = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil && $0.frame.width > 600 }) {
            func scenes(_ view: NSView) -> [SCNView] { (view as? SCNView).map { [$0] } ?? view.subviews.flatMap(scenes) }
            let lives = liveViews(w.contentView!).filter { !$0.isHiddenOrHasHiddenAncestor }
            check(lives.count == 1 && scenes(w.contentView!).filter { !$0.isHiddenOrHasHiddenAncestor }.isEmpty,
                  "the workspace viewer is a Render3DView and no SCNView is visible (\(lives.count) live)")
            if let l = lives.first {
                check(l.markers.count == 1, "the pin is a marker (\(l.markers.count))")
                check(l.picking != nil, "picking is set")
                let c = NSPoint(x: l.bounds.midX, y: l.bounds.midY)
                let r = l.ray(through: c)
                check(l.picking?.intersect(origin: r.origin, direction: r.direction) != nil,
                      "a ray through the view centre hits the model")
            }
        }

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

        // 8b. Camera: two-finger scroll pans, the wheel zooms within limits, F frames the model again (not while typing).
        await settle(1200)
        await checkViewerCamera(check)

        // 8c. The GLB and USDZ of one version agree (the pin's viewer checks are at 7b).
        if let cur = doc.project.currentVersion, let u = doc.usdzURL(cur), let sk = Model3DScene.load(u),
           let asset = try? GLTFLoader.load(contentsOf: doc.glbURL(cur)) {
            let b = asset.bounds
            func rel(_ a: Float, _ b: Float) -> Bool { abs(a - b) <= max(abs(b), 1e-3) * 0.01 }
            let sc = SIMD3(Float(sk.center.x), Float(sk.center.y), Float(sk.center.z))
            let tol = max(Float(sk.radius), 1e-3) * 0.01
            check(simd_length(sc - b.center) <= tol && rel(b.radius, Float(sk.radius)),
                  "the GLB and USDZ of one version agree: centre \(b.center) vs \(sc), radius \(b.radius) vs \(sk.radius)")
        } else {
            check(false, "the current version's GLB and USDZ both load")
        }

        // 9. Compare.
        doc.compareWith = 2
        await settle(1200)
        check(onScreen("object3d-viewer") && onScreen("object3d-viewer-compare"), "compare shows two viewers")
        if let w = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil && $0.frame.width > 600 }) {
            let n = liveViews(w.contentView!).filter { !$0.isHiddenOrHasHiddenAncestor }.count
            check(n == 2, "compare shows two Render3DViews (\(n))")
        }
        if let v2 { await checkOffscreenModelView(glb: doc.glbURL(v2), check) }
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
