import AIStudioAppCore
import AIStudioLibrary
import AppKit
import ChatKit
import Foundation
import LLMClient
import MetalGraphicsAutomation
import MGChat
import MGDesign

// The MetalGraphics chat in the smoke runs (docs/metalgraphics-migration-plan.md, phase 5.4): the chat flag on, the
// window's tree draws the chats, and the checks read it through the `chat.*` commands and its anchors.
extension SmokeTest {
    /// Turns the chat flag on (each smoke run has a preferences suite of its own) and lets the bridge put the chats in
    /// the tree.
    @MainActor static func useTreeChats(_ on: Bool = true) async {
        AppDefaults.shared.set(on, forKey: ChatBridge.flagKey)
        ChatBridge.current?.places()
        try? await Task.sleep(for: .milliseconds(200))
    }

    @MainActor static func chatCommand(_ name: String, _ arguments: AutomationValue = .object([:])) async throws -> AutomationValue {
        guard let command = AIStudioAutomation.commands[name] else { throw AutomationError("unknown", name) }
        return try await command(arguments)
    }

    /// The chat on its surface as the tree shows it: its rows match the transcript, the reply's text is in its row, a
    /// message composed and sent through `chat.compose` and `chat.send` (a fake backend only) comes back as a row.
    @MainActor static func checkChatTree(_ model: AppModel, doc: ChatDocument, send: String?, say: (String) -> Void) async -> Bool {
        var ok = true
        func check(_ cond: Bool, _ what: String) {
            say((cond ? "ok   tree: " : "FAIL tree: ") + what)
            if !cond { ok = false }
        }
        await useTreeChats()
        model.chatsModel.openChat(doc.id)
        try? await Task.sleep(for: .milliseconds(300))
        let id = doc.id.uuidString
        guard let r = try? await chatCommand("chat.inspect", ["id": .string(id)]) else {
            check(false, "chat.inspect reads the chat on its surface")
            return false
        }
        let rows = r["rows"].array ?? []
        let users = doc.transcript.turns.filter { $0.role == .user && $0.summary != true && $0.sessionEvent == nil && $0.flowEvent == nil }
        check(rows.filter { $0["kind"].string == "user" }.count == users.count, "a row for each of your messages (\(users.count))")
        if let last = doc.transcript.turns.last(where: { $0.role == .assistant && !$0.text.isEmpty }) {
            check(rows.contains { $0["id"].string == "t:" + last.id.uuidString && $0["text"].string == String(last.text.prefix(200)) },
                  "the last reply's text is in its row")
        }
        check(r["front"].bool == true && r["composer"]["placeholder"].string?.isEmpty == false, "the chat is in front, with its composer")
        await checkAnchors(["run-buttons"], "the newest run's buttons are on screen, from the tree's frames") { check($0, $1) }
        if let copied = try? await chatCommand("chat.copy", ["id": .string(id)]) {
            check((copied["copied"].number ?? 0) > 0, "chat.copy copies the last reply, as its Copy button does")
        }
        if let found = try? await chatCommand("chat.find", ["id": .string(id), "text": .string(users.first?.text.prefix(8).description ?? "x")]) {
            check(found["found"].string?.hasPrefix("t:") == true, "chat.find finds a message and brings it into view")
        }
        _ = try? await chatCommand("chat.scroll", ["id": .string(id), "to": "top"])
        let bottom = try? await chatCommand("chat.scroll", ["id": .string(id), "to": "bottom"])
        check(bottom?["pinned"].bool == true, "chat.scroll to the bottom pins the transcript")
        if let text = send {
            _ = try? await chatCommand("chat.compose", ["id": .string(id), "text": .string(text)])
            check(doc.draft == text, "chat.compose sets the draft, as typing does")
            do {
                _ = try await chatCommand("chat.send", ["id": .string(id)])
                let start = Date()
                while doc.isStreaming, Date().timeIntervalSince(start) < 30 { try? await Task.sleep(for: .milliseconds(100)) }
                let after = try? await chatCommand("chat.inspect", ["id": .string(id)])
                let reply = doc.transcript.turns.last
                check(reply?.role == .assistant && reply?.error == nil, "chat.send sends it and the reply comes")
                check(after?["rows"].array?.contains { $0["kind"].string == "reply" && $0["text"].string == reply.map { String($0.text.prefix(200)) } } == true,
                      "the new reply is a row of the transcript")
                check(after?["composer"]["draft"].string == "", "the field is empty after sending")
            } catch {
                check(false, "chat.send: \(error)")
            }
        }
        if send != nil {
            // The widget the interactive run showed is a row of its own, in a native view.
            if doc.transcript.turns.contains(where: { $0.toolCalls.contains { $0.name == "show_widget" } }) {
                let r = try? await chatCommand("chat.inspect", ["id": .string(id)])
                check(r?["rows"].array?.contains { $0["kind"].string == "widget" } == true, "a widget is a row of its own (its page in a native view)")
            }
            // A question, answered on its card through chat.answer, as its option and Submit do.
            _ = try? await chatCommand("chat.compose", ["id": .string(id), "text": "ask me which database"])
            _ = try? await chatCommand("chat.send", ["id": .string(id)])
            for _ in 0..<300 where doc.question == nil && doc.isStreaming { try? await Task.sleep(for: .milliseconds(50)) }
            let asked = try? await chatCommand("chat.inspect", ["id": .string(id)])
            check(asked?["waiting"]["question"].string?.isEmpty == false && asked?["rows"].array?.contains { $0["asking"].bool == true } == true,
                  "the question waits on its card")
            _ = try? await chatCommand("chat.answer", ["id": .string(id), "answers": [["choices": ["Postgres"]]]])
            let start = Date()
            while doc.isStreaming, Date().timeIntervalSince(start) < 30 { try? await Task.sleep(for: .milliseconds(100)) }
            check(doc.transcript.turns.last?.text == "Done: The user answered: Database: Postgres", "chat.answer answers it (\(doc.transcript.turns.last?.text.prefix(60) ?? "none"))")
        }
        do {
            _ = try await chatCommand("chat.answer", ["id": .string(id), "permission": "allow"])
            check(false, "chat.answer refuses when nothing waits")
        } catch {
            check(true, "chat.answer refuses when nothing waits")
        }
        return ok
    }
}
