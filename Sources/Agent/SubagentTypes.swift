import Foundation

/// A kind of subagent the `task` tool can start: its own instructions, tools, model and effort (Claude Code's
/// `.claude/agents/*.md`, plus AIStudio's `effort` and `mode`).
public struct AgentDefinition: Equatable, Sendable {
    public enum Mode: String, Sendable { case read, edit }
    public enum Source: String, Sendable { case builtIn, claudeUser, personal, claude, project }
    public var name: String
    public var description: String
    /// The body: the subagent's own instructions.
    public var prompt: String
    /// Our tool names; nil is the mode's default set.
    public var tools: [String]?
    public var mode: Mode
    /// nil or "inherit": the chat's subagent model.
    public var model: String?
    public var effort: String?
    public var source: Source

    public init(name: String, description: String, prompt: String, tools: [String]? = nil, mode: Mode = .read,
                model: String? = nil, effort: String? = nil, source: Source = .builtIn) {
        self.name = name
        self.description = description
        self.prompt = prompt
        self.tools = tools
        self.mode = mode
        self.model = model
        self.effort = effort
        self.source = source
    }
}

public enum SubagentTypes {
    public static let builtIns: [AgentDefinition] = [
        AgentDefinition(
            name: "researcher",
            description: "Answers a research question by reading and searching the project (read-only). Use it for broad searches so file contents don't fill this chat.",
            prompt: "You answer one research question about the project. Search and read only what the question needs, starting with the most specific search you can make. Report what you found with file paths and line numbers, and say plainly what you could not find.",
            mode: .read),
        AgentDefinition(
            name: "reviewer",
            description: "Reviews changes for real bugs, checks each finding against the code, and reports them most severe first (read-only).",
            prompt: "You review code for real bugs. Review the current changes (git_diff) unless the task names something else. Before you report a finding, read the code around it and check that it holds. Report findings most severe first, each with file:line, what goes wrong and a concrete case that fails. Don't list style nits or guesses. If you find nothing, say so plainly.",
            tools: ["read_file", "list_files", "search", "git_diff"], mode: .read),
        AgentDefinition(
            name: "implementer",
            description: "Makes a self-contained change in its own git worktree and branch, runs the checks and commits there; the branch is merged later.",
            prompt: "You make the change the task describes, and nothing beyond it. You work in your own git worktree and branch. Read the code you are changing first, make the smallest change that does the job, then run the project's checks (build, tests) that cover it and fix what fails. Commit your work on this branch. Report what you changed, the branch, and what you verified or couldn't verify.",
            mode: .edit),
    ]

    /// ~/Library/Application Support/AIStudio/agents
    public static var personalFolder: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("AIStudio/agents", isDirectory: true)
    }

    /// ~/.claude/agents (Claude Code's personal agents)
    public static var claudeUserFolder: URL {
        URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".claude/agents", isDirectory: true)
    }

    /// Claude Code's tool names and ours.
    public static let claudeToolNames: [String: String] = [
        "Read": "read_file", "Grep": "search", "Glob": "list_files", "LS": "list_files", "Bash": "run_command",
        "Edit": "edit_file", "MultiEdit": "multi_edit", "Write": "write_file", "WebFetch": "web_fetch",
        "WebSearch": "web_search", "TodoWrite": "todo_write",
    ]

    /// Where agents are looked for, in order: ~/.claude/agents, personal, the project's `.claude/agents` and
    /// `.aistudio/agents`.
    public static func folders(root: URL?, personal: URL = personalFolder,
                               claudeUser: URL = claudeUserFolder) -> [(url: URL, source: AgentDefinition.Source)] {
        var out: [(url: URL, source: AgentDefinition.Source)] = [(claudeUser, .claudeUser), (personal, .personal)]
        if let root {
            out.append((root.appendingPathComponent(".claude/agents", isDirectory: true), .claude))
            out.append((root.appendingPathComponent(".aistudio/agents", isDirectory: true), .project))
        }
        return out
    }

    /// The built-ins, then every agent file found; a later definition replaces an earlier one of the same name.
    /// Built-ins keep their order, the rest follow by name.
    public static func load(root: URL?, personal: URL = personalFolder,
                            claudeUser: URL = claudeUserFolder) -> [AgentDefinition] {
        let fm = FileManager.default
        var byName: [String: AgentDefinition] = [:]
        for d in builtIns { byName[d.name] = d }
        for (folder, source) in folders(root: root, personal: personal, claudeUser: claudeUser) {
            let files = ((try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil,
                                                      options: [.skipsHiddenFiles])) ?? [])
                .filter { $0.pathExtension.lowercased() == "md" }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
            for file in files {
                guard let data = fm.contents(atPath: file.path), let text = String(data: data, encoding: .utf8),
                      let def = parse(text, source: source) else { continue }
                byName[def.name] = def
            }
        }
        let order = builtIns.map(\.name)
        let first = order.compactMap { byName[$0] }
        let rest = byName.values.filter { !order.contains($0.name) }.sorted { $0.name < $1.name }
        return first + rest
    }

    /// An agent file: frontmatter (`name`, `description`, optional `tools`, `model`, `effort`, `mode`), then the
    /// prompt. Nil without a name or description.
    public static func parse(_ text: String, source: AgentDefinition.Source) -> AgentDefinition? {
        guard let (fields, body) = Frontmatter.parse(text),
              let name = fields["name"], !name.isEmpty,
              let description = fields["description"], !description.isEmpty else { return nil }
        var tools: [String]?
        if let list = fields["tools"] {
            var seen = Set<String>()
            let names = list.split(whereSeparator: { $0 == "," || $0 == "[" || $0 == "]" })
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
                .map { claudeToolNames[$0] ?? $0 }
                .filter { seen.insert($0).inserted }
            if !names.isEmpty { tools = names }
        }
        let mode: AgentDefinition.Mode
        if let m = fields["mode"].flatMap({ AgentDefinition.Mode(rawValue: $0.lowercased()) }) {
            mode = m
        } else {
            let editing: Set<String> = ["edit_file", "multi_edit", "write_file", "run_command", "diagnostics"]
            mode = (tools ?? []).contains(where: editing.contains) ? .edit : .read
        }
        var model = fields["model"].map { $0.trimmingCharacters(in: .whitespaces) }
        if model == "" || model?.lowercased() == "inherit" { model = nil }
        let effort = fields["effort"].flatMap { $0.isEmpty ? nil : $0 }
        return AgentDefinition(name: name, description: description, prompt: body, tools: tools, mode: mode,
                               model: model, effort: effort, source: source)
    }

    /// The system prompt's list of subagents.
    public static func promptSection(_ defs: [AgentDefinition]) -> String {
        let header = "# Subagents\n\nThe task tool hands work to a subagent with its own conversation; only its report comes back. "
            + "Pass agent: <name> (default researcher). Read agents only read; edit agents work in their own git worktree and branch and commit there.\n"
        let lines = defs.map { d -> String in
            var text = d.description.replacingOccurrences(of: "\n", with: " ")
            if text.count > 200 { text = String(text.prefix(199)) + "…" }
            return "\n- \(d.name) (\(d.mode.rawValue)): \(text)"
        }
        return header + lines.joined()
    }
}
