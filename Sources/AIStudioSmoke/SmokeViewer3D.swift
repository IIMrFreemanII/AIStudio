import AIStudioAppCore
import AppKit
import Foundation
import ImageIO
import MetalGraphicsAutomation
import Render3D
import Retopo
import ChatKit
import AIStudioLibrary
import MLXDiffusionCore
import Viewer3D

extension SmokeTest {
    /// A UV sphere GLB of `segments` × `rings` quads (two triangles each), radius 0.5, for the viewers' checks and the
    /// orbit timings (a heavy model at 512 × 256: 262,144 triangles).
    static func sphereGLB(segments: Int, rings: Int, to url: URL) throws {
        var positions: [Float] = [], normals: [Float] = [], uvs: [Float] = [], triangles: [Int32] = []
        for r in 0...rings {
            let v = Float(r) / Float(rings), phi = v * .pi
            for s in 0...segments {
                let u = Float(s) / Float(segments), theta = u * 2 * .pi
                let n = SIMD3<Float>(sin(phi) * cos(theta), cos(phi), sin(phi) * sin(theta))
                positions += [n.x * 0.5, n.y * 0.5, n.z * 0.5]
                normals += [n.x, n.y, n.z]
                uvs += [u, v]
            }
        }
        let row = Int32(segments + 1)
        for r in 0..<Int32(rings) {
            for s in 0..<Int32(segments) {
                let a = r * row + s, b = a + 1, c = a + row, d = c + 1
                triangles += [a, c, b, b, c, d]
            }
        }
        try GLBWriter.write(BakedModel(positions: positions, normals: normals, uvs: uvs, triangles: triangles), to: url, name: "sphere")
    }

    /// The 3D viewers on MetalGraphics (`Render3DViewportHost`s in the tree): a GLB as the results pane's result, in
    /// the full-window viewer and in the chat's viewer; the `viewer3d.*` commands move its camera, change its view and
    /// lighting and capture a still; the window goes idle once it has refined. Render's save panels are not opened.
    @MainActor
    static func checkViewer3D(
        _ model: AppModel, check: (Bool, String) -> Void,
        run: (String, AutomationValue) async -> AutomationValue?,
        commands: [String: AutomationHost.Command]
    ) async {
        guard Viewer3DBridge.current != nil else { return check(false, "the window has a 3D viewers' bridge") }
        guard RenderDevice.shared != nil else { return check(true, "3D viewers skipped: no Metal 4 GPU") }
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
        func viewer(_ id: String) async -> AutomationValue? {
            guard let r = await run("viewer3d.inspect", .object([:])) else { return nil }
            return r["viewers"].array?.first { $0["id"].string == id }
        }
        func waitLive(_ id: String) async -> AutomationValue? {
            for _ in 0..<100 {
                if let v = await viewer(id), v["live"].bool == true, (v["framesDrawn"].number ?? 0) > 0 { return v }
                try? await Task.sleep(for: .milliseconds(100))
            }
            return await viewer(id)
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("smoke-viewer3d-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let glb = dir.appendingPathComponent("sphere.glb")
        do { try sphereGLB(segments: 48, rings: 24, to: glb) } catch { return check(false, "a sphere GLB to show: \(error)") }

        await refuses("viewer3d.orbit", ["viewer": "nope"], "an unknown viewer")
        // The results pane's result.
        let tab = model.newTab()
        let shown = model.showResultsPane
        defer {
            model.viewerResult = nil
            model.chatViewer = nil
            model.showResultsPane = shown
            model.closeTab(tab.id)
        }
        model.showResultsPane = true
        let result = NodeResult(node: "save", kind: .model3d, image: nil, url: glb)
        tab.outputs = [result]
        model.show(result, in: tab)
        let live = await waitLive(Viewer3DBridge.result)
        check(live?["live"].bool == true && live?["faces"].number == 48 * 24 * 2,
              "the results pane shows a GLB in the tree's viewport (\(live?["faces"] ?? .null) faces, \(live?["framesDrawn"] ?? .null) frames)")
        check(ScreenAnchors.frame("model3d-lighting") != nil, "the viewer's Lighting menu is on screen (model3d-lighting)")
        if let r = await run("viewer3d.orbit", ["viewer": "result", "azimuth": 90, "elevation": 20, "zoom": 1.5]) {
            let az = r["camera"]["azimuth"].number ?? 0, el = r["camera"]["elevation"].number ?? 0, z = r["camera"]["zoom"].number ?? 0
            if mainWindowIsHidden {
                // The camera moves in the viewport's next drawn frame.
                print("[smoke-metalgraphics] skip: viewer3d.orbit moves the camera to a shot (the window is covered or the screen locked)")
            } else {
                check(abs(az - 90) < 0.5 && abs(el - 20) < 0.5 && abs(z - 1.5) < 0.01, "viewer3d.orbit moves the camera to a shot (\(az)°, \(el)°, ×\(z))")
            }
        }
        if let r = await run("viewer3d.orbit", ["viewer": "result", "dx": 40]) {
            check(abs((r["camera"]["azimuth"].number ?? 90) - 90) > 1, "viewer3d.orbit by a drag turns it (\(r["camera"]["azimuth"]))")
        }
        if let r = await run("viewer3d.frame", ["viewer": "result"]) {
            check(abs((r["camera"]["zoom"].number ?? 0) - 1) < 0.01, "viewer3d.frame frames the model again, as F does")
        }
        if let r = await run("viewer3d.lighting", ["viewer": "result", "entry": "rig:dramatic", "view": "clay"]) {
            let dramatic = r["lighting"].array?.first { $0["entry"].string == "rig:dramatic" }
            check(dramatic?["checked"].bool == true && r["view"].string == "clay", "viewer3d.lighting picks a rig and the clay view")
            check(Viewer3DBridge.current?.slots["result"]?.host?.settings.lightRig == .dramatic
                  && Viewer3DBridge.current?.slots["result"]?.host?.settings.viewMode == .clay, "…and the viewport draws with them")
        }
        await refuses("viewer3d.lighting", ["viewer": "result", "entry": "rig:nope"], "an unknown entry")
        _ = await run("viewer3d.lighting", ["viewer": "result", "entry": "rig:studio", "view": "textured"])
        if let r = await run("viewer3d.capture", ["viewer": "result", "size": 256]), let path = r["path"].string {
            let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil)
            let image = src.flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
            check(image != nil && max(image!.width, image!.height) == 256, "viewer3d.capture writes a still of it (\(r["width"]) × \(r["height"]))")
            try? FileManager.default.removeItem(atPath: path)
        }
        if mainWindowIsHidden {
            print("[smoke-metalgraphics] skip: a still model refines, then its viewport draws nothing (the window is covered or the screen locked)")
        } else {
            // Still: the refinement finishes and the viewport stops drawing.
            var idle = false
            var last: AutomationValue?
            let start = ContinuousClock.now
            for _ in 0..<300 {
                try? await Task.sleep(for: .milliseconds(100))
                last = await viewer("result")
                guard let a = last, a["samples"]["done"].number == a["samples"]["target"].number else { continue }
                let before = a["framesDrawn"].number ?? 0
                try? await Task.sleep(for: .milliseconds(500))
                if let b = await viewer("result"), b["framesDrawn"].number == before { idle = true; break }
            }
            let ms = Int((ContinuousClock.now - start) / .milliseconds(1))
            check(idle, "a still model refines, then its viewport draws nothing (\(ms) ms; samples \(last?["samples"]["done"] ?? .null)/\(last?["samples"]["target"] ?? .null), \(last?["framesDrawn"] ?? .null) frames)")
        }
        // The full-window viewer: the pane's viewport gives way.
        model.viewerResult = result
        let v = await waitLive(Viewer3DBridge.viewer)
        check(v?["live"].bool == true, "the full-window viewer shows it in its own viewport")
        check(await viewer(Viewer3DBridge.result)?["file"] == .null, "the pane's viewer lets the model go under it")
        model.viewerResult = nil
        // The chat's viewer.
        model.chatViewer = ChatViewerItem(urls: [glb], index: 0, titles: ["Sphere"])
        let c = await waitLive(Viewer3DBridge.chatViewer)
        check(c?["live"].bool == true, "the chat's viewer shows a 3D model in the tree's viewport")
        model.chatViewer = nil
        try? await Task.sleep(for: .milliseconds(200))
        check(await viewer(Viewer3DBridge.chatViewer)?["file"] == .null, "closing the chat's viewer lets it go")
    }
}
