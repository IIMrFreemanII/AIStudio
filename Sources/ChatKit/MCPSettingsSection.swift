import Agent
import MGDesign
import SwiftUI

/// Settings: the MCP servers agents can use (the app's `mcp.json`, and the front coding chat's project `.mcp.json`).
struct MCPSettingsSection: View {
    @Environment(ChatsModel.self) private var model
    @State private var enabled = true
    @State private var disabled: Set<String> = []
    @State private var status: [String: MCPHub.Status] = [:]
    /// Redraws after a trust change (it lives in UserDefaults, which the view doesn't watch).
    @State private var tick = 0

    var body: some View {
        let _ = tick
        let app = MCPConfig.load(MCPConfig.appFile, scope: .app)
        let project = projectRoot.map { (root: $0, file: MCPConfig.load(MCPConfig.projectFile($0), scope: .project)) }
        let trusted = project.map { model.mcpTrust.isTrusted($0.root) } ?? true
        VStack(alignment: .leading, spacing: 6) {
            MGFormRow("MCP") {
                Toggle("Use MCP servers", isOn: Binding(get: { enabled }, set: { on in
                    enabled = on
                    model.mcpEnabled = on
                }))
            }
            if enabled {
                if app.servers.isEmpty, app.errors.isEmpty {
                    Text("No app servers yet.").font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
                }
                ForEach(app.servers, id: \.key) { row($0, trusted: true) }
                errors(app.errors, file: "mcp.json")
                if let project {
                    Text("Project: \(project.root.lastPathComponent)").font(.mgCallout).padding(.top, 4)
                    ForEach(project.file.servers, id: \.key) { row($0, trusted: trusted) }
                    errors(project.file.errors, file: ".mcp.json")
                    if project.file.servers.isEmpty, project.file.errors.isEmpty {
                        Text("This project has no MCP servers.").font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
                    }
                }
                HStack(spacing: 8) {
                    Button("Open mcp.json") { model.openMCPFile(MCPConfig.appFile) }.buttonStyle(.mg(.bordered))
                    if let project, !trusted {
                        Button("Trust Project") {
                            model.mcpTrust.trust(project.root)
                            tick += 1
                        }
                        .buttonStyle(.mg(.bordered))
                        .mgHelp("Let this project's MCP servers run: they can run programs on this Mac")
                    }
                }
            }
            Text("MCP servers give agents more tools. App servers (mcp.json) are for every agent chat; a project's .mcp.json is for its coding chats once you trust it. Tools from MCP servers ask before running, like commands.")
                .font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
        }
        .task {
            while !Task.isCancelled {
                status = await model.mcpHub.status
                try? await Task.sleep(for: .seconds(1))
            }
        }
        .onAppear {
            enabled = model.mcpEnabled
            disabled = model.mcpDisabled
        }
    }

    /// The front chat's project, when it is a coding chat.
    private var projectRoot: URL? {
        guard let doc = model.activeChat, doc.isCoding else { return nil }
        return doc.projectURL
    }

    @ViewBuilder private func errors(_ errors: [String: String], file: String) -> some View {
        ForEach(errors.keys.sorted(), id: \.self) { name in
            Text("\(file): \(name == "(file)" ? "" : name + ": ")\(errors[name] ?? "")")
                .font(.mgFootnote).foregroundStyle(MG.destructive).textSelection(.enabled)
        }
    }

    private func row(_ s: MCPServerConfig, trusted: Bool) -> some View {
        let (text, color) = describe(s, trusted: trusted)
        return HStack(spacing: 8) {
            Toggle("", isOn: Binding(get: { !disabled.contains(s.name) }, set: { on in
                if on { disabled.remove(s.name) } else { disabled.insert(s.name) }
                model.mcpDisabled = disabled
            }))
            .labelsHidden()
            Text(s.name).font(.mgCallout)
            Text(s.scope == .app ? "App" : "Project").font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
            Circle().fill(color).frame(width: 8, height: 8)
            Text(text).font(.mgFootnote).foregroundStyle(MG.secondaryLabel).lineLimit(2).textSelection(.enabled)
            Spacer(minLength: 0)
            Button("Reconnect") { Task { await model.mcpHub.reconnect(s.key) } }
                .buttonStyle(.mg(.bordered)).controlSize(.small)
                .disabled(!trusted || disabled.contains(s.name))
        }
    }

    private func describe(_ s: MCPServerConfig, trusted: Bool) -> (String, Color) {
        if !trusted { return ("Not trusted", MG.warning) }
        switch status[s.key] {
        case .connected(let n)?: return ("Connected · \(n) \(n == 1 ? "tool" : "tools")", MG.success)
        case .failed(let why)?: return (why, MG.destructive)
        case .starting?: return ("Starting…", MG.warning)
        case nil: return ("Not started", MG.secondaryLabel)
        }
    }
}
