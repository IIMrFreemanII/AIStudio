import AIStudioAppCore
import AIStudioLibrary
import Agent
import AppKit
import Foundation
import LLMClient
import MGDesign
import NodesRemote
import Objects3D
import StudioAgent
import ChatKit
import Object3DChats

extension SmokeTest {
    /// `--smoke-object3d-reach <gpu server url>`: where 3D objects reach beyond their workspace, against the local fake GPU
    /// server (fake Hunyuan3D, the real CPU mesh tools): the Studio agent's object tools, 3D cards in chats, the full-window
    /// viewer's Make 3D / Open as 3D Object buttons, and the welcome page's recent generations.
    static func runObject3DReach(_ model: AppModel, url: String) async -> Bool {
        func say(_ s: String) { print("[smoke-object3d-reach] \(s)"); fflush(stdout) }
        var ok = true
        func check(_ cond: Bool, _ what: String) {
            say((cond ? "ok   " : "FAIL ") + what)
            if !cond { ok = false }
        }
        func onScreen(_ anchor: String) -> Bool { MGTestAnchors.frame(anchor) != nil }
        func settle(_ ms: Int = 600) async { try? await Task.sleep(for: .milliseconds(ms)) }
        func waitFor(_ anchor: String, seconds: Int = 6) async -> Bool {
            for _ in 0..<(seconds * 10) {
                if onScreen(anchor) { return true }
                try? await Task.sleep(for: .milliseconds(100))
            }
            return onScreen(anchor)
        }
        func waitForJob(_ doc: Object3DDocument, seconds: Int = 60) async {
            try? await Task.sleep(for: .milliseconds(200))
            for _ in 0..<(seconds * 10) where doc.job != nil { try? await Task.sleep(for: .milliseconds(100)) }
        }

        let conn = ServerConnection(name: "Smoke GPU", kind: .gpu, baseURL: url)
        model.connections.save(conn, token: "smoke")
        await model.connections.test(conn.id)
        guard case .gpuOnline? = model.connections.status[conn.id] else { say("server not reachable"); return false }
        try? FileManager.default.removeItem(at: model.gpuTimingsURL)
        let defaults = UserDefaults.standard
        let savedAsk = defaults.object(forKey: Objects3DModel.objectAskOverKey)
        defaults.set(1.0, forKey: Objects3DModel.objectAskOverKey)
        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appendingPathComponent("smoke-object3d-reach-\(UUID().uuidString)")
        try? fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        var objectIDs: [UUID] = []
        var chatIDs: [UUID] = []
        defer {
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
                NSColor(calibratedRed: 0.8, green: 0.6, blue: 0.2, alpha: 1).setFill()
                NSRect(x: 0, y: 0, width: 64, height: 64).fill()
                NSGraphicsContext.restoreGraphicsState()
                try? rep.representation(using: .png, properties: [:])?.write(to: u)
            }
            return u
        }

        // The Studio agent's tools, called as the model would.
        model.openStudioAgent()
        await settle(800)
        model.studioAgent.pace = .fast
        let session = StudioSession(app: model, vision: true)
        let chat = model.chatsModel.newChat()
        chatIDs.append(chat.id)
        let objectTools = StudioObjectTools(app: model, chat: chat)
        let tools = Dictionary(uniqueKeysWithValues: objectTools.tools(session).map { ($0.name, $0) })
        let ctx = ToolContext(root: model.library.root)
        var n = 0
        func run(_ name: String, _ args: [String: Any] = [:]) async throws -> ToolOutput {
            n += 1
            ctx.callID = "reach_\(n)"
            guard let tool = tools[name] else { throw ToolError("no tool \(name)") }
            let json = String(data: (try? JSONSerialization.data(withJSONObject: args)) ?? Data("{}".utf8), encoding: .utf8) ?? "{}"
            return try await tool.run(try ToolArgs(json: json), ctx)
        }

        // 1. object_create.
        let pic = png("lamp.png")
        let before = model.objects.count, savedBefore = model.objectStore.list().count
        var lampID: UUID?
        do {
            let out = try await run("object_create", ["name": "Smoke Lamp", "brief": "a brass desk lamp, game prop", "picture": pic.path])
            check(out.text.contains("Smoke Lamp"), "object_create answers with the object")
        } catch { check(false, "object_create ran: \(error.localizedDescription)") }
        let lamp = model.objects.first { $0.project.name == "Smoke Lamp" }
        lampID = lamp?.id
        if let lampID { objectIDs.append(lampID) }
        check(lamp != nil && model.frontItem == .object3d(lamp!.id), "Smoke Lamp is in front")
        check(lamp?.project.concept != nil && lamp?.project.chosenConcept != nil, "its concept is chosen")
        check(lamp?.project.brief == "a brass desk lamp, game prop", "its brief is set: \(lamp?.project.brief ?? "none")")
        check(lamp?.chat?.transcript.title == "Smoke Lamp · Agent", "its agent chat is titled: \(lamp?.chat?.transcript.title ?? "none")")
        let countAfter = model.objects.count, savedAfter = model.objectStore.list().count
        do {
            _ = try await run("object_create", ["name": "Ghost", "picture": scratch.appendingPathComponent("missing.png").path])
            check(false, "object_create with a missing file throws")
        } catch {
            check(true, "object_create with a missing file throws: \(error.localizedDescription)")
        }
        check(model.objects.count == countAfter && model.objectStore.list().count == savedAfter && countAfter == before + 1
              && !model.objects.contains { $0.project.name == "Ghost" } && savedAfter >= savedBefore,
              "…and creates nothing (\(model.objects.count) open)")

        // 2. Proxies.
        guard let lampID, let lamp else { return false }
        do {
            let out = try await run("object_state")
            check(out.text.contains("Smoke Lamp"), "object_state names the object")
        } catch { check(false, "object_state ran: \(error.localizedDescription)") }
        var made: ToolOutput?
        do {
            made = try await run("object_make_model")
            await waitForJob(lamp)
        } catch { check(false, "object_make_model ran: \(error.localizedDescription)") }
        let v1 = lamp.project.version(1)
        check(v1 != nil && lamp.project.versions.count == 1, "object_make_model made v1 (\(lamp.project.versions.count) version(s)): \(made?.text.prefix(80) ?? "")")
        let names = made?.attachments.map(\.lastPathComponent) ?? []
        let re = try! NSRegularExpression(pattern: "^[0-9a-f]{8}-v1\\.(glb|usdz)$")
        check(names.count == 2 && names.allSatisfy { re.firstMatch(in: $0, range: NSRange($0.startIndex..., in: $0)) != nil }
              && Set(names.map { ($0 as NSString).pathExtension }) == ["glb", "usdz"], "the result has 2 attachments, <8 hex>-v1.glb/.usdz: \(names)")
        check(made?.attachments.allSatisfy { fm.fileExists(atPath: $0.path) } == true && !(made?.attachments.isEmpty ?? true),
              "the attachment files exist")
        do {
            _ = try await run("object_set_view", ["environment": "warehouse"])
            check(lamp.lighting.environment == .warehouse, "object_set_view set the environment to warehouse")
        } catch { check(false, "object_set_view ran: \(error.localizedDescription)") }
        do {
            let out = try await run("object_render_still", ["size": "512"])
            let file = lamp.folder.appendingPathComponent("renders").appendingPathComponent("Smoke Lamp v1 still 1.png")
            check(out.images.count == 1 && fm.fileExists(atPath: file.path), "object_render_still returned a picture and wrote \(file.lastPathComponent): \(out.text.prefix(120))")
        } catch { check(false, "object_render_still ran: \(error.localizedDescription)") }
        do {
            let out = try await run("object_remesh", ["quads": 1000])
            await waitForJob(lamp)
            let vq = lamp.project.versions.last
            check(lamp.project.versions.count == 2 && vq?.quads != nil && out.text.contains("quads"),
                  "object_remesh made a quad version: \(out.text.prefix(120))")
        } catch { check(false, "object_remesh ran: \(error.localizedDescription)") }
        check(Object3DTools.guide("object_").contains("object_render_still"), "the guide names object_render_still")
        let listing = (try? session.list("objects")) ?? ""
        check(listing.contains("“Smoke Lamp”") && listing.contains("(in front)"), "studio_list objects: \(listing.replacingOccurrences(of: "\n", with: " | "))")
        check(((try? session.state()) ?? "").contains("The 3D object:"), "studio_state carries The 3D object:")

        // 3. Front switching.
        let crate = model.objects3D.newObject3D(name: "Smoke Crate", brief: nil)
        objectIDs.append(crate.id)
        check(model.frontItem == .object3d(crate.id), "Smoke Crate is in front")
        do {
            let out = try await session.open(try ToolArgs(json: #"{"what":"object","name":"Smoke Lamp"}"#), "reach_open")
            check(out.contains("Smoke Lamp"), "studio_open object answers: \(out.prefix(50))")
        } catch { check(false, "studio_open object ran: \(error.localizedDescription)") }
        check(model.frontItem == .object3d(lampID), "studio_open brought Smoke Lamp back to the front")
        model.showWelcome()
        await settle()
        do {
            _ = try await run("object_state")
            check(false, "object_state with no object in front throws")
        } catch {
            check("\(error.localizedDescription)".contains("object_create"), "object_state with no object in front says to use object_create: \(error.localizedDescription)")
        }

        // 4. A 3D card in a chat.
        let plain = model.chatsModel.newChat()
        chatIDs.append(plain.id)
        let saved = made.map { model.chatsModel.saveToolImages($0, doc: plain) } ?? (images: [], files: [])
        let glb = saved.files.first { $0.hasSuffix(".glb") }
        check(saved.files.count == 2 && glb != nil && saved.files.contains { $0.hasSuffix(".usdz") }, "saveToolImages keeps the GLB and USDZ: \(saved.files)")
        check(ToolCard.modelFiles(saved.files) == (glb.map { [$0] } ?? ["?"]), "modelFiles is just the GLB")
        check(glb.map(ToolCard.model3DTitle) == "3D model · v1", "model3DTitle: \(glb.map(ToolCard.model3DTitle) ?? "none")")
        let call = ToolCall(id: "reach-call", name: "object_make_model", arguments: "{}")
        var asked = ChatTurn(role: .user, text: "make it")
        asked.date = Date()
        var callTurn = ChatTurn(role: .assistant, text: "", toolCalls: [call])
        callTurn.parent = asked.id
        var result = ChatTurn(role: .tool, text: made?.text ?? "ok", toolCallID: call.id)
        result.parent = callTurn.id
        result.toolTitle = "Made the 3D model"
        result.toolStatus = "done"
        result.toolFiles = saved.files
        for t in [asked, callTurn, result] { plain.transcript.append(t) }
        plain.toolOpen[call.id] = true
        plain.openRuns.insert("run:\(callTurn.id.uuidString)")  // the run folds into "Worked …": open it, as a click does
        model.chatsModel.openChat(plain.id)
        await settle(800)
        let cardName = glb ?? ""
        let card = await waitFor("tool-model3d:\(cardName)") || onScreen("model3d-card:\(cardName)")
        check(model.frontItem == .chat(plain.id) && card, "the chat shows the 3D card for \(cardName)")
        await object3DSnapshots(name: "reach-chat")

        // 5. Viewer: Make 3D on a picture.
        let picture = png("picture.png")
        model.chatViewer = ChatViewerItem(urls: [picture], index: 0, titles: ["Smoke Picture"])
        await settle(800)
        check(onScreen("viewer-make-3d") && !onScreen("viewer-open-3d-object"), "a picture's viewer has Make 3D, not Open as 3D Object")
        await object3DSnapshots(name: "reach-viewer")
        model.chatViewer = nil
        let fromPicture = model.objects3D.makeObject3D(fromPicture: picture, title: "Smoke Picture")
        objectIDs.append(fromPicture.id)
        await settle()
        check(model.frontItem == .object3d(fromPicture.id) && fromPicture.project.name == "Smoke Picture"
              && fromPicture.project.chosenConcept != nil, "Make 3D: “Smoke Picture” is in front with its concept chosen")
        await waitForJob(fromPicture)
        check(fromPicture.project.version(1) != nil && fromPicture.error == nil, "…and its job made v1 (\(fromPicture.error ?? "no error"))")

        // 6. Viewer: Open as 3D Object on a GLB.
        let attachGLB = made?.attachments.first { $0.pathExtension == "glb" }
        guard let attachGLB else { check(false, "an attachment GLB to open"); return false }
        model.chatViewer = ChatViewerItem(urls: [attachGLB], index: 0, titles: ["Smoke Model"])
        await settle(800)
        check(onScreen("viewer-open-3d-object") && !onScreen("viewer-make-3d"), "a GLB's viewer has Open as 3D Object, not Make 3D")
        model.chatViewer = ChatViewerItem(urls: [attachGLB], index: 0, titles: ["Smoke Model"], sources: [.object3d(lampID)])
        await settle(800)
        check(!onScreen("viewer-open-3d-object") && onScreen("viewer-go-to-source"), "a GLB made by an object has Go to Source, not Open as 3D Object")
        model.chatViewer = nil
        let imported = model.objects3D.openModelAsObject3D(attachGLB, title: "Smoke Import")
        objectIDs.append(imported.id)
        await waitForJob(imported)
        check(imported.project.name == "Smoke Import" && imported.project.version(1)?.origin == .imported && imported.error == nil
              && model.frontItem == .object3d(imported.id),
              "Open as 3D Object: “Smoke Import” has v1 imported (\(imported.error ?? "no error"))")

        // 7. Welcome.
        let recents = await model.loadWelcomeRecents()
        let lampGLB = v1.map { model.objectStore.url(lampID, relative: $0.glb) }
        let hit = recents.made.first { $0.generation.url.path == lampGLB?.path }
        check(hit?.open == .object3d(lampID) && hit?.generation.isModel3D == true, "Smoke Lamp's v1 GLB is among the recent generations")
        check(!recents.made.contains { $0.generation.title.hasPrefix("Smoke Import") }, "nothing from Smoke Import (imported) is there")
        model.showWelcome()
        await settle(800)
        let anchor = "welcome-made:\(lampGLB?.lastPathComponent ?? "model.glb")"
        check(await waitFor(anchor), "the welcome page shows the tile (\(anchor))")
        await object3DSnapshots(name: "reach-welcome")

        // 8. Cleanup.
        for id in objectIDs { model.objects3D.closeObject3D(id); model.objects3D.deleteObject3D(id) }
        for id in chatIDs { model.chatsModel.closeChat(id); model.chatsModel.deleteChat(id) }
        check(!model.objects.contains { objectIDs.contains($0.id) } && !model.chats.contains { chatIDs.contains($0.id) },
              "the objects and chats are deleted")

        say(ok ? "all ok" : "FAILED")
        return ok
    }
}
