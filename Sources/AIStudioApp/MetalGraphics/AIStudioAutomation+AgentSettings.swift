import AIStudioLibrary
import Foundation
import MetalGraphicsAutomation
import MetalGraphicsLib
import MGChat

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// Settings ▸ Coding Agent's commands (docs/Automation.md ▸ Settings): on the paths its controls take. None saves a
/// key or a token, and nothing that runs a program (an MCP server's Reconnect, trusting a project's servers or hooks,
/// installing graphify) runs in an automated session: those refuse.
extension AIStudioAutomation {
    static var agentSettingsCommands: [String: AutomationHost.Command] {
        [
            "settings.agent.inspect": { _ in try agentSettingsInspect() },
            "settings.agent.set": { a in
                let bridge = try agentSettings()
                guard let key = a["key"].string else { throw AutomationError("invalid_argument", "settings.agent.set needs key and value.") }
                let m = bridge.store.model
                let value = a["value"]
                func flag() throws -> Bool {
                    guard let v = value.bool else { throw AutomationError("invalid_argument", "\(key) takes true or false.") }
                    return v
                }
                func text() throws -> String {
                    guard let v = value.string else { throw AutomationError("invalid_argument", "\(key) takes a string.") }
                    return v
                }
                // As the tab's control writes it; the bridge applies it.
                switch key {
                case "searchKey":
                    throw AutomationError("refused", "Keys are typed and saved in the tab only: no command saves one.")
                case "autoModeRules": m.autoModeRules = try text()
                case "branchPrefix": m.branchPrefix = try text()
                case "gitCoAuthor": m.gitCoAuthor = try flag()
                case "sandboxCommands": m.sandboxCommands = try flag()
                case "codeGraph": m.codeGraph = try flag()
                case "notifySessions": m.notifySessions = try flag()
                case "memoryOn": m.memoryOn = try flag()
                case "mcpEnabled": m.mcpEnabled = try flag()
                case "hooksEnabled": m.hooksEnabled = try flag()
                case "flowConcurrency":
                    guard let v = value.number.map({ Int($0) }), [0, 2, 3, 4, 6, 8, 12, 16].contains(v) else {
                        throw AutomationError("invalid_argument", "flowConcurrency takes 0 (Auto), 2, 3, 4, 6, 8, 12 or 16.")
                    }
                    m.flowConcurrency = v
                case "flowMaxAgents":
                    guard let v = value.number.map({ Int($0) }), (5 ... 100).contains(v), v % 5 == 0 else {
                        throw AutomationError("invalid_argument", "flowMaxAgents takes 5 to 100 in steps of 5.")
                    }
                    m.flowMaxAgents = v
                case "skill", "mcpServer", "schedule":
                    guard let id = a["id"].string else { throw AutomationError("invalid_argument", "\(key) needs id (settings.agent.inspect lists them).") }
                    let on = try flag()
                    let rows = key == "skill" ? m.skills : key == "schedule" ? m.schedules : m.mcpServers + m.mcpProjectServers
                    guard let row = rows.first(where: { $0.id == id }) else { throw AutomationError("not_found", "No \(key) \(id).") }
                    guard !row.disabled else { throw AutomationError("refused", "\(row.title) can't be switched: \(row.detail).") }
                    // As the row's switch asks.
                    bridge.perform(key == "skill" ? .setSkill(id, on) : key == "schedule" ? .setSchedule(id, on) : .setMCPServer(id, on))
                default:
                    throw AutomationError("invalid_argument", "settings.agent.set takes autoModeRules, branchPrefix, gitCoAuthor, sandboxCommands, codeGraph, notifySessions, memoryOn, mcpEnabled, hooksEnabled, flowConcurrency, flowMaxAgents, or skill/mcpServer/schedule with id.")
                }
                return try await agentSettingsSettled()
            },
            "settings.agent.press": { a in
                let bridge = try agentSettings()
                guard let name = a["action"].string else { throw AutomationError("invalid_argument", "settings.agent.press needs action.") }
                let m = bridge.store.model
                let action: AgentSettingsAction
                switch name {
                case "toolUse": action = .toolUse
                case "toolUseClose": action = .toolUseClose
                case "toolUseClear": action = .toolUseClear
                case "toolUseClearCancel": action = .toolUseClearCancel
                case "toolUseClearConfirm":
                    // The log is this Mac's: clearing it is the user's, in the tab.
                    throw AutomationError("refused", "Clearing the tool-call log deletes this Mac's log: press it in the tab.")
                case "toolUseSelect":
                    guard let tool = a["tool"].string, m.toolUseRows.contains(where: { $0.tool == tool }) else {
                        throw AutomationError("not_found", "toolUseSelect needs tool, one of the table's.")
                    }
                    action = .toolUseSelect(tool)
                case "toolUseAgent": action = .toolUseAgent(a["value"].string ?? "")
                case "toolUseModel": action = .toolUseModel(a["value"].string ?? "")
                case "studioMemory": action = .studioMemory
                case "studioMemoryDone":
                    // The sheet's Done.
                    bridge.memoryAction(.invoke("studio", "sheet/memory:done"))
                    return try await agentSettingsSettled()
                case "deleteSchedule":
                    guard let id = a["id"].string, m.schedules.contains(where: { $0.id == id }) else {
                        throw AutomationError("not_found", "deleteSchedule needs id (settings.agent.inspect lists the schedules).")
                    }
                    action = .deleteSchedule(id)
                case "installGraphify", "reconnectMCP", "trustMCPProject", "trustHooksProject", "openMCPFile", "openHooksFile",
                     "showSkillsFolder", "newSkill", "toolUseReveal", "saveSearchKey", "removeSearchKey":
                    // They run programs, change what may run, open files outside the app or write the user's keys and
                    // skills: the tab's buttons only, never a session's.
                    throw AutomationError("refused", "\(name) runs or changes something outside this session: press it in the tab.")
                default:
                    throw AutomationError("invalid_argument", "settings.agent.press takes toolUse, toolUseClose, toolUseSelect (tool), toolUseAgent/toolUseModel (value), toolUseClear, toolUseClearCancel, studioMemory, studioMemoryDone or deleteSchedule (id).")
                }
                bridge.perform(action)
                return try await agentSettingsSettled()
            },
        ]
    }

    private static func agentSettings() throws -> AgentSettingsBridge {
        guard let bridge = AgentSettingsBridge.current else { throw AutomationError("not_ready", "The main window has not opened yet.") }
        return bridge
    }

    /// After a press: main's next turns ran (the store posts to main; Tool Use reads the log off main).
    private static func agentSettingsSettled() async throws -> AutomationValue {
        for _ in 0 ..< 3 { await Task.yield() }
        try await Task.sleep(for: .milliseconds(50))
        return try agentSettingsInspect()
    }

    /// The tab as the bridge mirrors it. A key is reported only as saved or not.
    static func agentSettingsInspect() throws -> AutomationValue {
        let bridge = try agentSettings()
        let m = bridge.store.model
        let mem = bridge.store.memory
        func rows(_ r: [AgentSettingsRow]) -> AutomationValue {
            .array(r.map { ["id": .string($0.id), "title": .string($0.title), "detail": .string($0.detail), "on": .bool($0.on), "disabled": .bool($0.disabled)] })
        }
        return [
            "open": .bool(bridge.open),
            "searchKeySaved": .bool(m.searchKeySaved),
            "autoModeRules": .string(m.autoModeRules), "branchPrefix": .string(m.branchPrefix),
            "gitCoAuthor": .bool(m.gitCoAuthor), "sandboxCommands": .bool(m.sandboxCommands),
            "codeGraph": .bool(m.codeGraph), "graphifyInstalled": .bool(!m.graphifyPath.isEmpty),
            "flowConcurrency": .number(Double(m.flowConcurrency)), "flowMaxAgents": .number(Double(m.flowMaxAgents)),
            "notifySessions": .bool(m.notifySessions), "memoryOn": .bool(m.memoryOn), "toolCallCount": .number(Double(m.toolCallCount)),
            "mcp": ["enabled": .bool(m.mcpEnabled), "servers": rows(m.mcpServers), "project": .string(m.mcpProject),
                    "projectServers": rows(m.mcpProjectServers), "projectTrusted": .bool(m.mcpProjectTrusted),
                    "errors": .array(m.mcpErrors.map(AutomationValue.string))],
            "hooks": ["enabled": .bool(m.hooksEnabled), "app": rows(m.hooks), "project": .string(m.hooksProject),
                      "projectHooks": rows(m.projectHooks), "projectTrusted": .bool(m.hooksProjectTrusted),
                      "errors": .array(m.hookErrors.map(AutomationValue.string)), "recent": rows(m.hookRuns)],
            "schedules": rows(m.schedules),
            "skills": rows(m.skills),
            "toolUse": ["shown": .bool(m.toolUseShown), "agent": .string(m.toolUseAgent), "model": .string(m.toolUseModel),
                        "agents": .array(m.toolUseAgents.map(AutomationValue.string)), "models": .array(m.toolUseModels.map(AutomationValue.string)),
                        "selected": .string(m.toolUseSelected), "confirmClear": .bool(m.toolUseConfirmClear),
                        "rows": .array(m.toolUseRows.map { ["tool": .string($0.tool), "calls": .number(Double($0.calls)), "failed": .number(Double($0.failed)), "denied": .number(Double($0.denied))] })],
            "studioMemory": ["shown": .bool(mem.memoryShown), "scope": .string(mem.memoryScope),
                             "entries": .array(mem.memoryEntries.map { .string($0.name) }), "selected": .string(mem.memorySelected)],
        ]
    }
}
