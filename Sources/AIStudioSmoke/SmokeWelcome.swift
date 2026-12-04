import AIStudioAppCore
import AIStudioLibrary
import AppKit
import Foundation
import GraphRuntime
import LLMClient
import MGDesign
import MLXDiffusionCore
import MovieCore
import NodesStandard
import StudioAgent
import NodesRemote

extension SmokeTest {
    /// `--smoke-welcome <url>`: the welcome page. When it shows (launch with nothing open, closing the last chat, movie
    /// or workflow), its start buttons, recents and their pictures, opening a recent, and the idea box handing the
    /// words to the Studio Agent (on the fake GPU server's LLM).
    static func runWelcome(_ model: AppModel, url: String) async -> Bool {
        func say(_ s: String) { print("[smoke-welcome] \(s)"); fflush(stdout) }
        var ok = true
        func check(_ cond: Bool, _ what: String) {
            say((cond ? "ok   " : "FAIL ") + what)
            if !cond { ok = false }
        }
        func settle() async { try? await Task.sleep(for: .milliseconds(500)) }
        func onScreen(_ anchor: String) -> Bool { MGTestAnchors.frame(anchor) != nil }

        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appendingPathComponent("smoke-welcome-\(UUID().uuidString)")
        try? fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        let savedHistory = model.history
        model.history = []
        var cleanup: [() -> Void] = [{ try? fm.removeItem(at: scratch) }, { model.history = savedHistory }]
        defer { for c in cleanup.reversed() { c() } }

        /// A small PNG, with a graph in its metadata when `graph` is given.
        func picture(_ url: URL, graph: Graph? = nil) {
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let ctx = CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.setFillColor(CGColor(red: 0.9, green: 0.4, blue: 0.1, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
            var text: [String: String] = [:]
            if let graph, let d = try? JSONEncoder().encode(graph) { text[StandardNodes.graphMetadataKey] = String(decoding: d, as: UTF8.self) }
            try? ImageArray.savePNG(ctx.makeImage()!, to: url, text: text)
        }

        // 1. Launch: a fresh session (one blank workflow) shows the welcome page; an edited workflow counts as open.
        check(model.tabs.count == 1 && model.active.isBlank && model.isSessionEmpty(), "a fresh session is empty: one blank workflow")
        model.showWelcomeIfNothingOpen()
        await settle()
        check(model.frontItem == .welcome && !model.workflowInFront && model.title(of: .welcome) == "Welcome",
              "at launch with nothing open, the welcome page is in front")
        check(onScreen("welcome-page") && onScreen("welcome-ask") && onScreen("welcome-start:workflow"),
              "the page shows its idea box and start buttons")
        model.studioAgent.model = model  // set when its panel opens
        check(model.studioAgent.containerTarget(.none) == "welcome-page" && model.studioAgent.currentPlace() == .none,
              "the Studio Agent sees the welcome page in front")
        model.activate(model.active.id)
        let blank = model.active
        let clean = blank.graph
        blank.graph.nodes.append(GraphNode(id: "smoke-welcome-note", type: "Note", inputs: [:]))
        check(!model.isSessionEmpty(), "an edited workflow counts as open (no welcome page)")
        blank.graph = clean
        model.showWelcomeIfNothingOpen()
        check(model.frontItem == .welcome, "back to blank: the welcome page again")

        var r = await model.loadWelcomeRecents()
        check(r.chats.isEmpty && r.movies.isEmpty && r.workflows.isEmpty, "a new library has no recents")

        // 2. Start buttons, and closing the only thing open lands back on the page.
        let chat = model.newPromptChat()
        check(model.activeChatID == chat.id && !model.welcomeInFront, "New Prompt Chat opens it in front of the page")
        chat.transcript.title = "Smoke welcome chat"
        chat.transcript.append(ChatTurn(role: .user, text: "a red fox"))
        var draftTurn = ChatTurn(role: .tool, text: "Try 1", toolCallID: "smoke-draft")
        draftTurn.images = ["draft-1.png"]
        chat.transcript.append(draftTurn)
        picture(model.chatsModel.chatStore.filesFolder(chat.id).appendingPathComponent("draft-1.png"))
        cleanup.append { model.chatsModel.chatStore.delete(chat.id, useTrash: false); model.chatsModel.reloadChats() }
        model.chatsModel.closeChat(chat.id)
        check(model.frontItem == .welcome, "closing the only chat shows the welcome page")

        let movie = model.moviesModel.newMovie()
        check(model.frontItem == .movie(movie.id), "New Movie opens it in front of the page")
        picture(model.movieStore.folder(movie.id).appendingPathComponent("keyframes/shot-1.png"))
        var shot = Shot(scene: "s1")
        shot.keyframes = [Take(file: "keyframes/shot-1.png", date: Date().addingTimeInterval(-30))]
        movie.movie.shots = [shot]
        cleanup.append { model.moviesModel.deleteMovie(movie.id) }
        model.moviesModel.closeMovie(movie.id)
        check(model.frontItem == .welcome, "closing the only movie shows the welcome page")

        // 3. Recents: a saved workflow with outputs, a workflow that only ran, the chat and the movie, with pictures.
        let flowGraph = Graph(nodes: [GraphNode(id: "n", type: "Note", inputs: ["text": .value(.string("smoke flow"))])])
        let runGraph = Graph(nodes: [GraphNode(id: "r", type: "Note", inputs: ["text": .value(.string("smoke run"))])])
        let flowFile = try? WorkflowStore(root: model.library.workflows, useTrash: false).create(flowGraph, name: "Smoke Flow")
        model.reloadWorkflows()
        let flowOut = scratch.appendingPathComponent("Smoke Flow/1.png"), runOut = scratch.appendingPathComponent("Smoke Run/2.png")
        picture(flowOut)
        picture(runOut, graph: runGraph)
        model.history = [HistoryItem(url: runOut, date: Date(), kind: .image, workflow: "Smoke Run"),
                         HistoryItem(url: flowOut, date: Date().addingTimeInterval(-60), kind: .image, workflow: "Smoke Flow")]
        r = await model.loadWelcomeRecents()
        let c = r.chats.first, m = r.movies.first
        check(r.chats.count == 1 && c?.title == "Smoke welcome chat" && c?.kind == "Prompt chat"
              && c?.picture?.lastPathComponent == "draft-1.png", "the chat is recent, with its newest draft as its picture")
        check(r.movies.count == 1 && m?.id == "movie:\(movie.id)" && m?.picture?.lastPathComponent == "shot-1.png",
              "the movie is recent, with a keyframe as its picture")
        check(r.workflows.map(\.title) == ["Smoke Run", "Smoke Flow"], "workflows newest first: \(r.workflows.map(\.title))")
        let run = r.workflows.first { $0.title == "Smoke Run" }, flow = r.workflows.first { $0.title == "Smoke Flow" }
        check(run?.open == .workflowOutput(runOut, name: "Smoke Run") && run?.kind == "Last run",
              "a workflow that only ran opens from its newest output")
        check(flow?.open == flowFile.map { .workflowFile($0) } && flow?.picture == flowOut,
              "a saved workflow opens its file, with its last result as its picture")
        await settle()
        check(onScreen("welcome-recent:chat:\(chat.id)") && onScreen("welcome-recent:movie:\(movie.id)")
              && onScreen("welcome-recent:workflow:Smoke Run"), "the recents are on the page")

        // 3b. Recent generations: workflow outputs, the chat's draft and the movie's keyframe, newest first, in the
        // viewer with ← → and "Go to Source".
        let made = r.made.map(\.generation.url.lastPathComponent)
        check(Set(made) == ["1.png", "2.png", "draft-1.png", "shot-1.png"] && made.first == "2.png" && made.last == "1.png",
              "recent generations: every output, draft and take, newest first: \(made)")
        let draft = r.made.firstIndex { $0.generation.url.lastPathComponent == "draft-1.png" }
        check(draft.map { r.made[$0].open } == .chat(chat.id)
              && r.made.first { $0.generation.url == runOut }?.open == .workflowOutput(runOut, name: "Smoke Run")
              && r.made.first { $0.generation.url == flowOut }?.open == flowFile.map { .workflowFile($0) }
              && r.made.first { $0.generation.url.lastPathComponent == "shot-1.png" }?.open == .movie(movie.id),
              "each generation goes to its chat, workflow (saved file or run) or movie")
        check(r.made.first { $0.generation.url.lastPathComponent == "shot-1.png" }?.generation.title == "Untitled Movie · Shot 1 keyframe",
              "a movie take is named after the movie and the take: \(r.made.map(\.generation.title))")
        check(onScreen("welcome-made:draft-1.png") && onScreen("welcome-made:shot-1.png"), "the strip is on the page")
        if let draft {
            model.openWelcomeMade(r.made, at: draft)
            await settle()
            check(model.chatViewer?.urls.count == r.made.count && model.chatViewer?.source == .chat(chat.id)
                  && onScreen("viewer-go-to-source"), "a click opens the viewer over the strip, with Go to Source")
            if var item = model.chatViewer {
                item.index = min(draft + 1, item.urls.count - 1)
                model.chatViewer = item
                check(model.chatViewer?.source == r.made[item.index].open, "→ steps to the next one and its source")
                item.index = draft
                model.chatViewer = item
            }
            if let source = model.chatViewer?.source {
                model.chatViewer = nil  // what the button does
                model.openRecent(source)
            }
            check(model.chatViewer == nil && model.activeChatID == chat.id, "Go to Source opens the chat it was made in")
            model.chatsModel.closeChat(chat.id)
        }

        // 4. Opening recents, and closing each lands back on the page.
        if let c { model.openRecent(c.open) }
        check(model.activeChatID == chat.id, "a recent chat opens in front")
        model.chatsModel.closeChat(chat.id)
        if let m { model.openRecent(m.open) }
        check(model.activeMovieID == movie.id, "a recent movie opens in front")
        model.moviesModel.closeMovie(movie.id)
        check(model.frontItem == .welcome, "…and closing it shows the page again")
        if let run { model.openRecent(run.open) }
        check(model.workflowInFront && model.active.name == "Smoke Run" && model.active.graph.nodes.map(\.id) == ["r"],
              "a run-only workflow opens its graph from the output, named after it")
        let runTab = model.active.id, tabCount = model.tabs.count
        model.show(.welcome)
        if let run { model.openRecent(run.open) }
        check(model.active.id == runTab && model.tabs.count == tabCount, "opening it again goes to its open tab (no copy)")
        model.closeTab(model.active.id)
        check(model.frontItem == .welcome && model.tabs.count == 1, "closing that workflow shows the page (the blank one stays behind)")
        if let flow { model.openRecent(flow.open) }
        check(model.workflowInFront && model.active.fileURL?.standardizedFileURL == flowFile?.standardizedFileURL,
              "a saved workflow opens its file")
        model.closeTab(model.active.id)
        check(model.frontItem == .welcome, "closing it shows the page again")

        // 5. Blank workflow, Window › Welcome (⌘0), ⌃Tab and ⇧⌘].
        let count = model.tabs.count
        model.showBlankWorkflow()
        check(model.workflowInFront && model.tabs.count == count && model.active.isBlank,
              "Workflow › Blank uses the blank workflow behind the page")
        model.show(.welcome)
        check(model.frontItem == .welcome && !model.workflowInFront, "Window › Welcome brings the page back over a workflow")
        model.switchToPrevious()
        check(model.workflowInFront, "⌃Tab goes back to the workflow")
        model.switchToPrevious()
        check(model.frontItem == .welcome, "…and ⌃Tab again to the page")
        model.selectOpenItem(offset: 1)
        check(model.workflowInFront, "⇧⌘] from the page goes to the first open item")
        let other = model.newTab()
        model.closeTab(other.id)
        check(model.frontItem == .welcome && model.tabs.count == count,
              "closing a new workflow when only the blank one is left shows the page")

        // 6. The idea box: the Studio Agent opens with the words and starts on them.
        let conn = ServerConnection(name: "Smoke GPU", kind: .gpu, baseURL: url)
        model.connections.save(conn, token: "smoke")
        await model.connections.test(conn.id)
        guard case .gpuOnline? = model.connections.status[conn.id] else { say("server not reachable"); return false }

        // 5b. The viewer's Upscale to 4K (SeedVR2 on the fake GPU server: a plain resize): a picture and a clip.
        let savedOutputs = model.outputDirectory
        model.outputDirectory = scratch.appendingPathComponent("outputs").path
        cleanup.append { model.outputDirectory = savedOutputs }
        let upPNG = scratch.appendingPathComponent("up-small.png"), upMP4 = scratch.appendingPathComponent("up-small.mp4")
        do {
            let ctx = CGContext(data: nil, width: 512, height: 288, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: 512, height: 288))
            try ImageArray.savePNG(ctx.makeImage()!, to: upPNG)
            try await MediaIO.writeVideo(MediaOps.testPattern(width: 320, height: 180, frames: 24, fps: 12), to: upMP4)
        } catch { check(false, "upscale: test files written: \(error)") }
        func pixelSize(_ url: URL) -> (Int, Int)? {
            if url.pathExtension == "png" {
                guard let s = CGImageSourceCreateWithURL(url as CFURL, nil),
                      let p = CGImageSourceCopyPropertiesAtIndex(s, 0, nil) as? [CFString: Any] else { return nil }
                return ((p[kCGImagePropertyPixelWidth] as? Int) ?? 0, (p[kCGImagePropertyPixelHeight] as? Int) ?? 0)
            }
            return AppModel.upscaleInfo(url).map { ($0.width, $0.height) }
        }
        for (url, label, expect) in [(upPNG, "picture", "up-small-4k.png"), (upMP4, "clip", "up-small-4k.mp4")] {
            check(model.canUpscale(url), "upscale: a 4K upscale would make the \(label) bigger")
            let estimate = await model.upscaleEstimate(url, fast: true)
            check(estimate.lines.count == 1 && !estimate.lines[0].label.isEmpty && estimate.lines[0].usd >= 0
                  && estimate.lines[0].label.contains("Upscale to 4K · Fast (SeedVR2 3B)"),
                  "upscale: the \(label)'s estimate is one line: \(estimate.lines.map(\.label)) $\(estimate.lines.first?.usd ?? -1)")
            model.pendingCostGate = nil
            model.upscale(url, fast: true, source: nil)
            for _ in 0..<100 where model.pendingCostGate == nil { try? await Task.sleep(for: .milliseconds(100)) }
            check(model.pendingCostGate != nil, "upscale: the \(label) asks with a cost sheet first")
            let gate = model.pendingCostGate
            model.pendingCostGate = nil  // what Run does: close the sheet, then run
            gate?.run()
            for _ in 0..<1200 where model.upscaling[url] != nil { try? await Task.sleep(for: .milliseconds(100)) }
            let result = URL(fileURLWithPath: model.outputDirectory).appendingPathComponent("upscaled/\(expect)")
            check(fm.fileExists(atPath: result.path), "upscale: the \(label) is saved to outputs/upscaled/\(expect) (\(model.lastError ?? "no error"))")
            let size = pixelSize(result)
            check(size?.0 == 3840 && size?.1 == 2160, "upscale: the \(label) result is 3840×2160: \(String(describing: size))")
            check(model.chatViewer?.urls == [result] && model.upscaling[url] == nil, "upscale: the viewer shows the result")
            model.chatViewer = nil
        }
        model.upscaling = [:]

        await model.llm.refresh(conn.id)
        var mid = model.llm.listings[conn.id]?.models.first { $0.repo == "fake/tiny" || $0.id == "fake/tiny" }?.id
        if mid == nil, let client = model.llm.client(conn.id),
           let st = try? await client.install(LLMInstallRequest(url: "fake/tiny")) {
            mid = st.id
            for _ in 0..<150 {
                await model.llm.refresh(conn.id)
                if model.llm.listings[conn.id]?.models.contains(where: { $0.id == mid && $0.installed == true }) == true { break }
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
        guard let mid else { say("no language model on the fake server"); return false }
        let savedChatModel = model.chatsModel.lastChatModel
        cleanup.append { model.chatsModel.lastChatModel = savedChatModel }
        model.chatsModel.lastChatModel = LLMKey(serverID: conn.id, modelID: mid)
        model.showWelcome()
        await settle()
        let idea = "Make a picture of a red fox in the snow"
        model.askStudioAgent(idea)
        try? await Task.sleep(for: .milliseconds(300))
        let studioChat = model.studioAgent.chat
        check(model.studioAgent.panel.isVisible && studioChat?.transcript.turns.contains { $0.role == .user && $0.text == idea } == true,
              "the idea box opens the Studio Agent and sends the idea")
        if let studioChat {
            model.chatsModel.stopReply(studioChat)
            cleanup.append { model.chatsModel.chatStore.delete(studioChat.id, useTrash: false) }
        }
        model.closeStudioAgent()
        say(ok ? "PASS" : "FAILED")
        return ok
    }
}
