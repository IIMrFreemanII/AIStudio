import AIStudioAppCore
import AIStudioLibrary
import AppKit
import Foundation
import MGDesign
import MLXDiffusionCore
import NodesRemote
import Render3D
import Retopo
import RetopoIO
import AVFoundation
import ImageIO
import ModelIO
import SwiftUI
import simd
import Objects3D
import Viewer3D

extension SmokeTest {
    /// With AISTUDIO_SMOKE_SNAPSHOTS=<folder>: the main window in dark and light as `<name>-dark.png` / `-light.png`
    /// (Metal views are left out of cacheDisplay: each Render3DView's own snapshot is painted over it).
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
            func lives(_ view: NSView) -> [Render3DView] { (view as? Render3DView).map { [$0] } ?? view.subviews.flatMap(lives) }
            for l in lives(v) where !l.isHiddenOrHasHiddenAncestor {
                var r = l.convert(l.bounds, to: v)
                if v.isFlipped { r.origin.y = v.bounds.height - r.maxY }
                if let image = try? l.snapshot() { NSImage(cgImage: image, size: r.size).draw(in: r) }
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

    /// Vertices of every mesh in a model file, read with ModelIO.
    static func modelIOVertexCount(_ url: URL) -> Int {
        MDLAsset(url: url).childObjects(of: MDLMesh.self).reduce(0) { $0 + (($1 as? MDLMesh)?.vertexCount ?? 0) }
    }

    /// RGBA8 bytes of `image` drawn into a w×h context (premultiplied, origin top-left of the data).
    static func pixels(_ image: CGImage, width w: Int = 0, height h: Int = 0) -> (bytes: [UInt8], width: Int, height: Int) {
        let w = w > 0 ? w : image.width, h = h > 0 ? h : image.height
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        bytes.withUnsafeMutableBytes { raw in
            if let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                   space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                   bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            }
        }
        return (bytes, w, h)
    }

    /// The offscreen pictures: poster, PNG and EXR stills, turntable, the agent's sheet and pin picture.
    static func checkRenders(glb: URL, bounds: Bounds3D, _ check: (Bool, String) -> Void) async {
        func say(_ s: String) { print("[perf] \(s)"); fflush(stdout) }
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("aistudio-smoke-render-\(UUID().uuidString)", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        func timed<T>(_ what: String, _ body: () async throws -> T) async rethrows -> T {
            let t = ContinuousClock.now
            let r = try await body()
            say("\(what): \((ContinuousClock.now - t).formatted(.units(allowed: [.seconds, .milliseconds], width: .narrow)))")
            return r
        }
        func imageSize(_ url: URL) -> (Int, Int)? {
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil), let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
            return (img.width, img.height)
        }

        let poster = await timed("poster 512 (load + render)") { await Model3DPoster.image(for: glb) }
        if let poster {
            let px = pixels(poster)
            let corner = px.bytes[3], mid = px.bytes[((px.height / 2) * px.width + px.width / 2) * 4 + 3]
            check(poster.width == 512 && poster.height == 512 && corner == 0 && mid == 255,
                  "the poster is 512×512 with a transparent corner and an opaque centre (\(poster.width)×\(poster.height), corner α \(corner), centre α \(mid))")
        } else {
            check(false, "the poster renders")
        }

        let png = dir.appendingPathComponent("still.png")
        do {
            try await timed("PNG still 512x384") {
                try Model3DStill.export(glb: glb, camera: .framing(bounds), width: 512, height: 384, mode: .textured, format: .png, to: png)
            }
            let s = imageSize(png)
            check(s?.0 == 512 && s?.1 == 384, "the PNG still reads back at 512×384 (\(s.map { "\($0.0)×\($0.1)" } ?? "unreadable"))")
        } catch {
            check(false, "the PNG still renders: \(error.localizedDescription)")
        }

        let exr = dir.appendingPathComponent("still.exr")
        do {
            try await timed("EXR still 256x256") {
                try Model3DStill.export(glb: glb, camera: .framing(bounds), width: 256, height: 256, mode: .textured, format: .exr, to: exr)
            }
            let s = imageSize(exr)
            check(fm.fileExists(atPath: exr.path) && s?.0 == 256 && s?.1 == 256,
                  "the EXR still exists and reads back at 256×256 (\(s.map { "\($0.0)×\($0.1)" } ?? "unreadable"))")
        } catch {
            check(false, "the EXR still renders: \(error.localizedDescription)")
        }

        let mp4 = dir.appendingPathComponent("turn.mp4")
        do {
            try await timed("turntable 256 px, 1 s (30 frames)") {
                try await Model3DTurntable.export(glb: glb, to: mp4, size: 256, seconds: 1) { _ in }
            }
            let asset = AVURLAsset(url: mp4)
            let duration = (try? await asset.load(.duration).seconds) ?? 0
            let track = try? await asset.loadTracks(withMediaType: .video).first
            let natural = try? await track?.load(.naturalSize)
            check(abs(duration - 1) <= 0.1 && natural == CGSize(width: 256, height: 256),
                  "the turntable is about 1 s at 256×256 (\(duration) s, \(natural.map { "\($0)" } ?? "no track"))")
        } catch {
            check(false, "the turntable renders: \(error.localizedDescription)")
        }

        let sheet = await timed("agent views sheet 1280x640") { Object3DRender.views(glb: glb) }
        check(sheet?.width == 1280 && sheet?.height == 640, "the agent's views sheet is 1280×640 (\(sheet?.width ?? 0)×\(sheet?.height ?? 0))")
        let top = bounds.center + SIMD3(0, bounds.max.y - bounds.center.y, 0)
        let pin = Object3DPin(position: [Double(top.x), Double(top.y), Double(top.z)], normal: [0, 1, 0], note: "top")
        let close = await timed("agent pin picture 768") { Object3DRender.pin(glb: glb, pin: pin) }
        check(close?.width == 768 && close?.height == 768, "the agent's pin picture is 768×768 (\(close?.width ?? 0)×\(close?.height ?? 0))")

        if RenderDevice.shared?.supportsRayTracing ?? false {
            do {
                let png = dir.appendingPathComponent("rt.png"), off = dir.appendingPathComponent("rt-off.png")
                let t = ContinuousClock.now
                try Model3DStill.export(glb: glb, camera: .framing(bounds), width: 512, height: 512, mode: .textured, format: .png, to: png)
                say("RT still 512 (64 samples): \((ContinuousClock.now - t).formatted(.units(allowed: [.seconds, .milliseconds], width: .narrow)))")
                try Model3DStill.export(glb: glb, camera: .framing(bounds), width: 512, height: 512, mode: .textured, samples: 0, format: .png, to: off)
                let s = imageSize(png)
                check(s?.0 == 512 && s?.1 == 512, "the ray-traced PNG still reads back at 512×512 (\(s.map { "\($0.0)×\($0.1)" } ?? "unreadable"))")
                func centre(_ url: URL) -> [Int]? {
                    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil), let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
                    let p = pixels(img), i = (p.height / 2 * p.width + p.width / 2) * 4
                    return [Int(p.bytes[i]), Int(p.bytes[i + 1]), Int(p.bytes[i + 2])]
                }
                if let a = centre(png), let b = centre(off) {
                    let d = zip(a, b).reduce(0) { $0 + abs($1.0 - $1.1) }
                    check(d > 1, "the ray-traced still's centre pixel differs from the raster one (\(a) vs \(b))")
                } else {
                    check(false, "the ray-traced stills can't be read back")
                }
            } catch {
                check(false, "the ray-traced still renders: \(error.localizedDescription)")
            }
        }

        // Lighting: the ground shadow in front of the model's base, and the rig's effect on the picture.
        let camera = Camera3D.framing(bounds)
        let lit = Model3DOffscreen.settings(.textured)
        let noGround = Model3DOffscreen.settings(.textured, lighting: Model3DLighting(ground: false))
        var plain = Model3DOffscreen.settings(.textured, lighting: Model3DLighting(rig: .none, ground: false))
        plain.background = .transparent
        do {
            let (gpu, _) = try Model3DOffscreen.load(glb)
            func render512(_ settings: RenderSettings, size: Int) throws -> CGImage {
                var out: CGImage?
                try Model3DOffscreen.render(gpu, views: [OffscreenView(camera: camera, width: size, height: size)],
                                            settings: settings) { _, image in out = image }
                guard let out else { throw Model3DOffscreen.Failure(errorDescription: "no image") }
                return out
            }
            let (withGround, without) = try await timed("lighting: ground and no-ground 512²") {
                (pixels(try render512(lit, size: 512)), pixels(try render512(noGround, size: 512)))
            }
            func maxAlpha(_ px: (bytes: [UInt8], width: Int, height: Int), _ p: SIMD2<Float>) -> Int {
                let cx = Int(p.x * Float(px.width)), cy = Int((1 - p.y) * Float(px.height))
                var m = 0
                for y in (cy - 1)...(cy + 1) {
                    for x in (cx - 1)...(cx + 1) where x >= 0 && y >= 0 && x < px.width && y < px.height {
                        m = max(m, Int(px.bytes[(y * px.width + x) * 4 + 3]))
                    }
                }
                return m
            }
            var shadowA = -1, bareA = -1
            for step in 0..<4 {
                let point = SIMD3(bounds.center.x, bounds.min.y,
                                  bounds.center.z + 0.9 * (bounds.max.z - bounds.center.z)
                                  + (0.15 + 0.15 * Float(step)) * bounds.radius)
                guard let p = camera.project(point, aspect: 1) else { continue }
                shadowA = maxAlpha(withGround, p)
                bareA = maxAlpha(without, p)
                if bareA == 0 { break }
            }
            check(shadowA > 12 && bareA == 0,
                  "the ground shadow shows in front of the model's base: α \(shadowA) with the ground, \(bareA) without")

            let (a, b) = try await timed("lighting: rig comparison 256²") {
                (pixels(try render512(lit, size: 256)), pixels(try render512(plain, size: 256)))
            }
            var sum = 0, n = 0
            for i in 0..<(a.width * a.height) {
                for c in 0..<3 { sum += abs(Int(a.bytes[i * 4 + c]) - Int(b.bytes[i * 4 + c])); n += 1 }
            }
            let mean = Double(sum) / Double(max(n, 1))
            check(mean > 1, "the studio rig and ground change the picture (mean difference \(String(format: "%.2f", mean))/255)")
        } catch {
            check(false, "the lighting renders: \(error.localizedDescription)")
        }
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
        let savedAsk = defaults.object(forKey: Objects3DModel.objectAskOverKey)
        defaults.set(1.0, forKey: Objects3DModel.objectAskOverKey)
        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appendingPathComponent("smoke-object3d-\(UUID().uuidString)")
        try? fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer {
            if let savedAsk { defaults.set(savedAsk, forKey: Objects3DModel.objectAskOverKey) }
            else { defaults.removeObject(forKey: Objects3DModel.objectAskOverKey) }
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
        let doc = model.objects3D.newObject3D()
        await settle()
        check(model.frontItem == .object3d(doc.id), "the new object is in front")
        check(onScreen("object3d-view") && onScreen("object3d-empty") && onScreen("object3d-chat"),
              "the workspace shows its empty state and the agent chat")
        check(onScreen("object3d-panel") && onScreen("object3d-ask-over"), "the panel and the Ask over menu are there")
        check(model.objectSummaries.contains { $0.id == doc.id } || { model.objects3D.reloadObjects(); return model.objectSummaries.contains { $0.id == doc.id } }(),
              "the 3D Objects list has it")

        // 3. Pictures.
        model.objects3D.addConcept(png("concept.png", red: 0.8), to: doc)
        model.objects3D.addReferences([png("ref.png", red: 0.2)], to: doc)
        await settle()
        check(doc.project.concepts.count == 1 && doc.project.chosenConcept == doc.project.concepts.first?.id,
              "one concept, chosen")
        check(doc.project.references.count == 1, "one reference")
        check(onScreen("object3d-concept:0") && onScreen("object3d-reference:0") && onScreen("object3d-make"),
              "the concept, the reference and Make 3D are on the panel")

        // 4. Make.
        model.objects3D.makeModel(doc, settings: Object3DMakeSettings())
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
        model.objects3D.adjust(doc, a)
        await waitForJob(doc)
        let v2 = doc.project.version(2)
        check(doc.error == nil && doc.project.versions.count == 2 && doc.project.current == 2 && v2?.parent == 1
              && v2?.origin == .adjusted, "adjusted: v2 from v1\(doc.error.map { ": \($0)" } ?? "")")
        check(abs((v2?.size?[1] ?? 0) - 1.2) < 0.001 && (v2?.note.contains("120 cm") ?? false),
              "v2 is 120 cm high: \(v2?.size ?? []) · \(v2?.note ?? "")")

        // 6. Linear history: back to v1, adjust again.
        model.objects3D.showVersion(1, in: doc)
        var g = Object3DAdjust()
        g.pivot = "ground"
        model.objects3D.adjust(doc, g)
        await waitForJob(doc)
        let v3 = doc.project.version(3)
        check(doc.error == nil && doc.project.versions.count == 3 && v3?.parent == 1 && doc.project.version(2) != nil,
              "v3 continues from v1 and v2 stays\(doc.error.map { ": \($0)" } ?? "")")

        // 7. Pins.
        let pinID = model.objects3D.addPin(position: [0, 0.5, 0], normal: [0, 1, 0], to: doc)
        check(pinID != nil, "a pin was added")
        if let pinID {
            model.objects3D.updatePin(pinID, note: "handle melted", resolved: nil, in: doc)
            model.objects3D.updatePin(pinID, note: nil, resolved: true, in: doc)
        }
        await settle()
        let reloaded = try? model.objectStore.load(doc.id)
        let pin = reloaded?.pins(of: 3).first
        check(pin?.note == "handle melted" && pin?.resolved == true && pin?.position == [0, 0.5, 0] && reloaded == doc.project,
              "the pin is saved with its note and resolved flag")
        check(onScreen("object3d-pin:0"), "the pin is listed in the panel")

        // 7b. The workspace viewer is the live one, with the pin as a marker, picking on, and agreeing with the USDZ.
        if let w = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil && $0.frame.width > 600 }) {
            let lives = liveViews(w.contentView!).filter { !$0.isHiddenOrHasHiddenAncestor }
            check(lives.count == 1, "the workspace viewer is a single Render3DView (\(lives.count) live)")
            if let l = lives.first {
                check(l.markers.count == 1, "the pin is a marker (\(l.markers.count))")
                check(l.picking != nil, "picking is set")
                let c = NSPoint(x: l.bounds.midX, y: l.bounds.midY)
                let r = l.ray(through: c)
                check(l.picking?.intersect(origin: r.origin, direction: r.direction) != nil,
                      "a ray through the view centre hits the model")
                let d = l.settings
                check(d.lightRig == .studio && d.ground.enabled && d.environment == .studio,
                      "the workspace viewer starts with the studio rig, the ground and the studio environment")
                doc.lighting.rig = .dramatic
                await settle(300)
                check(l.settings.lightRig == .dramatic, "choosing the Dramatic rig reaches the viewer (\(l.settings.lightRig))")
                doc.lighting.rig = .studio
                await settle(300)
                check(l.settings.lightRig == .studio, "choosing Studio again reaches the viewer")
            }
            let rtSupported = RenderDevice.shared?.supportsRayTracing ?? false
            if let l = lives.first {
                check(l.settings.rayTracing.enabled == rtSupported && l.settings.rayTracing.samples == 64,
                      "the workspace viewer ray traces by default when supported (\(l.settings.rayTracing.enabled), \(l.settings.rayTracing.samples) samples)")
                doc.lighting.rayTracing = false
                await settle(300)
                check(!l.settings.rayTracing.enabled, "turning Ray tracing off reaches the viewer")
                doc.lighting.rayTracing = true
                await settle(300)
                check(l.settings.rayTracing.enabled == rtSupported, "turning Ray tracing on again reaches the viewer")
                if rtSupported {
                    // Nudge the lighting so the accumulation restarts, then time it to the target.
                    doc.lighting.rig = .dramatic
                    await settle(100)
                    doc.lighting.rig = .studio
                    await settle(100)
                    let t = ContinuousClock.now
                    var reached = false
                    for _ in 0..<150 {
                        if let a = Model3DLiveView.lastAccumulation, a.target == 64, a.done >= a.target { reached = true; break }
                        await settle(100)
                    }
                    let ms = Int((ContinuousClock.now - t) / .milliseconds(1))
                    check(reached, "the viewer's ray tracing reaches 64/64 while still (last \(Model3DLiveView.lastAccumulation.map { "\($0.done)/\($0.target)" } ?? "none"))")
                    say("[perf] ray tracing: 64 samples in \(ms) ms")
                }
            }
            check(onScreen("model3d-lighting"), "the Lighting menu is on screen")
        }

        // 7c. Views: made in the cloud, own pictures, the Multi-view switch, and file cleanup.
        do {
            check(onScreen("object3d-views"), "the Views section is on the panel")
            do {
                let made = try await model.objects3D.makeViewsNow(doc, method: .qwen, sides: [.left, .back, .right])
                let qwenFiles = doc.project.views.map(\.file)
                check(made?.count == 3 && doc.project.views.count == 3 && doc.project.views.allSatisfy { $0.method == .qwen },
                      "three Qwen views were made")
                check(qwenFiles.allSatisfy { $0.hasPrefix("views/") && fm.fileExists(atPath: doc.url($0).path) },
                      "their files are under views/ on disk")
                check(doc.project.views.map(\.side) == [.left, .back, .right], "the views are left, back, right")

                model.objects3D.setMultiView(true, in: doc)
                let vm = try await model.objects3D.makeModelNow(doc, settings: Object3DMakeSettings())
                check(vm?.pictureViews == ["front", "left", "back", "right"],
                      "the multi-view model has pictureViews: \(vm?.pictureViews.map { "\($0)" } ?? "nil")")
                check(vm?.note.contains("with 3 views") == true, "its note says with 3 views: \(vm?.note ?? "nil")")

                _ = try await model.objects3D.makeViewsNow(doc, method: .mvAdapter, sides: [.left, .back, .right])
                check(doc.project.views.count == 3 && doc.project.views.allSatisfy { $0.method == .mvAdapter },
                      "three multi-view-model views replaced them")
                check(qwenFiles.allSatisfy { !fm.fileExists(atPath: doc.url($0).path) }, "the old Qwen files were deleted")
                await settle()
                await object3DSnapshots(name: "object3d-views")

                model.objects3D.useConceptAsFront(doc)
                check(doc.project.view(.front)?.method == .concept, "the concept is the front view")
                let conceptFile = doc.project.concept?.file
                model.objects3D.removeView(.front, from: doc)
                check(conceptFile.map { fm.fileExists(atPath: doc.url($0).path) } == true,
                      "removing the concept view keeps the concept's file")

                let backFile = doc.project.view(.back)?.file
                model.objects3D.removeView(.back, from: doc)
                check(backFile.map { !fm.fileExists(atPath: doc.url($0).path) } == true && doc.project.sideViews.count == 2,
                      "removing the back view deletes its file, two side views left")
            } catch {
                check(false, "the views step ran: \(error)")
            }
            model.objects3D.setMultiView(false, in: doc)
        }

        // 8. Import a GLB without its USDZ.
        let loose = scratch.appendingPathComponent("loose", isDirectory: true)
        try? fm.createDirectory(at: loose, withIntermediateDirectories: true)
        let importNumber = doc.project.nextVersionNumber
        if let v2 {
            let target = loose.appendingPathComponent("chair.glb")
            try? fm.copyItem(at: doc.glbURL(v2), to: target)
            model.objects3D.importModel(target, into: doc)
            await waitForJob(doc)
        }
        let v4 = doc.project.version(importNumber)
        check(doc.error == nil && v4?.origin == .imported && v4?.usdz != nil
              && (v4?.usdz.map { fm.fileExists(atPath: doc.url($0).path) } ?? false),
              "imported: v\(importNumber) with a USDZ from the mesh tools\(doc.error.map { ": \($0)" } ?? "")")

        check(v2.flatMap { doc.usdzURL($0) }.map { modelIOVertexCount($0) > 0 } == true,
              "the USDZ loads in ModelIO with vertices")

        // 8b. Camera: two-finger scroll pans, the wheel zooms within limits, F frames the model again (not while typing).
        await settle(1200)
        await checkViewerCamera(check)

        // 8c. The GLB and USDZ of one version agree (the pin's viewer checks are at 7b).
        if let cur = doc.project.currentVersion, let u = doc.usdzURL(cur),
           let asset = try? GLTFLoader.load(contentsOf: doc.glbURL(cur)) {
            let box = MDLAsset(url: u).boundingBox
            let b = asset.bounds
            let sc = (box.minBounds + box.maxBounds) / 2
            let sr = simd_length(box.maxBounds - box.minBounds) / 2
            let tol = max(sr, 1e-3) * 0.01
            func rel(_ a: Float, _ b: Float) -> Bool { abs(a - b) <= max(abs(b), 1e-3) * 0.01 }
            check(simd_length(sc - b.center) <= tol && rel(b.radius, sr),
                  "the GLB and USDZ of one version agree: centre \(b.center) vs \(sc), radius \(b.radius) vs \(sr)")
            await checkRenders(glb: doc.glbURL(cur), bounds: b, check)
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

        // 9b. Quad remesh (after the history checks above, so their version numbers stay put).
        do {
            // Guide loops on the shown version: a small loop on the front face of the model's bounds.
            var guideCount = 0
            if let shown = doc.project.currentVersion,
               let asset = try? GLTFLoader.load(contentsOf: doc.glbURL(shown)), !asset.bounds.isEmpty {
                let b = asset.bounds
                let c = b.center, h = (b.max - b.min) * 0.1
                let loop = [SIMD3(c.x - h.x, c.y - h.y, b.max.z), SIMD3(c.x + h.x, c.y - h.y, b.max.z),
                            SIMD3(c.x + h.x, c.y + h.y, b.max.z), SIMD3(c.x - h.x, c.y + h.y, b.max.z)]
                let number = shown.number
                let t0 = ContinuousClock.now
                model.objects3D.addGuide(loop, closed: true, to: doc)
                model.objects3D.addGuide(Array(loop.prefix(2)), closed: false, to: doc)
                model.objects3D.addGuide([loop[0]], closed: false, to: doc)   // too short: ignored
                say("[perf] two guides added: \(Int((ContinuousClock.now - t0) / .milliseconds(1))) ms")
                guideCount = doc.project.guides(of: number).count
                check(guideCount == 2, "two guides stored on the shown version: \(guideCount)")
                check(doc.project.version(number)?.guides?.labels == ["", ""], "drawn guides have empty labels")
                let data = try? JSONEncoder().encode(doc.project)
                let back = data.flatMap { try? JSONDecoder().decode(Object3DProject.self, from: $0) }
                check(back?.guides(of: number) == doc.project.guides(of: number), "guides survive encode and decode")
                let bare = Model3DLiveView.markers(pins: [], guides: GuideCurves(), draft: [], bounds: b)
                let t1 = ContinuousClock.now
                let with = Model3DLiveView.markers(pins: [], guides: doc.project.guides(of: number), draft: [], bounds: b)
                let ms = (ContinuousClock.now - t1) / .microseconds(1)
                let drafted = Model3DLiveView.markers(pins: [], guides: GuideCurves(), draft: loop, bounds: b)
                say("[perf] guide markers: \(with.count) in \(ms) us")
                check(bare.isEmpty && with.count > 8, "guides add marker dots: \(bare.count) -> \(with.count)")
                check(drafted.count > loop.count && drafted.contains { $0.scale > 0.5 }, "the draft adds dots and bigger point markers")
                // A guide that is removed, then put back.
                model.objects3D.removeGuide(at: 1, from: doc)
                check(doc.project.guides(of: number).count == 1, "removeGuide drops one curve")
                model.objects3D.addGuide(Array(loop.prefix(2)), closed: false, to: doc)
                doc.guideMode = true
                doc.pinMode = true
                check(!doc.guideMode && doc.pinMode, "pin mode turns guide mode off")
                doc.guideMode = true
                doc.guideDraft = [loop[0]]
                check(!doc.pinMode && doc.guideMode, "guide mode turns pin mode off")
                doc.guideMode = false
                check(doc.guideDraft.isEmpty, "leaving guide mode clears the draft")
                let found = try? await model.objects3D.findLoops(doc)
                check(found != nil && doc.project.guides(of: number).labels.contains(""),
                      "findLoops keeps the drawn guides (\(found?.guides.count ?? -1) found)")
            }
            // Detail stamps on the shown version: two on the model's bounds.
            var stampCount = 0
            if let shown = doc.project.currentVersion,
               let asset = try? GLTFLoader.load(contentsOf: doc.glbURL(shown)), !asset.bounds.isEmpty {
                let b = asset.bounds
                let number = shown.number
                let c = b.center
                let t0 = ContinuousClock.now
                model.objects3D.addDetail(at: SIMD3(c.x, c.y, b.max.z), radius: 0.08 * b.radius, factor: 4, to: doc)
                model.objects3D.addDetail(at: SIMD3(c.x, b.max.y, c.z), radius: 0.08 * b.radius, factor: 0.25, to: doc)
                model.objects3D.addDetail(at: SIMD3(c.x, c.y, b.max.z), radius: 0, factor: 4, to: doc)   // zero radius: ignored
                say("[perf] two detail stamps added: \(Int((ContinuousClock.now - t0) / .milliseconds(1))) ms")
                stampCount = doc.project.density(of: number).count
                check(stampCount == 2, "two detail stamps stored on the shown version: \(stampCount)")
                let data = try? JSONEncoder().encode(doc.project)
                let back = data.flatMap { try? JSONDecoder().decode(Object3DProject.self, from: $0) }
                check(back?.density(of: number) == doc.project.density(of: number), "detail stamps survive encode and decode")
                let bare = Model3DLiveView.markers(pins: [], guides: GuideCurves(), draft: [], bounds: b)
                let t1 = ContinuousClock.now
                let with = Model3DLiveView.markers(pins: [], guides: GuideCurves(), draft: [], density: doc.project.density(of: number), bounds: b)
                let us = (ContinuousClock.now - t1) / .microseconds(1)
                say("[perf] detail markers: \(with.count) in \(us) us")
                check(bare.isEmpty && with.count == 2 * 21, "detail stamps add 21 markers each: \(bare.count) -> \(with.count)")
                model.objects3D.undoDetail(doc)
                check(doc.project.density(of: number).count == 1, "undoDetail removes the last stamp")
                model.objects3D.addDetail(at: SIMD3(c.x, b.max.y, c.z), radius: 0.08 * b.radius, factor: 0.25, to: doc)
                // Mode exclusivity.
                doc.pinMode = false; doc.guideMode = false
                doc.detailMode = true
                doc.pinMode = true
                check(!doc.detailMode && doc.pinMode, "pin mode turns detail mode off")
                doc.guideMode = true
                doc.detailMode = true
                check(!doc.guideMode && !doc.pinMode && doc.detailMode, "detail mode turns guide and pin mode off")
                doc.guideMode = true
                check(!doc.detailMode && doc.guideMode, "guide mode turns detail mode off")
                doc.guideMode = false
            }
            let before = doc.project.versions.count
            let t = ContinuousClock.now
            var quadSettings = RetopoSettings(targetQuads: 600, textureSize: 512)
            quadSettings.adaptive = 0.4
            let vq = try? await model.objects3D.remeshNow(doc, quadSettings)
            let ms = Int((ContinuousClock.now - t) / .milliseconds(1))
            say("[perf] quad remesh job: \(ms) ms")
            check(vq != nil && doc.project.versions.count == before + 1, "the quad remesh made a new version")
            if let vq {
                check((vq.guides?.count ?? 0) >= guideCount && guideCount > 0,
                      "the remeshed version carries the guides: \(vq.guides?.count ?? 0)")
                check(vq.note.contains("guide loop"), "its note mentions the guide loops: \(vq.note)")
                model.objects3D.clearGuides(doc)
                check(doc.project.guides(of: vq.number).isEmpty && doc.project.version(vq.number)?.guides == nil,
                      "clearGuides removes them all")
                check((vq.density?.count ?? 0) == stampCount && stampCount > 0,
                      "the remeshed version keeps the detail stamps: \(vq.density?.count ?? 0)")
                check(vq.note.contains("detail stamp") && vq.note.contains("adaptive"), "its note mentions adaptive and stamps: \(vq.note)")
                model.objects3D.clearDetail(doc)
                check(doc.project.density(of: vq.number).isEmpty && doc.project.version(vq.number)?.density == nil,
                      "clearDetail removes them all")
                check((450...800).contains(vq.quads ?? 0), "it has about 600 quads: \(vq.quads ?? -1)")
                check(vq.origin == .adjusted && vq.note.hasPrefix("Quad remesh"), "origin adjusted, note: \(vq.note)")
                let glb = doc.glbURL(vq)
                let json = (try? Data(contentsOf: glb)).flatMap { try? GLBFile.json(of: $0) } ?? [:]
                let prim = ((json["meshes"] as? [[String: Any]])?.first?["primitives"] as? [[String: Any]])?.first
                let pairs = (prim?["extras"] as? [String: Any])?["quadPairs"] as? Bool
                check(pairs == true, "the first primitive is marked quadPairs: \(String(describing: pairs))")
                let hasNormal = (json["materials"] as? [[String: Any]])?.contains { $0["normalTexture"] != nil } ?? false
                check(hasNormal, "a material has a normalTexture")
                let out = scratch.appendingPathComponent("obj-export", isDirectory: true)
                try? fm.createDirectory(at: out, withIntermediateDirectories: true)
                let objURL = out.appendingPathComponent("quads.obj")
                do {
                    let s = try Model3DOBJ.write(glb: glb, to: objURL)
                    check(s.quads == vq.quads, "the OBJ has \(s.quads) quads, the version says \(vq.quads ?? -1)")
                    let text = (try? String(contentsOf: objURL, encoding: .utf8)) ?? ""
                    let faces = text.split(separator: "\n").filter { $0.hasPrefix("f ") }
                    check(!faces.isEmpty && faces.allSatisfy { $0.split(separator: " ").count == 5 },
                          "every OBJ face has 4 vertices (\(faces.count) faces)")
                } catch { check(false, "the OBJ export ran: \(error.localizedDescription)") }
            }

            // 9b. Manual retopology on the remeshed version.
            if let vq {
                doc.retopoMode = true
                let tEnter = ContinuousClock.now
                do { try await model.objects3D.enterRetopo(doc, .current) } catch { check(false, "enterRetopo ran: \(error.localizedDescription)") }
                say("[perf] enterRetopo: \(Int((ContinuousClock.now - tEnter) / .milliseconds(1))) ms")
                check(doc.retopo != nil, "the retopology opened a cage")
                if var st = doc.retopo {
                    check(st.session.cage.faceCount == vq.quads, "the cage has the version's quads: \(st.session.cage.faceCount) vs \(vq.quads ?? -1)")
                    check(st.sculpt == vq.parent, "the sculpt is the version's parent: \(st.sculpt) vs \(vq.parent ?? -1)")
                    // Move a vertex.
                    let before = st.session.cage.position(0)
                    let off = st.radius * 0.05
                    st.session.checkpoint()
                    var target = [before.x + off, before.y + off, before.z + off]
                    if let surface = st.surface { target = surface.closestPoints(target).points }
                    st.session.setPositions([0], target)
                    let moved = st.session.cage.position(0)
                    check(st.session.edits == 1 && simd_distance(moved, before) > 1e-6, "a vertex moved (edits \(st.session.edits))")
                    st.session.undo()
                    check(st.session.cage.position(0) == before, "undo restores the vertex")
                    st.session.redo()
                    check(st.session.cage.position(0) == moved, "redo moves it again")
                    // Merge two adjacent vertices.
                    let (pairs, _, _) = CageEdit.edges(st.session.cage)
                    let faces = st.session.cage.faceCount, verts = st.session.cage.vertexCount
                    st.session.selectVertices([pairs[0], pairs[1]], extend: false)
                    st.session.mergeSelection(surface: st.surface)
                    let c = st.session.cage
                    var repeated = false
                    for f in 0..<c.faceCount {
                        let vs = Array(c.faceVerts[Int(c.faceStart[f])..<Int(c.faceStart[f + 1])])
                        if Set(vs).count != vs.count { repeated = true }
                    }
                    // Collapsing an edge turns the quads that share it into triangles: faces stay, vertices drop.
                    check(c.vertexCount < verts && c.faceCount >= faces - 2 && c.faceCount <= faces && !repeated,
                          "merging an edge: \(verts)->\(c.vertexCount) vertices, \(faces)->\(c.faceCount) faces, no repeats: \(!repeated)")
                    st.session.undo()
                    check(st.session.cage.faceCount == faces && st.session.cage.vertexCount == verts, "undo restores the merge")
                    st.session.redo()
                    // PR 2 tools on the first edge: loop select, loop cut, slide, dissolve, relax, symmetry.
                    st.session.undo()
                    let (e0, _, _) = CageEdit.edges(st.session.cage)
                    let ea = e0[0], eb = e0[1]
                    st.session.selectLoop(ea, eb, extend: false)
                    check((st.session.loop?.vertices.count ?? 0) >= 3, "selectLoop found a loop of \(st.session.loop?.vertices.count ?? 0) vertices")
                    let f0 = st.session.cage.faceCount
                    let s0 = st.session.stats
                    let tCut = ContinuousClock.now
                    let cut = st.session.insertLoop(ea, eb, t: 0.5, surface: st.surface)
                    say("[perf] insertLoop: \(Int((ContinuousClock.now - tCut) / .milliseconds(1))) ms")
                    let s1 = st.session.stats
                    check(cut != nil && st.session.cage.faceCount >= f0 + 4, "insertLoop added faces: \(f0)->\(st.session.cage.faceCount)")
                    check(s1.ngons == s0.ngons || (s1.triangles == s0.triangles && s1.ngons == 0), "the loop cut keeps quads: \(s0.quads)q/\(s0.triangles)t/\(s0.ngons)n -> \(s1.quads)q/\(s1.triangles)t/\(s1.ngons)n")
                    check(st.session.loop != nil && (st.session.loop?.vertices ?? []).allSatisfy { st.session.selectedVertices[Int($0)] }, "the new loop is selected")
                    let preSlide = st.session.cage.positions
                    st.session.beginSlide()
                    st.session.slide(0.5, surface: st.surface)
                    st.session.endSlide()
                    check(st.session.cage.positions != preSlide, "sliding moved the loop")
                    st.session.undo()
                    check(st.session.cage.positions == preSlide, "undo restores the slide")
                    // Undo clears the selection (and the stored loop): pick the cut loop again, then dissolve it.
                    let fCut = st.session.cage.faceCount
                    if let c = cut, c.vertices.count >= 2 { st.session.selectLoop(c.vertices[0], c.vertices[1], extend: false) }
                    check(st.session.loop != nil, "the cut loop can be selected again")
                    st.session.dissolveLoop()
                    check(st.session.cage.faceCount == f0, "dissolving the loop restores the faces: \(st.session.cage.faceCount) vs \(f0)")
                    st.session.undo()
                    check(st.session.cage.faceCount == fCut, "undo brings the loop back: \(st.session.cage.faceCount) vs \(fCut)")
                    if let c = cut, c.vertices.count >= 2 { st.session.selectLoop(c.vertices[0], c.vertices[1], extend: false) }
                    if let loop = st.session.loop {
                        let before = st.session.cage.positions
                        st.session.checkpoint()
                        st.session.relax(loop.vertices, weights: [Float](repeating: 1, count: loop.vertices.count), strength: 1, surface: st.surface)
                        check(st.session.cage.positions != before, "relaxing the loop moved vertices")
                        st.session.undo()
                    }
                    // Symmetry: the axis with the most partners.
                    var best = (axis: SymmetryAxis.x, paired: -1)
                    let tSym = ContinuousClock.now
                    for axis in SymmetryAxis.allCases {
                        st.session.setSymmetry(Symmetry.Plane(axis: axis, offset: st.center[axis.index]), tolerance: 0.005 * st.radius)
                        let paired = st.session.partners.reduce(0) { $0 + ($1 >= 0 ? 1 : 0) }
                        say("[perf] symmetry \(axis.rawValue): \(paired)/\(st.session.partners.count) paired")
                        if paired > best.paired { best = (axis, paired) }
                    }
                    st.session.setSymmetry(Symmetry.Plane(axis: best.axis, offset: st.center[best.axis.index]), tolerance: 0.005 * st.radius)
                    say("[perf] symmetric setup (3 axes): \(Int((ContinuousClock.now - tSym) / .milliseconds(1))) ms")
                    let total = max(st.session.partners.count, 1)
                    // The smoke's remesh wasn't made with symmetry, so only some vertices pair; the pairing must be mutual.
                    let p = st.session.partners
                    let mutual = p.indices.allSatisfy { p[$0] < 0 || (Int(p[$0]) < p.count && Int(p[Int(p[$0])]) == $0) }
                    check(best.paired > 0 && mutual, "mirror partners are found and mutual on axis \(best.axis.rawValue): \(best.paired)/\(total)")
                    st.session.setSymmetry(nil, tolerance: 0.005 * st.radius)
                    st.session.clearSelection()
                    st.refresh()
                    check(st.lines.count > 0 && !st.markers.isEmpty, "the overlay has \(st.lines.count) lines and \(st.markers.count) markers")
                    doc.retopo = st
                }
                await snapshots()
                let tSave = ContinuousClock.now
                let versions = doc.project.versions.count
                do {
                    let saved = try await model.objects3D.saveRetopo(doc)
                    say("[perf] saveRetopo: \(Int((ContinuousClock.now - tSave) / .milliseconds(1))) ms")
                    check(doc.project.versions.count == versions + 1, "saving made a new version")
                    check(saved.note.hasPrefix("Manual retopo"), "its note: \(saved.note)")
                    check((saved.quads ?? 0) > 0, "it has quads: \(saved.quads ?? -1)")
                    check(doc.retopo?.session.edits == 0, "the session has no unsaved edits")
                } catch { check(false, "saveRetopo ran: \(error.localizedDescription)") }
                doc.retopoMode = false
                check(doc.retopo == nil, "closing the retopology drops the session")

                // 9c. Quad Draw on an empty cage.
                doc.retopoMode = true
                do { try await model.objects3D.enterRetopoStarting(doc, .empty) } catch { check(false, "enterRetopo(.empty) ran: \(error.localizedDescription)") }
                check(doc.retopo?.session.cage.faceCount == 0 && doc.retopo?.tool == .draw, "starting empty opens an empty cage with the Draw tool")
                // The current version is now the saved manual retopo (quads): starting empty still snaps to the sculpt.
                check(doc.retopo?.sculpt == vq.parent, "starting empty on a quad version uses the sculpt: \(doc.retopo?.sculpt ?? -1) vs \(vq.parent ?? -1)")
                if var st = doc.retopo {
                    let tDraw = ContinuousClock.now
                    let r = st.radius, s = 0.1 * r
                    var raw = [Float]()
                    for (x, y) in [(Float(0), Float(0)), (s, 0), (s, s), (0, s)] {
                        raw.append(contentsOf: [st.center.x + x, st.center.y + y, st.center.z + r])
                    }
                    let snapped = st.surface?.closestPoints(raw).points ?? raw
                    var made: Int32?
                    for i in 0..<4 {
                        made = st.session.drawPoint(SIMD3(snapped[i * 3], snapped[i * 3 + 1], snapped[i * 3 + 2]), normal: SIMD3(0, 0, 1))
                    }
                    check(made != nil && st.session.cage.faceCount == 1 && st.session.stats.quads == 1 && st.session.drawPicks.isEmpty,
                          "four points made one quad: \(st.session.stats.quads)")
                    // Grow a strip from a border edge.
                    let c = st.session.cage
                    let (pairs, boundary, _) = CageEdit.edges(c)
                    if let e = boundary.firstIndex(of: true) {
                        let a = pairs[2 * e], b = pairs[2 * e + 1]
                        let pa = c.position(Int(a)), pb = c.position(Int(b))
                        var centroid = SIMD3<Float>.zero
                        for v in 0..<c.vertexCount { centroid += c.position(v) }
                        centroid /= Float(c.vertexCount)
                        let out = simd_normalize((pa + pb) / 2 - centroid) * (0.1 * r)
                        let target = st.surface?.closestPoints([pa.x + out.x, pa.y + out.y, pa.z + out.z,
                                                                pb.x + out.x, pb.y + out.y, pb.z + out.z]).points
                            ?? [pa.x + out.x, pa.y + out.y, pa.z + out.z, pb.x + out.x, pb.y + out.y, pb.z + out.z]
                        check(st.session.beginExtrude(a, b) != nil, "beginExtrude took a border edge")
                        st.session.moveExtrude(SIMD3(target[0], target[1], target[2]), SIMD3(target[3], target[4], target[5]))
                        st.session.endExtrude(welds: [])
                        let s2 = st.session.stats
                        check(st.session.cage.faceCount == 2 && s2.quads == 2 && s2.nonManifoldEdges == 0 && s2.boundaryEdges == 6,
                              "the strip made 2 quads, interior edges have 2 faces (boundary \(s2.boundaryEdges), non-manifold \(s2.nonManifoldEdges))")
                        st.session.undo()
                        check(st.session.cage.faceCount == 1, "undo takes the strip back: \(st.session.cage.faceCount)")
                    } else { check(false, "the quad has a border edge") }
                    // Half-built points cancel cleanly.
                    let faces = st.session.cage.faceCount
                    let p0 = st.session.cage.position(0)
                    _ = st.session.drawPoint(p0 + SIMD3(0, 0, 0.3 * r), normal: nil)
                    _ = st.session.drawPoint(p0 + SIMD3(0, 0.3 * r, 0.3 * r), normal: nil)
                    st.session.drawCancel()
                    check(st.session.cage.faceCount == faces && st.session.drawPicks.isEmpty && st.session.drawLoose.isEmpty,
                          "cancelling the points leaves \(st.session.cage.faceCount) face(s)")
                    st.refresh()
                    doc.retopo = st
                    say("[perf] quad draw (4 points, strip, undo, cancel): \(Int((ContinuousClock.now - tDraw) / .milliseconds(1))) ms")
                }
                let drawVersions = doc.project.versions.count
                let tDrawSave = ContinuousClock.now
                do {
                    let saved = try await model.objects3D.saveRetopo(doc)
                    say("[perf] saveRetopo (drawn): \(Int((ContinuousClock.now - tDrawSave) / .milliseconds(1))) ms")
                    check(doc.project.versions.count == drawVersions + 1 && (saved.quads ?? 0) >= 1, "the drawn cage saved with \(saved.quads ?? -1) quad(s)")
                } catch { check(false, "saveRetopo (drawn) ran: \(error.localizedDescription)") }
                doc.retopoMode = false

                // 9d. Stroke tools (contours, fill, strip, bridge) on a fresh empty cage.
                doc.retopoMode = true
                do { try await model.objects3D.enterRetopoStarting(doc, .empty) } catch { check(false, "enterRetopo(.empty) for strokes ran: \(error.localizedDescription)") }
                if var st = doc.retopo {
                    let t9d = ContinuousClock.now
                    let r = st.radius, c = st.center
                    check(!st.sculptPositions.isEmpty && !st.sculptTriangles.isEmpty, "the state keeps the welded sculpt for sections")
                    // 1. Three contour rings joined into a tube.
                    var counts: [Int] = []
                    for off in [Float(-0.2), 0, 0.2] {
                        let o = c + SIMD3(0, off * r, 0)
                        let loops = PlaneSection.section(positions: st.sculptPositions, triangles: st.sculptTriangles,
                                                         point: o, normal: SIMD3(0, 1, 0))
                        let probe = st.surface?.closestPoints([o.x, o.y, o.z + r]).points ?? [o.x, o.y, o.z + r]
                        guard let i = PlaneSection.nearestLoop(loops, to: SIMD3(probe[0], probe[1], probe[2])) else {
                            check(false, "the plane at y offset \(off) found a section loop")
                            continue
                        }
                        var flat = [Float]()
                        for p in loops[i] { flat.append(p.x); flat.append(p.y); flat.append(p.z) }
                        counts.append(st.session.addContour(flat, count: 8, surface: st.surface))
                    }
                    check(counts == [0, 8, 8], "contour rings made faces \(counts) (want [0, 8, 8])")
                    check(st.session.cage.faceCount == 16 && st.session.stats.nonManifoldEdges == 0,
                          "the tube has \(st.session.cage.faceCount) faces, non-manifold \(st.session.stats.nonManifoldEdges)")
                    // 2. Fill one end of the tube.
                    st.session.endContours()
                    let faces0 = st.session.cage.faceCount
                    let (pairs, boundary, _) = CageEdit.edges(st.session.cage)
                    var ends: [(Int32, Int32)] = []
                    var ys = Set<Float>()
                    for e in 0..<boundary.count where boundary[e] {
                        let a = pairs[2 * e], b = pairs[2 * e + 1]
                        let ya = st.session.cage.position(Int(a)).y, yb = st.session.cage.position(Int(b)).y
                        if abs(ya - yb) < 1e-5 * max(r, 1) { ends.append((a, b)); ys.insert(ya) }
                    }
                    check(ys.count == 2, "the tube has two border rings: \(ys.count)")
                    if let (a, b) = ends.first {
                        let filled = st.session.fillHole(a, b, surface: st.surface)
                        check((filled?.faces ?? 0) > 0, "fillHole closed an end with \(filled?.faces ?? -1) faces")
                        let fs = st.session.stats
                        check(fs.triangles == 0 && fs.ngons == 0 && fs.nonManifoldEdges == 0,
                              "the fill stays all-quad (\(fs.triangles) tri, \(fs.ngons) n-gons, \(fs.nonManifoldEdges) non-manifold)")
                        st.session.undo()
                        check(st.session.cage.faceCount == faces0, "undo takes the fill back: \(st.session.cage.faceCount) vs \(faces0)")
                    }
                    // 3. A strip on the surface.
                    var raw = [Float]()
                    for i in 0..<5 {
                        let x = (-0.15 + 0.075 * Float(i)) * r
                        raw.append(contentsOf: [c.x + x, c.y + 0.35 * r, c.z + r])
                    }
                    let hits = st.surface?.closestPoints(raw).points ?? raw
                    var nrm = [Float]()
                    for _ in 0..<5 { nrm.append(contentsOf: [0, 0, 1]) }
                    let made = st.session.strokeStrip(hits, normals: nrm, width: 0.05 * r, startEdge: nil, weldRadius: 0, surface: st.surface)
                    check(made >= 2, "the strip made \(made) faces")
                    st.session.undo()
                    // 4. Bridge two tube ends (one border edge per ring).
                    var pick: [Float: (Int32, Int32)] = [:]
                    for (a, b) in ends { pick[st.session.cage.position(Int(a)).y] = (a, b) }
                    let two = pick.values.sorted { $0.0 < $1.0 }
                    if two.count == 2 {
                        st.session.selectBorder(two[0].0, two[0].1, extend: false)
                        st.session.selectBorder(two[1].0, two[1].1, extend: true)
                        let bridged = st.session.bridgeSelection(segments: 1, surface: st.surface)
                        check(bridged != nil, "bridgeSelection took the two rings")
                        st.session.undo()
                    } else { check(false, "found one border edge on each tube end") }
                    st.session.clearSelection()
                    st.refresh()
                    doc.retopo = st
                    say("[perf] stroke tools (3 rings, fill, strip, bridge): \(Int((ContinuousClock.now - t9d) / .milliseconds(1))) ms")
                }
                let strokeVersions = doc.project.versions.count
                do {
                    let saved = try await model.objects3D.saveRetopo(doc)
                    check(doc.project.versions.count == strokeVersions + 1 && (saved.quads ?? 0) >= 16,
                          "the tube cage saved with \(saved.quads ?? -1) quads")
                } catch { check(false, "saveRetopo (strokes) ran: \(error.localizedDescription)") }
                doc.retopoMode = false
            }
        }

        // 10. Nothing to model from.
        let empty = model.objects3D.newObject3D()
        model.objects3D.makeModel(empty, settings: Object3DMakeSettings())
        check(empty.error?.lowercased().contains("add a picture") == true, "an empty object says to add a picture first")

        // 11. Close and delete.
        let ids = [doc.id, empty.id]
        for id in ids { model.objects3D.closeObject3D(id) }
        check(!model.objects.contains { ids.contains($0.id) }, "both objects are closed")
        for id in ids { model.objects3D.deleteObject3D(id) }
        check(!model.objectSummaries.contains { ids.contains($0.id) }, "both are gone from the list")

        say(ok ? "all ok" : "FAILED")
        return ok
    }
}
