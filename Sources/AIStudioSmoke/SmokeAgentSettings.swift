import Agent
import AIStudioAppCore
import AIStudioLibrary
import AppKit
import ChatKit
import Foundation
import MetalGraphicsAutomation
import MGChat

extension SmokeTest {
    /// Settings ▸ Coding Agent on MetalGraphics (docs/metalgraphics-migration-plan.md, phase 5.11): the bridge mirrors
    /// the settings, `settings.agent.set` writes them as the tab's controls do and the bridge applies them; a schedule
    /// whose chat is gone can't be switched and is deleted; Tool Use and the Studio memory open and close as sheets;
    /// saving a key, installing graphify, reconnecting and trusting MCP servers or hooks refuse (they run programs or
    /// write secrets). What the check changes goes back.
    @MainActor
    static func checkAgentSettings(
        _ model: AppModel, check: (Bool, String) -> Void,
        run: (String, AutomationValue) async -> AutomationValue?,
        commands: [String: AutomationHost.Command]
    ) async {
        func settle() async { try? await Task.sleep(for: .milliseconds(300)) }
        let d = AppDefaults.shared
        let saved = ["worktreeBranchPrefix", "flowMaxAgents", "gitCoAuthor", "flowConcurrency"].map { ($0, d.object(forKey: $0)) }
        defer { for (k, v) in saved { if let v { d.set(v, forKey: k) } else { d.removeObject(forKey: k) } } }
        check(AgentSettingsBridge.current != nil, "the window's model has a Coding Agent settings bridge")
        guard let r = await run("settings.agent.inspect", [:]) else { return }
        check(r["branchPrefix"].string == (d.string(forKey: "worktreeBranchPrefix") ?? "aistudio/") && r["mcp"]["enabled"].bool != nil,
              "settings.agent.inspect reports the settings")
        check(r["searchKeySaved"].bool != nil && r["searchKeyDraft"].string == nil, "and a key only as saved or not")

        if let r = await run("settings.agent.set", ["key": "branchPrefix", "value": "smoke/"]) {
            check(r["branchPrefix"].string == "smoke/", "settings.agent.set writes the model")
            check(d.string(forKey: "worktreeBranchPrefix") == "smoke/", "and the bridge applies it to the setting")
        }
        _ = await run("settings.agent.set", ["key": "flowMaxAgents", "value": .number(40)])
        check(d.integer(forKey: "flowMaxAgents") == 40, "the agents per flow reach the setting")
        _ = await run("settings.agent.set", ["key": "flowConcurrency", "value": .number(4)])
        check(d.integer(forKey: "flowConcurrency") == 4, "and the agents at a time")
        let coAuthor = d.object(forKey: "gitCoAuthor") as? Bool ?? true
        _ = await run("settings.agent.set", ["key": "gitCoAuthor", "value": .bool(!coAuthor)])
        check((d.object(forKey: "gitCoAuthor") as? Bool) == !coAuthor, "the co-author switch reaches the setting")
        d.set("elsewhere/", forKey: "worktreeBranchPrefix")
        await settle()
        check(AgentSettingsStore.shared.model.branchPrefix == "elsewhere/", "a setting changed elsewhere reaches the tab")

        // Refusals: no key through a command, nothing that runs a program or trusts one.
        for (name, args) in [("settings.agent.set", ["key": "searchKey", "value": "secret"] as AutomationValue),
                             ("settings.agent.press", ["action": "installGraphify"]),
                             ("settings.agent.press", ["action": "reconnectMCP"]),
                             ("settings.agent.press", ["action": "trustMCPProject"]),
                             ("settings.agent.press", ["action": "trustHooksProject"]),
                             ("settings.agent.press", ["action": "saveSearchKey"]),
                             ("settings.agent.press", ["action": "toolUseClearConfirm"])] {
            do {
                _ = try await commands[name]!(args)
                check(false, "\(name) \(args) refuses")
            } catch let error as AutomationError {
                check(error.code == "refused", "\(name) \(args["action"].string ?? args["key"].string ?? "") refuses")
            } catch {
                check(false, "\(name): \(error)")
            }
        }
        do {
            _ = try await commands["settings.agent.set"]!(["key": "flowMaxAgents", "value": .number(7)])
            check(false, "flowMaxAgents takes steps of 5")
        } catch let error as AutomationError {
            check(error.code == "invalid_argument", "flowMaxAgents takes steps of 5 (invalid_argument)")
        } catch {
            check(false, "settings.agent.set: \(error)")
        }

        // A schedule whose chat is gone: listed, not switchable, deleted.
        let schedule = ChatSchedule(chatID: UUID(), prompt: "Smoke schedule", repeats: .every(minutes: 30),
                                    nextRun: ChatSchedule.next(after: Date(), .every(minutes: 30)))
        model.chatsModel.addSchedule(schedule)
        await settle()
        if let r = await run("settings.agent.inspect", [:]) {
            let row = r["schedules"].array?.first { $0["id"].string == schedule.id.uuidString }
            check(row?["title"].string == "Smoke schedule" && row?["disabled"].bool == true, "the tab lists the schedule, its chat gone")
        }
        do {
            _ = try await commands["settings.agent.set"]!(["key": "schedule", "id": .string(schedule.id.uuidString), "value": .bool(false)])
            check(false, "a schedule whose chat is gone can't be switched")
        } catch let error as AutomationError {
            check(error.code == "refused", "a schedule whose chat is gone can't be switched (refused)")
        } catch {
            check(false, "settings.agent.set: \(error)")
        }
        _ = await run("settings.agent.press", ["action": "deleteSchedule", "id": .string(schedule.id.uuidString)])
        await settle()
        check(!model.chatsModel.schedules.contains { $0.id == schedule.id }, "its Delete removes it")

        // The tab in the Settings window.
        if let r = await run("settings.open", ["tab": "agent"]) {
            check(r["tab"].string == "agent", "settings.open {tab: agent} selects the Coding Agent tab")
            await settle()
            check(AgentSettingsBridge.current?.open == true, "settings.open {tab: agent} shows the Coding Agent tab")
            if let r = await run("settings.open", ["tab": "general"]) {
                await settle()
                check(r["tab"].string == "general" && AgentSettingsBridge.current?.open == false,
                      "and {tab: general} in the open window puts it away")
            }
            NSApp.windows.first { $0.isVisible && $0.title.contains("Settings") }?.close()
            SettingsWindowStore.shared.select(.general)
        }

        // The sheets.
        if let r = await run("settings.agent.press", ["action": "toolUse"]) {
            check(r["toolUse"]["shown"].bool == true, "Show Tool Use… opens the sheet")
        }
        if let r = await run("settings.agent.press", ["action": "toolUseClose"]) {
            check(r["toolUse"]["shown"].bool == false, "its Done closes it")
        }
        if let r = await run("settings.agent.press", ["action": "studioMemory"]) {
            check(r["studioMemory"]["shown"].bool == true && r["studioMemory"]["scope"].string?.isEmpty == false,
                  "Studio Memory… opens the shared memory")
        }
        if let r = await run("settings.agent.press", ["action": "studioMemoryDone"]) {
            check(r["studioMemory"]["shown"].bool == false, "its Done closes it")
        }
    }
}
