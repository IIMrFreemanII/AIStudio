import Object3DChats
import AIStudioAppCore
import AIStudioLibrary
import Agent
import AppKit
import AVFoundation
import Foundation
import ImageIO
import LLMClient
import NodesRemote
import Render3D
import UniformTypeIdentifiers
import Objects3D
import ChatKit

extension SmokeTest {
    /// `--smoke-object3d-agent <gpu server url>`: the 3D object's agent chat against the fake GPU server
    /// (`AISTUDIO_FAKE_MODELS=1 AISTUDIO_FAKE_LLM=1`; fake H3 Image and Hunyuan3D, the real CPU mesh tools), its replies
    /// played by a scripted model. The test plays the user: it sends messages, declines a cost sheet, then closes and
    /// reopens the object and deletes it.
    static func runObject3DAgent(_ model: AppModel, url: String) async -> Bool {
        func say(_ s: String) { print("[smoke-object3d-agent] \(s)"); fflush(stdout) }
        var ok = true
        func check(_ cond: Bool, _ what: String) {
            say((cond ? "ok   " : "FAIL ") + what)
            if !cond { ok = false }
        }
        let fm = FileManager.default

        // The GPU server and its fake LLM (the chat needs a model to talk to; the script stands in for its words).
        let conn = ServerConnection(name: "Smoke GPU", kind: .gpu, baseURL: url)
        model.connections.save(conn, token: "smoke")
        await model.connections.test(conn.id)
        guard case .gpuOnline? = model.connections.status[conn.id] else { say("server not reachable"); return false }
        try? fm.removeItem(at: model.gpuTimingsURL)
        let llm = model.llm
        guard let client = llm.client(conn.id) else { say("no client"); return false }
        await llm.refresh(conn.id)
        var mid = llm.listings[conn.id]?.models.first { $0.repo == "fake/tiny" || $0.id == "fake/tiny" }?.id
        if mid == nil {
            guard let st = try? await client.install(LLMInstallRequest(url: "fake/tiny")) else { say("install failed"); return false }
            mid = st.id
            for _ in 0..<150 {
                await llm.refresh(conn.id)
                if llm.listings[conn.id]?.models.contains(where: { $0.id == mid && $0.installed == true }) == true { break }
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
        guard let mid else { say("no model"); return false }
        let key = LLMKey(serverID: conn.id, modelID: mid)
        model.chatsModel.lastChatModel = key
        let script = ScriptedObjectChat()
        model.chatsModel.object3DChatClient = script
        let defaults = UserDefaults.standard
        let savedAsk = defaults.object(forKey: Objects3DModel.objectAskOverKey)
        defaults.set(1.0, forKey: Objects3DModel.objectAskOverKey)
        let scratch = fm.temporaryDirectory.appendingPathComponent("smoke-object3d-agent-\(UUID().uuidString)")
        try? fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer {
            model.chatsModel.object3DChatClient = nil
            if let savedAsk { defaults.set(savedAsk, forKey: Objects3DModel.objectAskOverKey) }
            else { defaults.removeObject(forKey: Objects3DModel.objectAskOverKey) }
            try? fm.removeItem(at: scratch)
        }

        func png(_ name: String) -> URL {
            let u = scratch.appendingPathComponent(name)
            if let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 64, bitsPerSample: 8,
                                          samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                          colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) {
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
                NSColor(calibratedRed: 0.5, green: 0.35, blue: 0.2, alpha: 1).setFill()
                NSRect(x: 0, y: 0, width: 64, height: 64).fill()
                NSGraphicsContext.restoreGraphicsState()
                try? rep.representation(using: .png, properties: [:])?.write(to: u)
            }
            return u
        }

        // 1. A new object with a reference and its agent chat.
        let doc = model.objects3D.newObject3D()
        model.objects3D.addReferences([png("ref.png")], to: doc)
        guard let chat = doc.chat else { check(false, "the object has an agent chat"); return false }
        let chatID = chat.id
        model.chatsModel.setModel(key, for: chat)
        check(chat.isObject3D && model.helperChats.contains { $0 === chat } && !model.chats.contains { $0.id == chatID }
              && doc.project.chatID == chatID && doc.project.references.count == 1,
              "the chat belongs to the object: in the helper chats, not in the chat list")

        /// Sends a message and waits for the reply; with `decline`, a cost sheet that appears is cancelled.
        func send(_ text: String, decline: Bool = false) async {
            model.chatsModel.sendText(chat, text)
            let deadline = Date().addingTimeInterval(120)
            while chat.isStreaming, Date() < deadline {
                if decline, doc.pendingGate != nil { doc.pendingGate = nil }
                try? await Task.sleep(for: .milliseconds(50))
            }
            if chat.isStreaming { say("the reply is still running after 120 s"); model.chatsModel.stopReply(chat) }
        }
        func toolTurns(_ chat: ChatDocument, _ name: String) -> [ChatTurn] {
            let ids = Set(chat.transcript.turns.flatMap(\.toolCalls).filter { $0.name == name }.map(\.id))
            return chat.transcript.turns.filter { $0.role == .tool && ids.contains($0.toolCallID ?? "") }
        }
        let folder = model.chatsModel.chatStore.filesFolder(chatID)
        func kept(_ name: String) -> Bool {
            toolTurns(chat, name).contains { t in
                !t.images.isEmpty && t.images.allSatisfy { fm.fileExists(atPath: folder.appendingPathComponent($0).path) }
            }
        }

        // 2. A request: brief, concepts, a model, a size, an export.
        await send("a wooden treasure chest")
        let p = doc.project
        check(p.brief == "a wooden treasure chest with iron bands, game prop", "the brief was set: \(p.brief)")
        check(p.concepts.count == 2 && p.chosenConcept == p.concepts.first?.id, "2 concepts, the first chosen (\(p.concepts.count))")
        let v1 = p.version(1), v2 = p.version(2)
        check(p.versions.count == 2 && v1?.origin == .generated && v2?.origin == .adjusted && v2?.parent == 1,
              "v1 generated, v2 adjusted from it (\(p.versions.map(\.number)))")
        check(abs((v2?.size?[1] ?? 0) - 0.6) < 0.002, "v2 is 60 cm high: \(v2?.size ?? [])")
        let exported = doc.folder.appendingPathComponent("export", isDirectory: true)
            .appendingPathComponent("\(p.name) v2.glb")
        check(fm.fileExists(atPath: exported.path), "the GLB was exported to export/: \(exported.lastPathComponent)")
        check(kept("draw_concepts") && kept("judge_model") && kept("make_model"),
              "the concepts and the views are kept as pictures on their tool cards")
        check(chat.transcript.turns.last?.text == "Done.", "the reply ends with the agent's words (\(chat.transcript.turns.last?.text ?? "none"))")
        check(toolTurns(chat, "object_state").first?.text.contains("Brief:") == true, "object_state answers with the object")

        // Renders, for a look.
        if let dir = ProcessInfo.processInfo.environment["AISTUDIO_SMOKE_SNAPSHOTS"], let v2 {
            let glb = doc.glbURL(v2)
            try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
            let pin = Object3DPin(position: [0, 0.6, 0], normal: [0, 1, 0], note: "lid")
            func jpg(_ image: CGImage?, _ name: String) {
                guard let image, let data = CFDataCreateMutable(nil, 0),
                      let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return }
                CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
                if CGImageDestinationFinalize(dest) {
                    try? (data as Data).write(to: URL(fileURLWithPath: dir).appendingPathComponent(name))
                }
            }
            jpg(Object3DRender.views(glb: glb), "object3d-views.jpg")
            jpg(Object3DRender.pin(glb: glb, pin: pin), "object3d-pin.jpg")
            jpg(Object3DRender.pictures(p.concepts.map { doc.url($0.file) } + p.references.map { doc.url($0.file) },
                                        labels: ["1", "2", "r1"]), "object3d-pictures.jpg")
        }

        // 3. A pin: look, change the concept, retexture, resolve.
        let pinID = model.objects3D.addPin(position: [0, 0.6, 0], normal: [0, 1, 0], to: doc)
        if let pinID { model.objects3D.updatePin(pinID, note: "lid hinge melted", resolved: nil, in: doc) }
        await send("fix the pin")
        let p3 = doc.project
        let v3 = p3.version(3)
        check(p3.concepts.count == 3 && p3.chosenConcept == p3.concepts.last?.id, "a changed concept was added and chosen (\(p3.concepts.count))")
        check(v3?.origin == .retextured && v3?.parent == 2 && v3?.note.contains("concept 3") == true,
              "v3 is a retexture of v2 from concept 3 (\(v3?.note ?? "none"))")
        let pin = p3.pins(of: 2).first
        check(pin?.resolved == true && pin?.note.contains("fixed: new texture") == true, "the pin on v2 is resolved: \(pin?.note ?? "none")")
        check(kept("look_at_pin"), "the pin view is kept as a picture")
        check(chat.transcript.turns.last?.text == "Fixed.", "the reply ends with the agent's words")
        // The instructions are built when a reply starts: this one's carry the brief, the concepts and v2 with its pin.
        check(script.systemPrompt.contains("a wooden treasure chest with iron bands") && script.systemPrompt.contains("<Picture")
              && script.systemPrompt.contains("v2 — adjusted") && script.systemPrompt.contains("lid hinge melted (open)"),
              "the instructions carry the brief, the <Picture rule, the versions and the open pin")

        // 3b. Showing it: view, camera, stills (PNG, EXR, another shape and background) and a turntable.
        await send("show it off")
        check(doc.lighting.environment == .sunset && doc.lighting.rig == .dramatic, "set_view: sunset environment, dramatic lights")
        check(!doc.lighting.bloom && !doc.lighting.vignette && doc.viewMode == .textured, "set_view: effects off, textured again")
        check(doc.cameraShot == CameraShot(azimuth: 0, elevation: 30, zoom: 1.2), "set_camera: \(String(describing: doc.cameraShot))")
        if let view = doc.viewHandle.view {
            let g = CameraShot(view.cameraGoal)
            check(abs(g.azimuth - 0) < 0.01 && abs(g.elevation - 30) < 0.01 && abs(g.zoom - 1.2) < 0.01, "the live viewer moved to the shot: \(g)")
        }
        let renders = doc.folder.appendingPathComponent("renders", isDirectory: true)
        let base = "\(doc.project.name) v3"
        func pixels(_ url: URL) -> (Int, Int)? {
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
                  let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
            return (w, h)
        }
        let still1 = pixels(renders.appendingPathComponent("\(base) still 1.png"))
        check(still1?.0 == 1024 && still1?.1 == 1024, "still 1 is a 1024×1024 PNG: \(String(describing: still1))")
        let exrSize = (try? fm.attributesOfItem(atPath: renders.appendingPathComponent("\(base) still 2.exr").path)[.size] as? Int) ?? 0
        check(exrSize > 0, "still 2 is an EXR file (\(exrSize) bytes)")
        let still3 = pixels(renders.appendingPathComponent("\(base) still 3.png"))
        check(still3?.0 == 512 && still3?.1 == 288, "still 3 is a 512×288 PNG: \(String(describing: still3))")
        let movie = renders.appendingPathComponent("\(base) turntable 1.mp4")
        check(fm.fileExists(atPath: movie.path), "the turntable file exists")
        let asset = AVURLAsset(url: movie)
        let duration = (try? await asset.load(.duration).seconds) ?? 0
        let track = try? await asset.loadTracks(withMediaType: .video).first
        let natural = try? await track?.load(.naturalSize)
        check(duration > 0.9 && duration < 1.1, "the turntable lasts \(duration) s")
        check(natural?.width == 512 && natural?.height == 512, "the turntable is 512×512: \(String(describing: natural))")
        check(kept("render_still"), "the stills are kept as pictures on their tool cards")
        let tfiles = toolTurns(chat, "render_turntable").flatMap { $0.toolFiles ?? [] }
        check(tfiles.contains { $0.hasSuffix("-turntable-1.mp4") && fm.fileExists(atPath: folder.appendingPathComponent($0).path) },
              "the turntable's card file is in the chat's files: \(tfiles)")
        check(script.systemPrompt.contains("View: ") && script.systemPrompt.contains("Camera: "), "the instructions carry the view and the camera")
        check(chat.transcript.turns.last?.text == "Shown.", "the reply ends with the agent's words")
        for name in ["render_still", "render_turntable"] {
            for t in toolTurns(chat, name) {
                if let r = t.text.range(of: "rendered in [0-9.]+ s", options: .regularExpression) { say("[perf] \(name): \(t.text[r])") }
            }
        }

        // 3c. Side views: make them, look, use the concept as the front, multi-view on, model, remove one, off.
        let versionsBefore = doc.project.versions.count
        await send("use side views")
        let pv = doc.project
        check(pv.view(.front)?.method == .concept && pv.view(.left)?.method == .qwen && pv.view(.back) == nil,
              "views: front is the concept, left is Qwen Edit, back removed (\(pv.views.map { "\($0.side.rawValue):\($0.method.rawValue)" }))")
        check(!pv.multiView, "multi-view is off again")
        check(pv.versions.count == versionsBefore + 1 && pv.versions.last?.pictureViews == ["front", "left", "back", "right"],
              "the new version was made from 4 views (\(pv.versions.last?.pictureViews ?? []))")
        check(kept("make_views") && kept("look"), "the views are kept as pictures on their tool cards")
        check(toolTurns(chat, "make_model").last?.text.contains("from the front, left, back and right views") == true,
              "make_model says it used the views")
        let stateAfter = toolTurns(chat, "object_state").last?.text ?? ""
        check(stateAfter.contains("Views: front (Concept)") || Object3DTools.stateText(doc).contains("Views: front (Concept)"),
              "the state text lists the views")
        check(script.systemPrompt.contains("make_views"), "the instructions mention make_views")
        check(chat.transcript.turns.last?.text == "Views done.", "the reply ends with the agent's words")

        // 4. A declined cost sheet.
        defaults.set(0.0, forKey: Objects3DModel.objectAskOverKey)
        await send("make it again", decline: true)
        check(doc.project.versions.count == versionsBefore + 1 && doc.pendingGate == nil && doc.job == nil, "declined: no new version, nothing running")
        check(toolTurns(chat, "make_model").last?.text.contains("declined") == true, "the agent hears the user declined")
        check(chat.transcript.turns.last?.text == "Declined.", "the reply ends with the agent's words")
        defaults.set(1.0, forKey: Objects3DModel.objectAskOverKey)

        // 5. Close and reopen: the chat comes back; it is not a Sessions chat.
        let turns = chat.transcript.turns.count
        model.objects3D.closeObject3D(doc.id)
        check(!model.helperChats.contains { $0.id == chatID } && model.chatsModel.chatStore.load(chatID) != nil, "closed: the chat is saved and let go")
        model.objects3D.openObject3D(doc.id)
        let again = model.objects.first { $0.id == doc.id }
        check(again?.chat?.id == chatID && again?.chat?.transcript.turns.count == turns && turns > 0
              && again?.chat?.transcript.object3D == doc.id, "reopened: the same chat with its \(turns) turns")
        model.chatsModel.reloadChats()
        let rows = model.chatSummaries.filter { $0.id == chatID }
        check(rows.allSatisfy(\.object3D), "the saved chat is marked as an object chat for the Sessions list (\(rows.count) row)")

        // 6. The workspace with the chat.
        try? await Task.sleep(for: .milliseconds(800))
        await object3DSnapshots(name: "object3d-agent")

        // 6b. A reply waiting on a tool keeps its model warm for about one cold start (at least 5 minutes), then lets
        // it go (the real run's mesh waited 13 minutes for a GPU with the H100 kept up).
        func waiting(since seconds: Double) -> ChatDocument {
            var t = ChatTranscript(title: "wait", serverID: key.serverID, modelID: key.modelID)
            t.append(ChatTurn(role: .user, text: "make it"))
            t.append(ChatTurn(role: .assistant, text: "", toolCalls: [ToolCall(id: "w", name: "make_model", arguments: "{}")]))
            var tool = ChatTurn(role: .tool, text: "", toolCallID: "w", date: Date().addingTimeInterval(-seconds))
            tool.toolStatus = "running"
            t.append(tool)
            return ChatDocument(transcript: t)
        }
        check(model.chatsModel.keepWarmToolCap(nil) == ChatsModel.keepWarmToolMinimum && ChatsModel.keepWarmToolMinimum == 300,
              "a tool wait keeps the model warm for at least 5 minutes")
        check(!model.chatsModel.inLongToolWait(waiting(since: 60)) && model.chatsModel.inLongToolWait(waiting(since: 15 * 60)),
              "a 1-minute tool wait keeps the model warm; a 15-minute one lets it go")
        check(!model.chatsModel.inLongToolWait(chat), "a finished reply isn't a tool wait")

        // 7. Delete: the chat goes with it.
        model.objects3D.deleteObject3D(doc.id)
        check(model.chatsModel.chatStore.load(chatID) == nil && !model.helperChats.contains { $0.id == chatID }, "deleted: its chat file is gone")

        say(ok ? "all ok" : "FAILED")
        return ok
    }
}

/// A model that answers each of the test's messages with a fixed list of tool calls, then a final text. It keys on the
/// last user message it knows and counts the tool results since it, like `ScriptedPromptChat`.
final class ScriptedObjectChat: ChatStreaming, @unchecked Sendable {
    private let lock = NSLock()
    private var _system = ""
    /// The last request's system prompt.
    var systemPrompt: String { lock.withLock { _system } }

    func stream(_ request: ChatRequest) -> AsyncThrowingStream<ChatEvent, Error> {
        let msgs = request.messages
        lock.withLock { _system = msgs.first { $0.role == .system }?.text ?? "" }
        let scripts: [(String, [(String, [String: Any])], String)] = [
            ("a wooden treasure chest", [
                ("object_state", [:]),
                ("set_brief", ["brief": "a wooden treasure chest with iron bands, game prop"]),
                ("draw_concepts", ["prompt": "One whole wooden treasure chest with iron bands in the style of <Picture 1>, centred, three-quarter view from slightly above, plain white background, soft even light, no shadow",
                                   "count": 2, "references": [1]]),
                ("choose_concept", ["concept": 1]),
                ("make_model", ["faces": 20000]),
                ("judge_model", [:]),
                ("adjust", ["height_cm": 60, "pivot": "bottom"]),
                ("export_glb", [:]),
            ], "Done."),
            ("fix the pin", [
                ("look_at_pin", ["pin": 1]),
                ("change_concept", ["prompt": "<Picture 1> with a clean, sturdy lid hinge, otherwise the same, white background"]),
                ("retexture", [:]),
                ("resolve_pin", ["pin": 1, "note": "new texture"]),
            ], "Fixed."),
            ("show it off", [
                ("set_view", ["environment": "sunset", "lights": "dramatic", "bloom": true, "vignette": true]),
                ("set_camera", ["azimuth": 0, "elevation": 30, "zoom": 1.2]),
                ("render_still", ["size": "1024"]),
                ("render_still", ["size": "512", "format": "exr"]),
                ("set_view", ["mode": "uv_checker"]),
                ("render_still", ["size": "512", "aspect": "16:9", "background": "white", "azimuth": 90]),
                ("set_view", ["mode": "textured", "bloom": false, "vignette": false]),
                ("render_turntable", ["size": "512", "seconds": 1]),
            ], "Shown."),
            ("use side views", [
                ("make_views", [:]),
                ("look", ["what": "views"]),
                ("use_as_view", ["side": "front", "concept": 1]),
                ("set_multi_view", ["on": true]),
                ("make_model", [:]),
                ("remove_view", ["side": "back"]),
                ("set_multi_view", ["on": false]),
            ], "Views done."),
            ("make it again", [
                ("make_model", [:]),
            ], "Declined."),
        ]
        let lastUser = msgs.lastIndex { m in m.role == .user && scripts.contains { m.text.contains($0.0) } }
        let script = lastUser.flatMap { i in scripts.first { msgs[i].text.contains($0.0) } }
        let done = lastUser.map { i in msgs[(i + 1)...].filter { $0.role == .tool }.count } ?? 0
        return AsyncThrowingStream { c in
            if let script, done < script.1.count {
                let (name, args) = script.1[done]
                let json = String(data: (try? JSONSerialization.data(withJSONObject: args)) ?? Data(), encoding: .utf8) ?? "{}"
                c.yield(.toolCall(index: 0, id: "o\(msgs.count)", name: name, arguments: json))
            } else {
                c.yield(.content(script?.2 ?? "OK."))
            }
            c.finish()
        }
    }
}
