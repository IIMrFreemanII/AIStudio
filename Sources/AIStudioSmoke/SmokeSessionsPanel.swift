import AIStudioAppCore
import AIStudioLibrary
import ChatKit
import Foundation
import MetalGraphicsAutomation
import MGDesign
import MGSurfaces

extension SmokeTest {
    /// The Sessions panel in the window's tree (docs/metalgraphics-migration-plan.md, phase 5.3): it opens from the
    /// rail, a chat it starts is a row, which renames, pins, archives and is found by the search; a group folds; Delete
    /// asks first; the Studio agent's anchors come from the tree; the commands refuse what they can't do. The chat it
    /// makes is deleted at the end.
    @MainActor
    static func checkSessionsPanel(
        _ model: AppModel, check: (Bool, String) -> Void,
        run: (String, AutomationValue) async -> AutomationValue?,
        commands: [String: AutomationHost.Command]
    ) async {
        guard SessionsBridge.current != nil else { return check(false, "the window has a sessions bridge") }
        let d = AppDefaults.shared
        let keys = ["sidebarOpen", "sidebarPanel", "foldedSessionGroups"]
        let saved = keys.map { d.object(forKey: $0) }
        let front = model.activeChatID
        var made: UUID?
        defer {
            if let made { model.chatsModel.deleteChat(made) }
            for (key, value) in zip(keys, saved) { d.set(value, forKey: key) }
            model.activeChatID = front
        }
        func session(_ r: AutomationValue?, _ id: UUID) -> AutomationValue? {
            r?["sessions"].array?.first { $0["id"].string == id.uuidString }
        }

        guard let opened = await run("sessions.open", .object([:])) else { return }
        let window = await run("window.inspect", .object([:]))
        check(d.string(forKey: "sidebarPanel") == "chats" && window?["sidebar"]["swiftUI"].bool == false,
              "Sessions opens in the window's tree, not a native view")
        check(opened["newProject"].string != nil, "the panel says where New session starts")

        let before = Set(model.chatsModel.chats.map(\.id))
        _ = await run("sessions.new", ["kind": "chat"])
        guard let id = model.chatsModel.chats.map(\.id).first(where: { !before.contains($0) }) else {
            return check(false, "sessions.new (chat) starts a chat")
        }
        made = id
        var r = await run("sessions.inspect", .object([:]))
        check(session(r, id)?["front"].bool == true, "the new chat is a row, in front")

        r = await run("sessions.rename", ["id": .string(id.uuidString), "title": "Smoke Session"])
        check(session(r, id)?["title"].string == "Smoke Session" && r?["rename"] == .null,
              "Rename… renames it and the sheet closes")
        r = await run("sessions.pin", ["id": .string(id.uuidString)])
        check(session(r, id)?["pinned"].bool == true && session(r, id)?["group"].string == "pinned", "Pin moves it to Pinned")
        r = await run("sessions.pin", ["id": .string(id.uuidString), "on": false])
        check(session(r, id)?["pinned"].bool == false, "Unpin")
        r = await run("sessions.archive", ["id": .string(id.uuidString)])
        check(r?["groups"].array?.contains { $0["key"].string == "archived" } == true, "Archive moves it to Archived")
        _ = await run("sessions.archive", ["id": .string(id.uuidString), "on": false])

        r = await run("sessions.search", ["query": "smoke sess"])
        check(r?["sessions"].array?.map { $0["title"].string } .contains("Smoke Session") == true && r?["groups"].array?.isEmpty == true,
              "the search finds it by title, without groups")
        r = await run("sessions.search", ["query": "zz-no-such-session-zz"])
        check(r?["noMatches"].string?.contains("zz-no-such-session-zz") == true, "a search with no match says so")
        _ = await run("sessions.search", ["query": ""])

        if let group = session(await run("sessions.inspect", .object([:])), id)?["group"].string {
            r = await run("sessions.toggle", ["group": .string(group)])
            check(r?["groups"].array?.first { $0["key"].string == group }?["open"].bool == false && session(r, id) == nil,
                  "a group folds away")
            r = await run("sessions.toggle", ["group": .string(group)])
            check(session(r, id) != nil, "and opens again")
        } else {
            check(false, "the new chat is in a group")
        }

        try? await Task.sleep(for: .milliseconds(200))
        check(MGTestAnchors.frame("new-session") != nil && MGTestAnchors.frame("session-row:\(id.uuidString)") != nil,
              "New session and the row are on screen (the Studio agent's anchors)")

        let count = model.chatsModel.chats.count
        r = await run("sessions.fork", ["id": .string(id.uuidString)])
        check(model.chatsModel.chats.count == count, "Fork of a chat with no turns starts nothing")
        r = await run("sessions.stop", ["id": .string(id.uuidString)])
        check(session(r, id)?["status"].string == "idle", "Stop on an idle session leaves it idle")

        _ = await run("sessions.delete", ["id": .string(id.uuidString)])
        check(model.presenter.isPresenting && model.chatsModel.chats.contains { $0.id == id },
              "Delete… asks first; nothing is deleted yet")
        if let top = model.presenter.top, let cancel = top.actions.first(where: { $0.role == .cancel }) {
            model.presenter.choose(cancel, in: top.id)
        }

        for (name, args, code) in [("sessions.select", AutomationValue.object(["id": "nope"]), "invalid_argument"),
                                   ("sessions.toggle", ["group": "no-such-group"], "not_found"),
                                   ("sessions.new", ["kind": "nothing"], "invalid_argument")] {
            do {
                _ = try await commands[name]!(args)
                check(false, "\(name) refuses \(args)")
            } catch let error as AutomationError {
                check(error.code == code, "\(name) refuses \(args) (\(error.code))")
            } catch {
                check(false, "\(name): \(error)")
            }
        }
    }
}
