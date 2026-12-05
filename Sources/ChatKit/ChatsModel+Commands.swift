import Agent
import Foundation
import LLMClient

/// Slash commands that the app answers itself: the answer is a notice in the chat, never sent to the model.
extension ChatsModel {
    typealias ChatCommand = (name: String, detail: String)

    /// The app commands that work in every chat.
    static let universalCommands: [ChatCommand] = [
        ("help", "List the commands and skills of this chat"),
        ("clear", "Start a new chat like this one"),
        ("model", "Show or switch the model"),
        ("effort", "Show or set the thinking effort"),
    ]

    /// The commands (beyond /compact, /memory, /schedule) that apply to this chat, with one-line details.
    func commands(for doc: ChatDocument) -> [ChatCommand] {
        var out = Self.universalCommands
        guard doc.agentKind != nil else { return out }
        if doc.isCoding { out.append(("agents", "List the subagent types the agent can start")) }
        out += [("mcp", "Show the MCP servers and their status"),
                ("hooks", "Show the hooks that run in this chat"),
                ("skills", "List this chat's skills")]
        return out
    }

    /// Appends a local notice to the chat and saves it.
    func postNotice(_ text: String, in doc: ChatDocument) {
        var t = ChatTurn(role: .assistant, text: "")
        t.notice = text
        doc.transcript.append(t)
        saveChat(doc)
    }

    /// Runs the draft when it is an app command; true when it was handled.
    func runCommand(_ text: String, in doc: ChatDocument) -> Bool {
        guard text.hasPrefix("/") else { return false }
        let body = text.dropFirst()
        let name = String(body.prefix { !$0.isWhitespace }).lowercased()
        let args = body.dropFirst(name.count).trimmingCharacters(in: .whitespacesAndNewlines)
        guard commands(for: doc).contains(where: { $0.name == name }) else { return false }
        switch name {
        case "help": postNotice(helpText(doc), in: doc)
        case "clear": clear(doc)
        case "model": modelCommand(args, doc)
        case "effort": effortCommand(args, doc)
        case "agents": postNotice(agentsText(doc), in: doc)
        case "mcp": mcpCommand(doc)
        case "hooks": postNotice(hooksText(doc), in: doc)
        case "skills": postNotice(skillsText(doc), in: doc)
        default: return false
        }
        return true
    }

    // MARK: help, clear

    private func helpText(_ doc: ChatDocument) -> String {
        var lines = ["Commands:"]
        let fixed: [ChatCommand] = [("compact", "Summarize the conversation to free up context")]
            + (memoryStore(for: doc) != nil ? [("memory", "Show and edit what the agent remembers")] : [])
            + (doc.isCoding || doc.isStudio ? [("schedule", "Send a prompt into this chat on a timer")] : [])
        let all = fixed + commands(for: doc)
        let width = all.map(\.name.count).max() ?? 0
        for c in all { lines.append("  /" + c.name.padding(toLength: width, withPad: " ", startingAt: 0) + "  " + c.detail) }
        if let kind = doc.agentKind {
            let names = loadSkills(root: doc.projectURL, agent: kind).filter(\.userInvocable).map { "/" + $0.name }
            if !names.isEmpty { lines.append(""); lines.append("Skills: " + names.joined(separator: ", ")) }
        }
        return lines.joined(separator: "\n")
    }

    private func clear(_ doc: ChatDocument) {
        if doc.isStudio || doc.isObject3D || doc.isPrompt || doc.isGraphHelper {
            let what = doc.isStudio ? "Studio agent chat" : doc.isObject3D ? "object chat" : doc.isPrompt ? "prompt chat" : "graph helper chat"
            postNotice("Use the chat list's New button for a fresh \(what).", in: doc)
            return
        }
        let key = doc.modelKey
        let fresh: ChatDocument
        if let root = doc.projectURL {
            fresh = newCodingChat(project: root, model: key)
            fresh.mode = doc.mode
        } else {
            fresh = newChat(model: key)
        }
        openChat(fresh.id)
    }

    // MARK: model, effort

    private func modelCommand(_ args: String, _ doc: ChatDocument) {
        let installed = llm.models.map { (key: LLMKey(serverID: $0.server.id, modelID: $0.model.id), model: $0.model) }
        func line(_ m: LLMModel) -> String { "  \(m.name) — \(m.id) (\(m.gpuLabel))" }
        let current = doc.modelKey.flatMap { llm.model($0) }
        if args.isEmpty {
            var lines = ["Model: " + (current.map { "\($0.name) — \($0.id)" } ?? "none chosen"), "Installed models:"]
            lines += installed.isEmpty ? ["  none"] : installed.map { line($0.model) }
            lines.append("Switch with /model <name>.")
            postNotice(lines.joined(separator: "\n"), in: doc)
            return
        }
        let q = args.lowercased()
        var found = installed.filter { $0.model.id.lowercased() == q || $0.model.name.lowercased() == q }
        if found.isEmpty { found = installed.filter { $0.model.id.lowercased().hasPrefix(q) || $0.model.name.lowercased().hasPrefix(q) } }
        if found.isEmpty { found = installed.filter { $0.model.id.lowercased().contains(q) || $0.model.name.lowercased().contains(q) } }
        if found.count == 1, let m = found.first {
            setModel(m.key, for: doc)
            postNotice("Model: \(m.model.name)", in: doc)
        } else if found.isEmpty {
            postNotice("No installed model matches \"\(args)\". Installed:\n" + installed.map { line($0.model) }.joined(separator: "\n"), in: doc)
        } else {
            postNotice("\"\(args)\" matches several models:\n" + found.map { line($0.model) }.joined(separator: "\n"), in: doc)
        }
    }

    private func effortCommand(_ args: String, _ doc: ChatDocument) {
        let efforts = doc.modelKey.flatMap { llm.model($0)?.efforts } ?? []
        let takes = efforts.isEmpty ? "This model's thinking can't be controlled." : "This model takes: " + (efforts + ["default"]).joined(separator: ", ") + "."
        if args.isEmpty {
            postNotice("Thinking effort: \(doc.reasoningEffort ?? "Default"). \(takes)", in: doc)
            return
        }
        let q = args.lowercased()
        if q == "default" {
            doc.reasoningEffort = nil
            postNotice("Thinking effort: Default", in: doc)
        } else if let e = efforts.first(where: { $0.lowercased() == q }) {
            doc.reasoningEffort = e
            postNotice("Thinking effort: \(e)", in: doc)
        } else {
            postNotice("\"\(args)\" isn't a level of this model. \(takes)", in: doc)
        }
    }

    // MARK: agents, mcp, hooks, skills

    private func agentsText(_ doc: ChatDocument) -> String {
        let defs = SubagentTypes.load(root: doc.projectURL)
        guard !defs.isEmpty else { return "No subagent types." }
        return "Subagent types:\n" + defs.map {
            "  \($0.name) (\($0.mode.rawValue), \($0.source.rawValue)) — " + $0.description.replacingOccurrences(of: "\n", with: " ")
        }.joined(separator: "\n")
    }

    private func mcpCommand(_ doc: ChatDocument) {
        guard mcpEnabled else { postNotice("MCP is turned off in Settings › MCP Servers.", in: doc); return }
        let s = mcpServers(for: doc)
        guard !s.usable.isEmpty || !s.untrusted.isEmpty || !s.errors.isEmpty else {
            postNotice("No MCP servers. Add them in Settings › MCP Servers.", in: doc)
            return
        }
        Task { @MainActor [weak self, weak doc] in
            guard let self, let doc else { return }
            let status = await self.mcpHub.status
            var lines = ["MCP servers:"]
            for c in s.usable {
                let st: String
                switch status[c.key] {
                case .connected(let n)?: st = "connected · \(n) tools"
                case .failed(let why)?: st = "failed: \(why)"
                case .starting?: st = "starting"
                case nil: st = "not started"
                }
                lines.append("  \(c.name) (\(c.scope.rawValue)) — \(st)")
            }
            for c in s.untrusted { lines.append("  \(c.name) (project) — not trusted — Settings › MCP Servers to trust") }
            for (file, why) in s.errors.sorted(by: { $0.key < $1.key }) { lines.append("  \(file): \(why)") }
            self.postNotice(lines.joined(separator: "\n"), in: doc)
        }
    }

    private func hooksText(_ doc: ChatDocument) -> String {
        guard hooksEnabled else { return "Hooks are turned off in Settings." }
        let root = doc.isCoding ? doc.projectURL : nil
        let trusted = root.map { hookTrust.isTrusted($0) }
        let loaded = HookSet.load(root: root, includeProject: trusted ?? false)
        var lines: [String] = []
        if loaded.hooks.isEmpty {
            lines.append("No hooks apply to this chat.")
        } else {
            lines.append("Hooks:")
            for h in loaded.hooks {
                lines.append("  \(h.event.rawValue)" + (h.matcher.isEmpty ? "" : " · \(h.matcher)") + " → \(h.command)  [\(HookSet.label(h.source))]")
            }
        }
        for (file, why) in loaded.errors.sorted(by: { $0.key < $1.key }) { lines.append("  \(file): \(why)") }
        if let trusted { lines.append("Project hooks: " + (trusted ? "trusted" : "not trusted (Settings › Coding Agent)")) }
        let recent = HookLog.shared.entries.suffix(5)
        if !recent.isEmpty {
            lines.append("Last runs:")
            for e in recent {
                lines.append("  \(e.event.rawValue) · \(e.command) → " + (e.timedOut ? "timed out" : "exit \(e.exitCode)") + String(format: " (%.1f s)", e.seconds))
            }
        }
        return lines.joined(separator: "\n")
    }

    private func skillsText(_ doc: ChatDocument) -> String {
        guard let kind = doc.agentKind else { return "" }
        let skills = loadSkills(root: doc.projectURL, agent: kind)
        var lines = skills.isEmpty ? ["No skills."] : ["Skills:"]
        for s in skills {
            lines.append("  \(s.userInvocable ? "/" : "")\(s.name) (\(s.source.rawValue)) — " + s.description.replacingOccurrences(of: "\n", with: " "))
        }
        lines.append("Add one in Settings › Coding Agent › New Skill….")
        return lines.joined(separator: "\n")
    }
}
