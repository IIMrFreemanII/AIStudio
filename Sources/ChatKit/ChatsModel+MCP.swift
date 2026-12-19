import Agent
import AIStudioLibrary
import AppKit
import Foundation

/// The real-model parity smoke's opt-in: MCP servers and hooks work in an automated run, from the project's files only.
package enum SmokeConfig {
    package static var projectOnly = false
}

extension ChatsModel {
    /// Which project `.mcp.json` files the user trusts.
    package var mcpTrust: MCPTrust { MCPTrust() }

    /// MCP servers the user turned off (by name).
    package var mcpDisabled: Set<String> {
        get { Set(AppDefaults.shared.stringArray(forKey: "mcpDisabled") ?? []) }
        set {
            guard host.persistSettings, !Self.isAutomatedRun else { return }
            AppDefaults.shared.set(newValue.sorted(), forKey: "mcpDisabled")
        }
    }

    /// Whether agents use MCP servers at all.
    package var mcpEnabled: Bool {
        get { AppDefaults.shared.object(forKey: "mcpEnabled") as? Bool ?? true }
        set {
            guard host.persistSettings, !Self.isAutomatedRun else { return }
            AppDefaults.shared.set(newValue, forKey: "mcpEnabled")
        }
    }

    /// The servers a chat's agent may use: the app's for every agent chat, the project's for a coding chat once its
    /// `.mcp.json` is trusted (`untrusted`: the project's that wait for the user's trust). None when MCP is off, in
    /// automated runs, or for a chat that isn't an agent chat.
    package func mcpServers(for doc: ChatDocument) -> (usable: [MCPServerConfig], untrusted: [MCPServerConfig], errors: [String: String]) {
        let only = SmokeConfig.projectOnly
        guard only || (mcpEnabled && !Self.isAutomatedRun), let kind = doc.agentKind else { return ([], [], [:]) }
        let off = only ? [] : mcpDisabled
        var usable: [MCPServerConfig] = []
        var untrusted: [MCPServerConfig] = []
        var errors: [String: String] = [:]
        if !only {
            let app = MCPConfig.load(MCPConfig.appFile, scope: .app)
            usable += app.servers.filter { !off.contains($0.name) }
            errors.merge(app.errors) { a, _ in a }
        }
        if kind == .coding, let root = doc.projectURL {
            let project = MCPConfig.load(MCPConfig.projectFile(root), scope: .project)
            let servers = project.servers.filter { !off.contains($0.name) }
            if mcpTrust.isTrusted(root) { usable += servers } else { untrusted += servers }
            errors.merge(project.errors) { a, _ in a }
        }
        return (usable, untrusted, errors)
    }

    /// Creates `mcp.json` (an empty server list) if it's missing, and opens it.
    package func openMCPFile(_ url: URL) {
        if !FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data("{\"mcpServers\": {}}\n".utf8).write(to: url)
        }
        NSWorkspace.shared.open(url)
    }
}
