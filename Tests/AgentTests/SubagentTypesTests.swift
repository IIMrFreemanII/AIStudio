import Foundation
import Testing
@testable import Agent
@testable import LLMClient

struct SubagentTypesTests {
    private func folder() throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("agents-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    private func write(_ text: String, _ name: String, in dir: URL) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try text.write(to: dir.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }

    private func file(_ name: String, extra: String = "", body: String = "Do it.") -> String {
        "---\nname: \(name)\ndescription: Does \(name)\n\(extra)---\n\(body)\n"
    }

    @Test func parsesClaudeCodeFile() throws {
        let d = try #require(SubagentTypes.parse(file("fixer", extra: "tools: Read, Grep, Bash, Read\nmodel: sonnet\n", body: "Fix bugs."), source: .claude))
        #expect(d.name == "fixer" && d.prompt == "Fix bugs." && d.model == "sonnet" && d.source == .claude)
        #expect(d.tools == ["read_file", "search", "run_command"])
        #expect(d.mode == .edit)
    }

    @Test func modeFieldAndDefaults() throws {
        let read = try #require(SubagentTypes.parse(file("a", extra: "tools: Bash\nmode: read\n"), source: .project))
        #expect(read.mode == .read)
        let plain = try #require(SubagentTypes.parse(file("b", extra: "tools: Read, Glob\n"), source: .project))
        #expect(plain.mode == .read && plain.tools == ["read_file", "list_files"])
        let none = try #require(SubagentTypes.parse(file("c", extra: "effort: high\n"), source: .project))
        #expect(none.tools == nil && none.mode == .read && none.effort == "high")
    }

    @Test func rejectsMissingNameOrDescription() {
        #expect(SubagentTypes.parse("---\ndescription: x\n---\nbody", source: .project) == nil)
        #expect(SubagentTypes.parse("---\nname: x\n---\nbody", source: .project) == nil)
        #expect(SubagentTypes.parse("no frontmatter", source: .project) == nil)
    }

    @Test func inheritMeansNoModel() throws {
        let d = try #require(SubagentTypes.parse(file("a", extra: "model: inherit\n"), source: .project))
        #expect(d.model == nil)
    }

    @Test func loadOrderAndOverride() throws {
        let personal = try folder(), claudeUser = try folder(), root = try folder()
        try write(file("zeta"), "zeta.md", in: personal)
        try write(file("alpha"), "alpha.md", in: claudeUser)
        try write(file("alpha", body: "personal"), "alpha.md", in: personal)
        try write(file("reviewer", body: "project reviewer"), "r.md", in: root.appendingPathComponent(".aistudio/agents"))
        try write("not an agent", "notes.txt", in: personal)
        let defs = SubagentTypes.load(root: root, personal: personal, claudeUser: claudeUser)
        #expect(defs.map(\.name) == ["researcher", "reviewer", "implementer", "alpha", "zeta"])
        #expect(defs.first { $0.name == "alpha" }?.prompt == "personal")
        let reviewer = try #require(defs.first { $0.name == "reviewer" })
        #expect(reviewer.prompt == "project reviewer" && reviewer.source == .project)
        #expect(SubagentTypes.load(root: nil, personal: try folder(), claudeUser: try folder()) == SubagentTypes.builtIns)
    }

    @Test func promptSectionListsAgents() {
        let text = SubagentTypes.promptSection(SubagentTypes.builtIns + [AgentDefinition(name: "long", description: String(repeating: "x", count: 300), prompt: "p")])
        #expect(text.hasPrefix("# Subagents"))
        #expect(text.contains("- researcher (read): Answers a research question"))
        #expect(text.contains("- implementer (edit): Makes a self-contained change"))
        let long = text.split(separator: "\n").first { $0.hasPrefix("- long") }!
        #expect(long.count < 230)
    }
}

struct TaskToolAgentsTests {
    private func args(_ agent: String?, _ extra: [String: Any] = [:]) -> ToolArgs {
        var a: [String: Any] = ["description": "look", "prompt": "find it"]
        if let agent { a["agent"] = agent }
        for (k, v) in extra { a[k] = v }
        return ToolArgs(a)
    }

    private func system(_ model: ScriptedModel) -> String { model.requests.first?.messages.first?.text ?? "" }

    @Test func unknownAgentFailsPreview() throws {
        let tool = TaskTool(client: ScriptedModel([]), model: "m")
        let ctx = ToolContext(root: try tempProject())
        #expect(throws: ToolError.self) { try tool.preview(args("nope"), ctx) }
        #expect(try tool.preview(args(nil), ctx).title == "Task: look")
        #expect(try tool.preview(args("reviewer"), ctx).title.hasPrefix("Task (reviewer): "))
        #expect(try tool.preview(args("reviewer"), ctx).effect == nil)
    }

    @Test func schemaListsAgents() throws {
        let json = String(decoding: try JSONEncoder().encode(TaskTool(client: ScriptedModel([]), model: "m").parameters), as: UTF8.self)
        #expect(json.contains("\"agent\"") && json.contains("implementer"))
    }

    @Test func researcherUsesDefinitionPrompt() async throws {
        let model = ScriptedModel([[.content("report")]])
        let def = AgentDefinition(name: "researcher", description: "d", prompt: "UNIQUE-PROMPT-TEXT")
        let tool = TaskTool(client: model, model: "m", definitions: [def])
        let out = try await tool.run(args(nil), ToolContext(root: try tempProject()))
        #expect(out.text == "report")
        #expect(system(model).contains("research subagent") && system(model).contains("UNIQUE-PROMPT-TEXT"))
    }

    @Test func definitionToolsNarrowTheSet() async throws {
        let model = ScriptedModel([[.content("ok")]])
        let tool = TaskTool(client: model, model: "m")
        _ = try await tool.run(args("reviewer"), ToolContext(root: try tempProject()))
        #expect(Set(model.requests.first?.tools.map(\.name) ?? []) == ["read_file", "list_files", "search", "git_diff"])
    }

    @Test func definitionModelGoesToItsClient() async throws {
        let chat = ScriptedModel([[.content("chat")]]), other = ScriptedModel([[.content("other")]])
        let def = AgentDefinition(name: "fast", description: "d", prompt: "p", model: "Small One", effort: "low")
        let tool = TaskTool(client: chat, model: "m", reasoningEffort: "high", definitions: [def],
                            resolveModel: { $0 == "Small One" ? (other, "small-1") : nil })
        let out = try await tool.run(args("fast"), ToolContext(root: try tempProject()))
        #expect(out.text == "other")
        #expect(chat.requests.isEmpty && other.requests.first?.model == "small-1")
        #expect(other.requests.first?.reasoningEffort == "low")
    }

    @Test func unresolvableModelNotesAndFallsBack() async throws {
        let chat = ScriptedModel([[.content("chat")]])
        let def = AgentDefinition(name: "fast", description: "d", prompt: "p", model: "ghost")
        let tool = TaskTool(client: chat, model: "m", definitions: [def], resolveModel: { _ in nil })
        let out = try await tool.run(args("fast"), ToolContext(root: try tempProject()))
        #expect(out.text == "(Model ghost isn't available here; used the chat's subagent model.)\nchat")
        #expect(chat.requests.first?.model == "m")
    }

    @Test func editAgentUsesRunnerAndExecuteEffect() async throws {
        let chat = ScriptedModel([])
        let runner: TaskTool.EditRunner = { def, prompt, effort, _, model, _ in
            ToolOutput("edited by \(def.name): \(prompt) [\(effort ?? "-")/\(model)]")
        }
        let tool = TaskTool(client: chat, model: "m", definitions: SubagentTypes.builtIns, editRunner: runner)
        let ctx = ToolContext(root: try tempProject())
        let preview = try tool.preview(args("implementer"), ctx)
        #expect(preview.effect == .execute && preview.kind == .run)
        let out = try await tool.run(args("implementer", ["effort": "low"]), ctx)
        #expect(out.text == "edited by implementer: find it [low/m]" && !out.isError)
        #expect(chat.requests.isEmpty)
    }

    @Test func editAgentWithoutRunnerErrors() async throws {
        let tool = TaskTool(client: ScriptedModel([]), model: "m")
        let out = try await tool.run(args("implementer"), ToolContext(root: try tempProject()))
        #expect(out.isError && out.text == "Edit subagents can't run here.")
    }

    @Test func loopHonoursPreviewEffect() async throws {
        let model = ScriptedModel([[.toolCall(index: 0, id: "c1", name: "probe", arguments: "{}")], [.content("done")]])
        var config = AgentConfig(model: "m", tools: [ProbeTool()])
        config.mode = .plan
        let rec = Recorder()
        _ = try await AgentLoop.run(client: model, messages: [.user("go")], config: config,
                                    context: ToolContext(root: try tempProject()), ask: { _ in .allow }, events: { rec.add($0) })
        #expect(rec.events.contains("end denied"))
        #expect(!ProbeTool.ran.value)
    }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var v = false
    func set() { lock.withLock { v = true } }
    var value: Bool { lock.withLock { v } }
}

/// A read tool whose preview says the call executes.
private struct ProbeTool: AgentTool {
    static let ran = Flag()
    let name = "probe"
    let description = "probe"
    var parameters: JSONValue { schema([:], required: []) }
    let effect = ToolEffect.read
    func preview(_ args: ToolArgs, _ ctx: ToolContext) throws -> ToolPreview {
        var p = ToolPreview(kind: .run, title: "Probe")
        p.effect = .execute
        return p
    }
    func run(_ args: ToolArgs, _ ctx: ToolContext) async throws -> ToolOutput {
        Self.ran.set()
        return ToolOutput("ran")
    }
}
