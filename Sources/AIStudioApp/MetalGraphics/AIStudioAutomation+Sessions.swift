import AIStudioLibrary
import Foundation
import MetalGraphicsAutomation
import MetalGraphicsLib
import MGChat
import MGSurfaces

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// The Sessions panel's commands (docs/Automation.md ▸ Sessions), on the paths its controls take.
extension AIStudioAutomation {
    static var sessionsCommands: [String: AutomationHost.Command] {
        [
            "sessions.open": { _ in
                let bridge = try sessions()
                // The rail's Sessions icon, as the user opens the panel.
                AppDefaults.shared.set(SidebarPanel.chats.rawValue, forKey: "sidebarPanel")
                AppDefaults.shared.set(true, forKey: "sidebarOpen")
                bridge.appeared()
                return try await sessionsSettled()
            },
            "sessions.inspect": { _ in try sessionsInspect() },
            "sessions.search": { a in
                let bridge = try sessions()
                guard let query = a["query"].string else {
                    throw AutomationError("invalid_argument", "sessions.search needs a query (\"\" clears it).")
                }
                bridge.search(query)
                // Titles match at once; the transcripts are searched after a pause, off main.
                for _ in 0..<40 where !bridge.searchSettled { try await Task.sleep(for: .milliseconds(50)) }
                return try await sessionsSettled()
            },
            "sessions.toggle": { a in
                let bridge = try sessions()
                guard let group = a["group"].string,
                      SessionsStore.shared.item("group:" + group) != nil else {
                    throw AutomationError("not_found", "sessions.toggle needs group, a group's key from sessions.inspect.")
                }
                bridge.perform(.toggleGroup(group))
                return try await sessionsSettled()
            },
            "sessions.new": { a in
                let bridge = try sessions()
                switch a["kind"].string ?? "coding" {
                case "coding":
                    if let project = a["project"].string {
                        try did(bridge.perform(.newSessionIn(project)), "No folder at \(project).")
                    } else {
                        try did(bridge.perform(.newSession), "No project to start in: pass project (a folder).")
                    }
                case "chat": bridge.perform(.newChat)
                case "character": bridge.perform(.newCharacterChat)
                case "prompt": bridge.perform(.newPromptChat)
                default:
                    throw AutomationError("invalid_argument", "sessions.new's kind is one of coding, chat, character, prompt.")
                }
                return try await sessionsSettled()
            },
            "sessions.select": { a in
                let bridge = try sessions()
                try did(bridge.perform(.open(try sessionID(a))), "No session with that id.")
                return try await sessionsSettled()
            },
            "sessions.rename": { a in
                let bridge = try sessions()
                let id = try sessionID(a)
                guard let title = a["title"].string, !title.trimmingCharacters(in: .whitespaces).isEmpty else {
                    throw AutomationError("invalid_argument", "sessions.rename needs a title.")
                }
                // The menu's Rename…, the sheet's field, then Rename.
                try did(bridge.perform(.rename(id)), "No session with that id.")
                SessionsStore.shared.model.renameDraft = title
                try did(bridge.perform(.confirmRename), "The rename sheet did not take the title.")
                return try await sessionsSettled()
            },
            "sessions.pin": { a in
                let bridge = try sessions()
                let id = try sessionID(a)
                try did(bridge.perform(.setPinned(id, a["on"].bool ?? true)), "No session with that id.")
                return try await sessionsSettled()
            },
            "sessions.archive": { a in
                let bridge = try sessions()
                let id = try sessionID(a)
                try did(bridge.perform(.setArchived(id, a["on"].bool ?? true)), "No session with that id.")
                return try await sessionsSettled()
            },
            "sessions.fork": { a in
                let bridge = try sessions()
                try did(bridge.perform(.fork(try sessionID(a))), "No session with that id.")
                return try await sessionsSettled()
            },
            "sessions.stop": { a in
                let bridge = try sessions()
                try did(bridge.perform(.stop(try sessionID(a))), "No session with that id.")
                return try await sessionsSettled()
            },
            "sessions.delete": { a in
                let bridge = try sessions()
                // The menu's Delete…: it asks first (the window's alert); nothing is deleted until it is answered.
                try did(bridge.perform(.delete(try sessionID(a))), "No session with that id.")
                return try await sessionsSettled()
            },
        ]
    }

    private static func sessions() throws -> SessionsBridge {
        guard let bridge = SessionsBridge.current else { throw AutomationError("not_ready", "The main window has not opened yet.") }
        return bridge
    }

    private static func sessionID(_ a: AutomationValue) throws -> UUID {
        guard let s = a["id"].string, let id = UUID(uuidString: s),
              SessionsStore.shared.allItems.contains(where: { $0.id == "session:" + s }) || SessionsBridge.current != nil else {
            throw AutomationError("invalid_argument", "This command needs id, a session's id from sessions.inspect.")
        }
        return id
    }

    private static func sessionsSettled() async throws -> AutomationValue {
        try await Task.sleep(for: .milliseconds(80))
        return try sessionsInspect()
    }

    static func sessionsInspect() throws -> AutomationValue {
        _ = try sessions()
        let store = SessionsStore.shared
        let m = store.model
        var group = ""
        var groups: [AutomationValue] = []
        var rows: [AutomationValue] = []
        for i in store.allItems {
            if i.kind == "group" {
                group = String(i.id.dropFirst(6))
                groups.append(["key": .string(group), "title": .string(i.title), "open": .bool(i.open),
                               "count": .number(Double(i.count)), "working": .bool(i.working), "canNew": .bool(i.canNew)])
            } else {
                var o: [String: AutomationValue] = [
                    "id": .string(String(i.id.dropFirst(8))), "title": .string(i.title), "status": .string(i.status),
                    "front": .bool(i.active), "pinned": .bool(i.pinned), "archived": .bool(i.archived),
                    "depth": .number(Double(i.depth)), "ago": .string(i.ago), "branch": .bool(i.branch),
                ]
                if !group.isEmpty && m.query.isEmpty { o["group"] = .string(group) }
                if !i.snippet.isEmpty { o["snippet"] = .string(i.snippet) }
                if !i.todos.isEmpty { o["todos"] = .string(i.todos) }
                rows.append(.object(o))
            }
        }
        return [
            "query": .string(m.query), "empty": .bool(m.empty), "noMatches": .string(m.noMatches),
            "newProject": .string(m.newProject),
            "recentProjects": .array(store.recentProjects.map { .string($0.path) }),
            "groups": .array(groups), "sessions": .array(rows),
            "rename": m.renameShown ? ["title": .string(m.renameDraft)] : .null,
        ]
    }
}
