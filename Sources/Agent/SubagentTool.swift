import Foundation
import LLMClient

/// Hands a task to a subagent of a chosen type with its own conversation; only its report comes back. Read agents
/// only read; edit agents work in their own git worktree and branch.
public struct TaskTool: AgentTool {
    public typealias ModelResolver = @Sendable (String) -> (client: any ChatStreaming, model: String)?
    public typealias EditRunner = @Sendable (_ def: AgentDefinition, _ prompt: String, _ effort: String?,
                                             _ client: any ChatStreaming, _ model: String, _ ctx: ToolContext) async throws -> ToolOutput

    let client: any ChatStreaming
    let model: String
    let tools: [any AgentTool]
    let reasoningEffort: String?
    let inlineThinking: Bool
    let definitions: [AgentDefinition]
    let resolveModel: ModelResolver?
    let editRunner: EditRunner?

    public init(client: any ChatStreaming, model: String, tools: [any AgentTool] = TaskTool.defaultTools,
                reasoningEffort: String? = nil, inlineThinking: Bool = false,
                definitions: [AgentDefinition] = SubagentTypes.builtIns, resolveModel: ModelResolver? = nil,
                editRunner: EditRunner? = nil) {
        self.definitions = definitions
        self.resolveModel = resolveModel
        self.editRunner = editRunner
        self.client = client
        self.model = model
        self.tools = tools
        self.reasoningEffort = reasoningEffort
        self.inlineThinking = inlineThinking
    }

    public static var defaultTools: [any AgentTool] { [ReadFileTool(), ListFilesTool(), SearchTool(), GitDiffTool()] }

    public let name = "task"
    public let description = "Hand a self-contained task to a subagent that works on its own and reports back. The default, researcher, reads and searches (read-only): use it for broad searches across many files, so their contents don't fill this conversation. Other agents review changes or make a change in their own git worktree and branch (agent: <name>). Its prompt must be complete: it doesn't see this conversation. Several task calls in one message run at the same time."
    public var parameters: JSONValue {
        let names = definitions.map(\.name)
        return schema(["description": ("string", "A 3–6 word label"), "prompt": ("string", "The full task for the subagent"),
                "effort": ("string", "Thinking effort for the subagent: 'low' for quick lookups, 'high' for hard analysis; models with on/off thinking take 'off'/'on'. Default: this chat's.")],
               required: ["description", "prompt"],
               extra: ["agent": .object(["type": .string("string"), "enum": .array(names.map(JSONValue.string)),
                                         "description": .string("Which subagent: \(names.joined(separator: ", ")), default researcher")])])
    }
    public let effect = ToolEffect.read

    private func definition(_ args: ToolArgs) throws -> AgentDefinition {
        let name = args.string("agent")?.trimmingCharacters(in: .whitespaces).nilIfEmpty ?? "researcher"
        guard let def = definitions.first(where: { $0.name == name }) else {
            throw ToolError("no subagent named \(name); the subagents are: \(definitions.map(\.name).joined(separator: ", "))")
        }
        return def
    }

    public func preview(_ args: ToolArgs, _ ctx: ToolContext) throws -> ToolPreview {
        let def = try definition(args)
        let label = try args.required("description")
        let title = def.name == "researcher" ? "Task: \(label)" : "Task (\(def.name)): \(label)"
        // An edit agent changes files and runs commands: it is decided like a command, not like a read.
        var p = ToolPreview(kind: def.mode == .edit ? .run : .read, title: title, detail: try args.required("prompt"))
        if def.mode == .edit { p.effect = .execute }
        return p
    }

    static func systemPrompt(root: URL, codeGraph: Bool = false) -> String {
        let day = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withFullDate])
        return "You are a research subagent working in the project at \(root.path) on the user's Mac. Answer the task below using the read-only tools (git_diff shows what changed); you can't edit files, run commands or ask the user. Finish with a concise report of what you found, with file paths and line numbers.\nToday: \(day)" + (codeGraph ? "\nUse code_graph first to locate code (it returns file:line), then read only those lines." : "")
    }

    public func run(_ args: ToolArgs, _ ctx: ToolContext) async throws -> ToolOutput {
        let parent = ctx.callID
        let prompt = try args.required("prompt")
        let def = try definition(args)
        var client = self.client
        var model = self.model
        var note = ""
        if let wanted = def.model {
            if let found = resolveModel?(wanted) {
                client = found.client
                model = found.model
            } else {
                note = "(Model \(wanted) isn't available here; used the chat's subagent model.)\n"
            }
        }
        let effort = args.string("effort") ?? def.effort ?? reasoningEffort
        if def.mode == .edit {
            guard let editRunner else { return ToolOutput("Edit subagents can't run here.", isError: true) }
            var out = try await editRunner(def, prompt, effort, client, model, ctx)
            out.text = note + out.text
            return out
        }
        let tools = def.tools.map { allowed in self.tools.filter { allowed.contains($0.name) } }.flatMap { $0.isEmpty ? nil : $0 } ?? self.tools
        let sub = ToolContext(root: ctx.root)
        sub.readRoots = ctx.readRoots
        sub.sandbox = ctx.sandbox
        var config = AgentConfig(model: model, tools: tools, mode: .plan)
        config.maxSteps = 30
        config.logLabel = "subagent"
        config.reasoningEffort = effort
        config.inlineThinking = inlineThinking
        let onOutput = ctx.onOutput
        let last = LastText()
        let steps = StepList()
        let outcome = try await AgentLoop.run(
            client: client, messages: [.system(TaskTool.systemPrompt(root: ctx.root, codeGraph: tools.contains { $0.name == "code_graph" }) + "\n\n" + def.prompt), .user(prompt)], config: config,
            context: sub, ask: { _ in .deny },
            events: { e in
                switch e {
                case .toolStarted(_, let preview):
                    steps.add("• \(preview.title)")
                    onOutput?(parent, "• \(preview.title)\n")
                case .assistantFinished(let content, _, _): last.set(content)
                default: break
                }
            })
        var final = last.value
        if outcome == .stepLimit { final += "\n(The subagent stopped after 30 steps.)" }
        let done = steps.values
        return ToolOutput(note + clip(final.isEmpty ? "(The subagent returned nothing.)" : final, max: 20_000),
                          detail: done.isEmpty ? nil : done.joined(separator: "\n"))
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

private final class LastText: @unchecked Sendable {
    private let lock = NSLock()
    private var text = ""
    func set(_ s: String) { if !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { lock.withLock { text = s } } }
    var value: String { lock.withLock { text } }
}

/// The step titles a subagent's calls have sent so far, written from its event callback.
private final class StepList: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [String] = []
    func add(_ s: String) { lock.withLock { list.append(s) } }
    var values: [String] { lock.withLock { list } }
}
