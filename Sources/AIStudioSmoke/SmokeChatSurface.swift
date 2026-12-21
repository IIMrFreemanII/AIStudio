import AIStudioAppCore
import AIStudioLibrary
import AppKit
import ChatKit
import Foundation
import LLMClient
import MetalGraphicsAutomation
import MGChat
import MGDesign
import MGSurfaces

extension SmokeTest {
    /// `--smoke-metalgraphics`' chat checks (docs/metalgraphics-migration-plan.md, phase 5.4), with no server: a chat of
    /// its own drawn by the window's tree, its rows, anchors and every `chat.*` command but a real
    /// send (which `--smoke-chat` checks on the fake GPU server). The chat is deleted at the end.
    static func checkChatSurface(
        _ model: AppModel, check: (Bool, String) -> Void,
        run: (String, AutomationValue) async -> AutomationValue?
    ) async {
        guard ChatBridge.current != nil else { return check(false, "the window has a chat bridge") }
        let front = model.activeChatID
        var made: [UUID] = []
        defer {
            for id in made { model.chatsModel.deleteChat(id) }
            ChatBridge.current?.places()
            model.activeChatID = front
        }
        func refuses(_ name: String, _ arguments: AutomationValue, _ code: String) async -> Bool {
            do { _ = try await AIStudioAutomation.commands[name]!(arguments); return false } catch {
                return (error as? AutomationError)?.code == code
            }
        }

        let before = Set(model.chatsModel.chats.map(\.id))
        guard let opened = await run("chat.new", ["kind": "chat"]),
              let id = model.chatsModel.chats.map(\.id).first(where: { !before.contains($0) }), let doc = model.chatsModel.chats.first(where: { $0.id == id }) else {
            return check(false, "chat.new starts a chat")
        }
        made.append(id)
        check(opened["front"].bool == true && opened["empty"].bool == true, "the new chat is in front, drawn by the tree, empty")
        check(MainWindowStore.shared.model.chatInFront, "the window's tree draws the Centre's chat (not its native view)")

        // A conversation as a run leaves it: a question, a reply with a tool call and its result, a second question.
        var question = ChatTurn(role: .user, text: "Smoke question: what is in the notes?")
        question.date = Date().addingTimeInterval(-60)
        doc.transcript.append(question)
        var reply = ChatTurn(role: .assistant, text: "Smoke answer: **the notes** list three steps.\n\n```bash\necho smoke\n```")
        reply.toolCalls = [ToolCall(id: "smoke-call", name: "read_file", arguments: #"{"path": "Notes.md"}"#)]
        reply.model = "smoke-model"
        reply.stats = RequestStats(seconds: 1.2, completionTokens: 12)
        doc.transcript.append(reply)
        var result = ChatTurn(role: .tool, text: "line one\nline two")
        result.toolCallID = "smoke-call"
        result.toolTitle = "Read Notes.md"
        result.toolStatus = "done"
        doc.transcript.append(result)
        try? await Task.sleep(for: .milliseconds(200))
        guard let r = await run("chat.inspect", .object([:])) else { return }
        let rows = r["rows"].array ?? []
        check(rows.contains { $0["kind"].string == "user" && $0["text"].string == question.text }, "your message is a row")
        check(rows.contains { $0["kind"].string == "reply" && ($0["text"].string ?? "").hasPrefix("Smoke answer") }, "the reply is a row with its text")
        check(rows.contains { $0["kind"].string == "step" && $0["title"].string == "Read Notes.md" && $0["status"].string == "done" },
              "its tool call is a step, done")
        check(r["empty"].bool == false, "the empty state goes with the first message")
        await checkAnchors(["tool-step:smoke-call", "run-buttons"], "the step and the run's buttons are on screen, from the tree's frames") { check($0, $1) }

        // The composer: text, mode and effort as its controls set them; Send refused on an empty draft.
        if let c = await run("chat.compose", ["text": "a draft from the smoke"]) {
            check(c["composer"]["draft"].string == "a draft from the smoke" && c["composer"]["canSend"].bool == true, "chat.compose puts the text in the field")
        }
        check(doc.draft == "a draft from the smoke", "the draft reaches the chat")
        _ = await run("chat.compose", ["text": ""])
        // The field's text reaches the chat on main's next turns: wait for it, or Send would send the old draft.
        for _ in 0 ..< 40 where !doc.draft.isEmpty { try? await Task.sleep(for: .milliseconds(25)) }
        check(await refuses("chat.send", .object([:]), "invalid_state") || doc.transcript.turns.count == 3, "chat.send refuses an empty draft")
        check(await refuses("chat.compose", ["mode": "plan"], "invalid_argument"), "chat.compose refuses a mode outside an agent chat")
        check(await refuses("chat.stop", .object([:]), "invalid_state"), "chat.stop refuses with no reply streaming")
        check(await refuses("chat.answer", ["permission": "allow"], "invalid_state"), "chat.answer refuses when nothing waits")
        check(await refuses("chat.steps", ["on": true], "invalid_argument"), "chat.steps (Every Step) is for agent chats")

        // The transcript: find, scroll, copy.
        if let found = await run("chat.find", ["text": "what is in the notes"]) {
            check(found["found"].string == "t:" + question.id.uuidString, "chat.find finds the message")
        }
        _ = await run("chat.scroll", ["to": "top"])
        if let bottom = await run("chat.scroll", ["to": "bottom"]) { check(bottom["pinned"].bool == true, "chat.scroll to the bottom pins it") }
        if let list = await run("transcript.list", .object([:])) {
            check(list["transcripts"].array?.contains { $0.string == "Transcript " + id.uuidString } == true, "transcript.list lists the chat's transcript")
        }
        if let t = await run("transcript.scroll", ["transcript": .string("Transcript " + id.uuidString), "to": "top"]) {
            check(t["transcript"].string == "Transcript " + id.uuidString, "transcript.scroll scrolls the chat's transcript")
        }
        if let t = await run("transcript.inspect", ["transcript": .string("Transcript " + id.uuidString)]) {
            check((t["rows"].number ?? 0) >= 4, "transcript.inspect sees the chat's transcript (\(Int(t["rows"].number ?? 0)) rows)")
        }
        if let copied = await run("chat.copy", .object([:])) {
            check(NSPasteboard.general.string(forType: .string) == reply.text && (copied["copied"].number ?? 0) > 0, "chat.copy copies the reply, as its Copy button does")
        }

        // A live widget (`show_widget`): its card's buttons, its own window, Save to a file.
        var widgetReply = ChatTurn(role: .assistant, text: "")
        widgetReply.toolCalls = [ToolCall(id: "smoke-widget", name: "show_widget",
                                          arguments: #"{"title": "Smoke Widget", "html": "<p id=\"w\">smoke widget</p>"}"#)]
        doc.transcript.append(widgetReply)
        var widgetResult = ChatTurn(role: .tool, text: "Done: Shown to the user")
        widgetResult.toolCallID = "smoke-widget"
        widgetResult.toolStatus = "done"
        doc.transcript.append(widgetResult)
        try? await Task.sleep(for: .milliseconds(200))
        if let w = await run("widget.inspect", .object([:])) {
            let row = w["widgets"].array?.first { $0["id"].string == "smoke-widget" }
            check(row?["title"].string == "Smoke Widget" && row?["status"].string == "done", "widget.inspect lists the chat's widget")
        }
        await checkAnchors(["widget:smoke-widget"], "the widget's card is on screen, from the tree's frames") { check($0, $1) }
        if let w = await run("widget.reload", ["id": "smoke-widget"]) {
            check(w["widgets"].array?.first?["reloads"].number == 1, "widget.reload loads the page again, as its Reload does")
        }
        if let w = await run("widget.expand", ["id": "smoke-widget"]) {
            let window = NSApp.windows.first { $0.isVisible && $0.title == "Smoke Widget" }
            check(w["widgets"].array?.first?["window"].bool == true && window != nil, "widget.expand opens the widget in its own window")
        }
        if let w = await run("widget.close", ["id": "smoke-widget"]) {
            check(w["widgets"].array?.first?["window"].bool == false, "widget.close closes its window")
        }
        _ = await run("widget.copy", ["id": "smoke-widget"])
        check(NSPasteboard.general.string(forType: .string)?.contains("smoke widget") == true, "widget.copy copies the HTML")
        let savedPage = FileManager.default.temporaryDirectory.appendingPathComponent("smoke-widget-\(UUID().uuidString).html")
        defer { try? FileManager.default.removeItem(at: savedPage) }
        if await run("widget.save", ["id": "smoke-widget", "path": .string(savedPage.path)]) != nil {
            let text = try? String(contentsOf: savedPage, encoding: .utf8)
            check(text?.contains("smoke widget") == true && text?.contains("messageHandlers") == false, "widget.save writes the page, without the app's bridge")
        }

        // The UI-control pill: shown while the agent uses another app, Stop runs what it was given.
        final class Stopped { var yes = false }
        let stopped = Stopped()
        UIControlPanel.shared.show(app: "Smoke App") { stopped.yes = true }
        if let p = await run("uiControl.inspect", .object([:])) {
            check(p["shown"].bool == true && p["line"].string == "AIStudio is controlling Smoke App", "the pill shows what the agent controls")
        }
        await checkAnchors(["ui-control-panel", "ui-control-stop"], "the pill and its Stop are anchored") { check($0, $1) }
        _ = await run("uiControl.stop", .object([:]))
        check(stopped.yes, "uiControl.stop runs the pill's Stop")
        UIControlPanel.shared.hide()
        if let p = await run("uiControl.inspect", .object([:])) { check(p["shown"].bool == false, "the pill hides") }
        check(await refuses("uiControl.stop", .object([:]), "invalid_state"), "uiControl.stop refuses with no pill")
        if let p = await run("uiControl.show", ["app": "Smoke Check", "verb": "recording"]) {
            check(p["shown"].bool == true && p["line"].string == "AIStudio is recording Smoke Check", "uiControl.show shows the pill for a check")
        }
        if let p = await run("uiControl.stop", .object([:])) { check(p["shown"].bool == false, "and its Stop hides it") }

        // The media viewer: a picture opened over the window, then closed.
        let png = FileManager.default.temporaryDirectory.appendingPathComponent("smoke-chat-viewer.png")
        if let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 48, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                      isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) {
            try? rep.representation(using: .png, properties: [:])?.write(to: png)
        }
        if let v = await run("chat.viewer.open", ["path": .string(png.path)]) {
            check(v["shown"].bool == true && MainWindowStore.shared.model.chatViewerShown, "chat.viewer.open shows the picture over the window")
        }
        check(await refuses("chat.viewer.step", ["by": 1], "invalid_state"), "chat.viewer.step refuses past the last item")
        if let v = await run("chat.viewer.close", .object([:])) { check(v["shown"].bool == false, "chat.viewer.close closes it") }

        // Kept chats: a second chat in front, the first kept built behind it; chat.open brings it back.
        _ = await run("chat.new", ["kind": "chat"])
        if let second = model.chatsModel.chats.map(\.id).first(where: { !before.contains($0) && $0 != id }) {
            made.append(second)
            check(ChatSurfaceStore.shared.centre.kept.contains(id.uuidString), "the first chat stays built behind the second")
            if let back = await run("chat.open", ["id": .string(id.uuidString)]) { check(back["front"].bool == true, "chat.open brings it back in front") }
            if let closed = await run("chat.close", ["id": .string(second.uuidString)]) {
                check(closed["closed"].string == second.uuidString, "chat.close closes the second")
            }
        } else {
            check(false, "a second chat.new starts another chat")
        }
        check(await refuses("chat.new", ["kind": "nothing"], "invalid_argument"), "chat.new refuses an unknown kind")
    }
}
