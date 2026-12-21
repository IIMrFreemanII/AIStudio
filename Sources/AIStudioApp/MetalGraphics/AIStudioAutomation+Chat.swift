import AIStudioLibrary
import Agent
import AppKit
import ChatKit
import Foundation
import LLMClient
import MetalGraphicsAutomation
import MetalGraphicsLib
import MGChat
import MGSurfaces

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// The chat's commands (docs/Automation.md ▸ Chat), on the paths its controls take, while the chat flag is on and the
/// chat is on a MetalGraphics surface. A chat is named by `id` (a session's id); without it, the chat in front, else
/// the helper's. The library's `transcript.*` reach the same transcripts (labelled "Transcript <id>").
extension AIStudioAutomation {
    static var chatCommands: [String: AutomationHost.Command] {
        var commands: [String: AutomationHost.Command] = [
            "chat.inspect": { a in
                let m = try chatMirror(a)
                m.mirror()
                await AutomationHost.settle()
                return try chatInspect(m)
            },
            "chat.new": { a in
                let (model, _) = try chatReady()
                let chats = model.chatsModel
                switch a["kind"].string ?? "chat" {
                case "chat": _ = chats.newChat()
                case "coding":
                    guard let path = a["project"].string, FileManager.default.fileExists(atPath: path) else {
                        throw AutomationError("invalid_argument", "chat.new with kind coding needs project, a folder.")
                    }
                    chats.startCodingSession(in: URL(fileURLWithPath: path))
                case "prompt": chats.newPromptChat()
                case "character":
                    // File ▸ New Character Chat… opens the gallery; a chat starts from a character there (characters.*).
                    model.showCharacterGallery = true
                    return ["gallery": .bool(true)]
                default:
                    throw AutomationError("invalid_argument", "chat.new's kind is one of chat, coding, prompt, character.")
                }
                return try await chatSettled(nil)
            },
            "chat.open": { a in
                let (model, _) = try chatReady()
                guard let s = a["id"].string, let id = UUID(uuidString: s) else {
                    throw AutomationError("invalid_argument", "chat.open needs id, a session's id (sessions.inspect).")
                }
                model.chatsModel.openChat(id)
                guard model.activeChatID == id else { throw AutomationError("not_found", "No chat with id \(s).") }
                return try await chatSettled(s)
            },
            "chat.close": { a in
                let (model, _) = try chatReady()
                guard let s = a["id"].string ?? model.activeChatID?.uuidString, let id = UUID(uuidString: s),
                      model.chats.contains(where: { $0.id == id }) else {
                    throw AutomationError("not_found", "chat.close needs id, an open chat's id.")
                }
                model.chatsModel.closeChat(id)
                try await Task.sleep(for: .milliseconds(80))
                return ["closed": .string(s), "front": .string(model.activeChatID?.uuidString ?? "")]
            },
            "chat.compose": { a in
                let m = try chatMirror(a)
                let doc = m.doc
                if let text = a["text"].string { m.setDraft(text) }
                if let more = a["append"].string { m.setDraft(doc.draft + more) }
                if let paths = a["attachments"].array?.compactMap(\.string), !paths.isEmpty {
                    let urls = paths.map { URL(fileURLWithPath: $0) }
                    guard urls.allSatisfy({ FileManager.default.fileExists(atPath: $0.path) }) else {
                        throw AutomationError("invalid_argument", "chat.compose's attachments are files that exist.")
                    }
                    m.notice = m.app?.chatsModel.attach(urls, to: doc)
                }
                if let mode = a["mode"].string {
                    guard doc.isAgent, let value = PermissionMode(rawValue: mode), value != .auto || doc.isCoding else {
                        throw AutomationError("invalid_argument", "chat.compose's mode is ask, acceptEdits, plan or bypass (auto in coding chats), in an agent chat.")
                    }
                    doc.mode = value
                }
                if a.object?["effort"] != nil {
                    let effort = a["effort"].string
                    let levels = m.app.flatMap { ChatFacts.effortLevels($0.chatsModel, doc) } ?? []
                    guard effort == nil || levels.contains(effort!) else {
                        throw AutomationError("invalid_argument", "chat.compose's effort is null (the model's default) or one of \(levels.joined(separator: ", ")).")
                    }
                    doc.reasoningEffort = effort
                }
                if a["clearAttachments"].bool == true { doc.pending.removeAll() }
                m.mirror()
                return try await chatSettled(m)
            },
            "chat.send": { a in
                let m = try chatMirror(a)
                try did(m.send(), "Nothing to send: the draft is empty (chat.compose sets it).")
                return try await chatSettled(m)
            },
            "chat.stop": { a in
                let m = try chatMirror(a)
                guard let bridge = ChatBridge.current else { throw AutomationError("not_ready", "No chat bridge.") }
                try did(bridge.perform(.stop(m.chat.id)), "No reply is streaming.")
                return try await chatSettled(m)
            },
            "chat.answer": { a in
                let m = try chatMirror(a)
                let doc = m.doc
                guard let bridge = ChatBridge.current else { throw AutomationError("not_ready", "No chat bridge.") }
                if let p = a["permission"].string {
                    guard ["allow", "always", "deny"].contains(p) else {
                        throw AutomationError("invalid_argument", "chat.answer's permission is allow, always or deny.")
                    }
                    try did(m.invoke("permission:" + p), "No permission is waiting.")
                } else if a.object?["answers"] != nil || a["skip"].bool == true {
                    guard let q = doc.question else { throw AutomationError("not_found", "No question is waiting.") }
                    let answers: [ChoiceAnswer?] = a["skip"].bool == true ? [] : (a["answers"].array ?? []).map { v in
                        ChoiceAnswer(choices: v["choices"].array?.compactMap(\.string) ?? [], text: v["text"].string)
                    }
                    try did(bridge.perform(.answer(m.chat.id, q.callID, answers)), "The question did not take the answers.")
                } else if let plan = a["plan"].string {
                    switch plan {
                    case "acceptEdits", "ask": try did(m.invoke("plan:" + plan), "No plan is waiting.")
                    case "keepPlanning": try did(bridge.perform(.keepPlanning(m.chat.id, a["note"].string ?? "")), "No plan is waiting.")
                    default: throw AutomationError("invalid_argument", "chat.answer's plan is acceptEdits, ask or keepPlanning.")
                    }
                } else {
                    throw AutomationError("invalid_argument", "chat.answer needs permission, answers (or skip), or plan.")
                }
                return try await chatSettled(m)
            },
            "chat.steps": { a in
                let m = try chatMirror(a)
                // View ▸ Show Every Step (⌃O): every step opened, as Claude Code's transcript mode.
                guard m.doc.isAgent else { throw AutomationError("invalid_argument", "Every Step is for agent chats (coding, the Graph Helper, prompt chats).") }
                let on = a["on"].bool ?? (m.doc.transcript.showAllSteps != true)
                m.doc.transcript.showAllSteps = on ? true : nil
                return try await chatSettled(m)
            },
            "chat.find": { a in
                let m = try chatMirror(a)
                guard let text = a["text"].string, !text.isEmpty else { throw AutomationError("invalid_argument", "chat.find needs text.") }
                let turns = m.doc.transcript.turns.filter { $0.role != .tool }
                guard let hit = turns.last(where: { $0.text.range(of: text, options: .caseInsensitive) != nil }) else {
                    throw AutomationError("not_found", "No message has “\(text)”.")
                }
                // As a quote's Show the Original does: the transcript brings it to the middle and flashes it.
                m.doc.highlightTurnID = hit.id
                m.mirror()
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(1.2))
                    if m.doc.highlightTurnID == hit.id { m.doc.highlightTurnID = nil }
                }
                var result = try await chatSettled(m).object ?? [:]
                result["found"] = .string("t:" + hit.id.uuidString)
                return .object(result)
            },
            "chat.scroll": { a in
                let m = try chatMirror(a)
                let label = "Transcript " + m.chat.id
                let to = a["to"].string
                let row = a["row"].string
                let by = a["by"].number.map { Float($0) }
                guard to != nil || row != nil || by != nil else {
                    throw AutomationError("invalid_argument", "chat.scroll needs to (top, bottom), row (a row's id) or by (points down).")
                }
                if let row { guard m.chat.rowIDs.contains(row) else { throw AutomationError("not_found", "No row \(row).") } }
                // The library's transcript.scroll, on the chat's transcript: the paths the wheel and Jump to latest take.
                guard let scroll = TranscriptAutomation.commands["transcript.scroll"] else { throw AutomationError("not_ready", "No transcript commands.") }
                var args: [String: AutomationValue] = ["transcript": .string(label), "anchor": .string(a["anchor"].string ?? "center")]
                if let by { args["by"] = .number(Double(by)) }
                if let to { args["to"] = .string(to) }
                if let row { args["id"] = .string(row) }
                _ = try await scroll(.object(args))
                return try await chatSettled(m)
            },
            "chat.copy": { a in
                let m = try chatMirror(a)
                let turns = m.doc.transcript.turns
                let turn: ChatTurn?
                if let s = a["turn"].string { turn = turns.first { $0.id.uuidString == s || "t:" + $0.id.uuidString == s } }
                else { turn = turns.last { $0.role == .assistant && !$0.text.isEmpty } }
                guard let turn else { throw AutomationError("not_found", "No message to copy.") }
                // The reply's Copy button.
                let name = (turn.role == .assistant ? "copy:" : "user:\(turn.id.uuidString)/0:Copy") + (turn.role == .assistant ? turn.id.uuidString : "")
                try did(m.invoke(name), "That message has no Copy.")
                return ["copied": .number(Double(NSPasteboard.general.string(forType: .string)?.count ?? 0)), "turn": .string(turn.id.uuidString)]
            },
            "chat.viewer.open": { a in
                let m = try chatMirror(a)
                let folder = m.app!.chatsModel.chatStore.filesFolder(m.doc.id)
                if let path = a["path"].string {
                    guard FileManager.default.fileExists(atPath: path) else { throw AutomationError("not_found", "No file at \(path).") }
                    ChatBridge.current?.openViewer([URL(fileURLWithPath: path)], index: 0, titles: [(path as NSString).lastPathComponent])
                } else {
                    // The newest message's pictures, as a click on its first thumbnail opens them.
                    guard let turn = m.doc.transcript.turns.last(where: { !$0.images.isEmpty }) else {
                        throw AutomationError("not_found", "No message has pictures or videos (pass path).")
                    }
                    let index = Int(a["index"].number ?? 0)
                    guard turn.images.indices.contains(index) else { throw AutomationError("invalid_argument", "index is 0 to \(turn.images.count - 1).") }
                    ChatBridge.current?.openViewer(turn.images.map { folder.appendingPathComponent($0) }, index: index,
                                                   titles: turn.images.indices.map { "Image \($0 + 1)" })
                }
                return try await chatViewerSettled()
            },
            "chat.viewer.step": { a in
                guard let bridge = ChatBridge.current else { throw AutomationError("not_ready", "No chat bridge.") }
                let by = Int(a["by"].number ?? 1)
                try did(bridge.perform(.viewerStep(by)), "The viewer is closed, or there is nothing that way.")
                return try await chatViewerSettled()
            },
            "chat.viewer.close": { _ in
                guard let bridge = ChatBridge.current else { throw AutomationError("not_ready", "No chat bridge.") }
                try did(bridge.perform(.viewerClose), "The viewer is closed.")
                return try await chatViewerSettled()
            },
        ]
        // The library's transcript commands, over the chats' transcripts.
        commands.merge(TranscriptAutomation.commands) { mine, _ in mine }
        return commands
    }

    private static func chatReady() throws -> (AppModel, ChatBridge) {
        guard let model = AppDelegate.model, let bridge = ChatBridge.current else {
            throw AutomationError("not_ready", "The main window has not opened yet.")
        }
        guard ChatBridge.isOn else {
            throw AutomationError("not_enabled", "The chats are SwiftUI: turn Settings ▸ General ▸ Draw chats with MetalGraphics on (settings.set key metalGraphicsChat).")
        }
        return (model, bridge)
    }

    /// The chat named by `id`, else the one in front, else the helper's: one on a surface.
    static func chatMirror(_ a: AutomationValue) throws -> ChatMirror {
        let (_, bridge) = try chatReady()
        let id = a["id"].string ?? (bridge.store.centre.front.isEmpty ? bridge.store.helper.front : bridge.store.centre.front)
        guard !id.isEmpty else { throw AutomationError("not_found", "No chat is on screen (chat.open or chat.new first).") }
        guard let m = bridge.mirror(id) else { throw AutomationError("not_found", "The chat \(id) is not on screen: chat.open it.") }
        return m
    }

    private static func chatSettled(_ m: ChatMirror?) async throws -> AutomationValue {
        await AutomationHost.settle()
        try await Task.sleep(for: .milliseconds(60))
        if let m { return try chatInspect(m) }
        return try chatInspect(try chatMirror([:]))
    }

    private static func chatSettled(_ id: String) async throws -> AutomationValue {
        await AutomationHost.settle()
        try await Task.sleep(for: .milliseconds(60))
        return try chatInspect(try chatMirror(["id": .string(id)]))
    }

    private static func chatViewerSettled() async throws -> AutomationValue {
        await AutomationHost.settle()
        try await Task.sleep(for: .milliseconds(60))
        let v = ChatSurfaceStore.shared.viewer
        return ["shown": .bool(v.shown), "index": .number(Double(v.index)),
                "items": .array(v.items.map { ["path": .string($0.path), "title": .string($0.title)] })]
    }

    static func chatInspect(_ m: ChatMirror) throws -> AutomationValue {
        let model = m.chat.model
        let doc = m.doc
        let c = model.composer
        let h = model.header
        let store = ChatSurfaceStore.shared
        var rows: [AutomationValue] = []
        for item in m.chat.allItems {
            let d = item.data
            var o: [String: AutomationValue] = ["id": .string(item.id), "kind": .string(d.kind.rawValue)]
            if !d.title.isEmpty { o["title"] = .string(d.title) }
            if !d.text.isEmpty { o["text"] = .string(String(d.text.prefix(200))) }
            if d.kind == .step || d.kind == .looks { o["status"] = .string(d.status); o["expanded"] = .bool(d.expanded) }
            if d.asking { o["asking"] = .bool(true) }
            if !d.error.isEmpty { o["error"] = .string(d.error) }
            if d.streaming || d.thinkingLive { o["streaming"] = .bool(true) }
            rows.append(.object(o))
        }
        var waiting: AutomationValue = .null
        if let p = doc.permission { waiting = ["permission": .string(p.call.name), "call": .string(p.call.id)] }
        else if let q = doc.question { waiting = ["question": .string(q.questions.first?.question ?? ""), "call": .string(q.callID)] }
        else if let p = doc.plan { waiting = ["plan": .string(String(p.plan.prefix(200))), "call": .string(p.callID)] }
        return [
            "id": .string(m.chat.id), "title": .string(doc.title), "kind": .string(model.kind),
            "front": .bool(store.centre.front == m.chat.id), "helper": .bool(store.helper.front == m.chat.id),
            "kept": .array(store.centre.kept.map { .string($0) }),
            "streaming": .bool(doc.isStreaming), "pinned": .bool(model.pinned), "empty": .bool(model.empty.shown),
            "model": .string(h.modelTitle), "engine": .string(h.engine),
            "headerItems": .array(h.items.map { .string($0.title) }),
            "composer": [
                "draft": .string(c.draft), "placeholder": .string(c.placeholder), "running": .bool(c.running), "canSend": .bool(c.canSend),
                "mode": .string(c.modeTitle), "effort": .string(c.effortTitle), "context": .string(c.contextText),
                "suggestions": .array(c.suggestions.map { .string($0.label) }), "attachments": .array(c.attachments.map { .string($0.name) }),
                "notices": .array(c.notices.map { .string($0.text) }), "quote": .string(c.quoteText), "queued": .string(c.queued),
            ],
            "waiting": waiting,
            "card": .string(c.card?.title ?? ""),
            "bar": .string(ChatParts.existing(m.chat.id).map { $0.bar.shown ? $0.bar.title : "" } ?? ""),
            "gate": .bool(model.hasGate),
            "rows": .array(rows),
        ]
    }
}
