import AIStudioLibrary
import Foundation
import MetalGraphicsAutomation
import MetalGraphicsLib
import MGSurfaces

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// The welcome page's commands (docs/Automation.md ▸ The welcome page), on the paths its controls take.
extension AIStudioAutomation {
    static var welcomeCommands: [String: AutomationHost.Command] {
        [
            "welcome.inspect": { _ in try welcomeInspect() },
            "welcome.reload": { _ in
                let bridge = try welcome()
                bridge.reload()
                return try await welcomeSettled()
            },
            "welcome.ask": { a in
                let bridge = try welcome()
                guard let text = a["text"].string?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
                    throw AutomationError("invalid_argument", "welcome.ask needs text.")
                }
                guard WelcomeStore.shared.model.agentReady else {
                    throw AutomationError("not_ready", "The Studio Agent has no language model: add one in Servers.")
                }
                // Typed in the idea box, then Return.
                WelcomeStore.shared.model.idea = text
                bridge.perform(.ask(text))
                return try await welcomeSettled()
            },
            "welcome.start": { a in
                let bridge = try welcome()
                let kinds = ["character", "movie", "object3d", "prompt", "blank", "preset", "open"]
                guard let kind = a["kind"].string, kinds.contains(kind) else {
                    throw AutomationError("invalid_argument", "welcome.start needs kind, one of \(kinds.joined(separator: ", ")).")
                }
                switch kind {
                case "blank": bridge.perform(.blankWorkflow)
                case "preset": bridge.perform(.presetGallery)
                case "open": bridge.perform(.openWorkflow)
                default: bridge.perform(.start(kind))
                }
                return try await welcomeSettled()
            },
            "welcome.showAll": { a in
                let bridge = try welcome()
                guard let panel = a["panel"].string, WelcomeStore.columnIDs.contains(panel) else {
                    throw AutomationError("invalid_argument", "welcome.showAll needs panel, one of \(WelcomeStore.columnIDs.joined(separator: ", ")).")
                }
                bridge.perform(.showAll(panel))
                return try await welcomeSettled()
            },
            "welcome.open": { a in
                let bridge = try welcome()
                guard let id = a["id"].string, let r = bridge.recents,
                      (r.chats + r.movies + r.objects + r.workflows).contains(where: { $0.id == id }) else {
                    throw AutomationError("not_found", "welcome.open needs id, a recent's id from welcome.inspect.")
                }
                bridge.perform(.recent(id))
                return try await welcomeSettled()
            },
            "welcome.made": { a in
                let bridge = try welcome()
                guard let r = bridge.recents else { throw AutomationError("not_ready", "The recents have not been read yet.") }
                let index: Int? = a["index"].number.map { Int($0) } ?? a["file"].string.flatMap { file in
                    r.made.firstIndex { $0.generation.url.lastPathComponent == file || $0.generation.url.path == file }
                }
                guard let index, r.made.indices.contains(index) else {
                    throw AutomationError("not_found", "welcome.made needs index or file, from welcome.inspect's made.")
                }
                bridge.perform(.made(WelcomeBridge.madeID(r.made[index].generation.url)))
                return try await welcomeSettled()
            },
        ]
    }

    private static func welcome() throws -> WelcomeBridge {
        guard let bridge = WelcomeBridge.current else { throw AutomationError("not_ready", "The main window has not opened yet.") }
        return bridge
    }

    private static func welcomeSettled() async throws -> AutomationValue {
        try await Task.sleep(for: .milliseconds(80))
        return try welcomeInspect()
    }

    static func welcomeInspect() throws -> AutomationValue {
        let model = try ready()
        let bridge = try welcome()
        let store = WelcomeStore.shared
        let page = store.model
        func rows(_ key: String) -> AutomationValue {
            .array(store.column(key).compactMap { store.item($0.id) }.map {
                ["id": .string($0.id), "title": .string($0.title), "detail": .string($0.detail), "picture": .bool($0.hasPicture)]
            })
        }
        let made: [AutomationValue] = (bridge.recents?.made ?? []).map { m in
            let item = store.item(WelcomeBridge.madeID(m.generation.url))
            return ["file": .string(m.generation.url.path), "title": .string(m.generation.title),
                    "badge": .string(item?.badge ?? ""), "picture": .bool(item?.hasPicture ?? false)]
        }
        return [
            "shown": .bool(model.welcomeInFront),
            "idea": .string(page.idea),
            "agentReady": .bool(page.agentReady),
            "note": .string(page.note),
            "needsServer": .bool(page.needsServer),
            "loaded": .bool(store.loaded),
            "chats": rows("chats"),
            "movies": rows("movies"),
            "objects": rows("objects"),
            "workflows": rows("workflows"),
            "made": .array(made),
        ]
    }
}
