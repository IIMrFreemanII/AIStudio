import Foundation
import Testing
@testable import Agent
@testable import LLMClient

private func write(_ text: String, to url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try text.write(to: url, atomically: true, encoding: .utf8)
}

private func settings(_ event: String, matcher: String = "", command: String, timeout: Double? = nil) -> String {
    let esc = command.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    let t = timeout.map { ", \"timeout\": \($0)" } ?? ""
    return "{\"model\": \"x\", \"hooks\": {\"\(event)\": [{\"matcher\": \"\(matcher)\", \"hooks\": [{\"type\": \"command\", \"command\": \"\(esc)\"\(t)}]}]}}"
}

private func hook(_ event: HookEvent, _ matcher: String = "", _ command: String, timeout: Double = 60) -> HookCommand {
    HookCommand(event: event, matcher: matcher, command: command, timeout: timeout, source: URL(fileURLWithPath: "/x"))
}

private func result(_ code: Int32, out: String = "", err: String = "") -> HookResult {
    HookResult(command: hook(.preToolUse, "", "x"), exitCode: code, stdout: out, stderr: err, timedOut: false, seconds: 0)
}

struct HookConfigTests {
    @Test func parsesAndMergesFiles() throws {
        let root = try tempProject()
        try write(settings("PreToolUse", matcher: "Bash", command: "echo a", timeout: 5), to: root.appendingPathComponent(".claude/settings.json"))
        try write(settings("Stop", command: "echo b"), to: root.appendingPathComponent(".claude/settings.local.json"))
        try write("{\"hooks\": {\"Unknown\": [{\"hooks\": [{\"type\": \"command\", \"command\": \"x\"}]}], \"SessionStart\": [{\"hooks\": [{\"type\": \"prompt\", \"command\": \"x\"}, {\"type\": \"command\", \"command\": \"echo c\"}]}]}}",
              to: root.appendingPathComponent(".aistudio/settings.json"))
        let app = root.appendingPathComponent("app/settings.json")
        try write(settings("UserPromptSubmit", command: "echo d"), to: app)
        let (hooks, errors) = HookSet.load(root: root, app: app, includeProject: true)
        #expect(errors.isEmpty)
        #expect(hooks.map(\.command) == ["echo a", "echo b", "echo c", "echo d"])
        #expect(hooks[0].timeout == 5 && hooks[0].matcher == "Bash" && hooks[1].timeout == 60)
        let appOnly = HookSet.load(root: root, app: app, includeProject: false)
        #expect(appOnly.hooks.map(\.command) == ["echo d"])
    }

    @Test func reportsBrokenFiles() throws {
        let root = try tempProject()
        try write("{nope", to: root.appendingPathComponent(".claude/settings.json"))
        let (hooks, errors) = HookSet.load(root: root, app: root.appendingPathComponent("none.json"), includeProject: true)
        #expect(hooks.isEmpty && errors.count == 1)
    }

    @Test func matchers() {
        let set = HookSet(commands: [
            hook(.preToolUse, "Bash", "bash"), hook(.preToolUse, "Edit|Write", "edits"), hook(.preToolUse, "*", "all"),
            hook(.preToolUse, "", "empty"), hook(.preToolUse, "read_file", "ours"), hook(.preToolUse, "[", "broken"),
            hook(.stop, "Nope", "stop"),
        ])
        func names(_ tool: String) -> [String] { set.matching(.preToolUse, tool: tool).map(\.command) }
        #expect(names("run_command") == ["bash", "all", "empty"])
        #expect(names("edit_file") == ["edits", "all", "empty"])
        #expect(names("write_file") == ["edits", "all", "empty"])
        #expect(names("read_file") == ["all", "empty", "ours"])
        #expect(names("Bash") == ["bash", "all", "empty"])
        #expect(names("bash_extra").contains("bash") == false)
        #expect(names("[") == ["all", "empty", "broken"])
        #expect(set.matching(.postToolUse, tool: "x").isEmpty)
        // Matchers don't apply to the other events.
        #expect(set.matching(.stop, tool: nil).map(\.command) == ["stop"])
    }

    @Test func trust() throws {
        let suite = "hooks-trust-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let t = HookTrust(defaults: defaults)
        let root = try tempProject()
        #expect(t.isTrusted(root))  // no hook files
        let file = root.appendingPathComponent(".claude/settings.json")
        try write("{\"permissions\": {}}", to: file)
        #expect(t.isTrusted(root))  // a file without hooks
        try write(settings("Stop", command: "echo hi"), to: file)
        #expect(!t.isTrusted(root))
        t.trust(root)
        #expect(t.isTrusted(root))
        try write(settings("Stop", command: "echo changed"), to: file)
        #expect(!t.isTrusted(root))
        t.trust(root)
        t.revoke(root)
        #expect(!t.isTrusted(root))
    }
}

struct HookRunnerTests {
    @Test func stdinHasTheJSONFields() async throws {
        let dir = try tempProject()
        let out = dir.appendingPathComponent("stdin.json")
        let env = dir.appendingPathComponent("env.txt")
        let set = HookSet(commands: [hook(.preToolUse, "Edit", "cat > '\(out.path)'; echo $CLAUDE_PROJECT_DIR $PWD > '\(env.path)'")],
                          root: dir, sessionID: "s1")
        let results = await set.run(.preToolUse, tool: "edit_file",
                                    input: ["tool_input": ["path": "a.txt", "old_string": "x"], "permission_mode": "ask"])
        #expect(results.count == 1 && results[0].exitCode == 0)
        let obj = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: out)) as? [String: Any])
        #expect(obj["session_id"] as? String == "s1")
        #expect(obj["hook_event_name"] as? String == "PreToolUse")
        #expect(obj["tool_name"] as? String == "Edit")
        #expect(obj["permission_mode"] as? String == "ask")
        #expect(obj["transcript_path"] as? String == "")
        #expect(obj["cwd"] as? String == dir.path)
        let ti = try #require(obj["tool_input"] as? [String: Any])
        #expect(ti["path"] as? String == "a.txt" && ti["file_path"] as? String == "a.txt")
        let envText = try String(contentsOf: env, encoding: .utf8)
        #expect(envText.contains(dir.path))
        // The log is shared with tests running at the same time: find this hook's entry.
        #expect(HookLog.shared.entries.contains { $0.event == .preToolUse && $0.command.contains(out.path) })
    }

    @Test func exitTwoBlocksWithStderr() async throws {
        let set = HookSet(commands: [hook(.preToolUse, "", "echo 'no way' >&2; exit 2")])
        let r = await set.run(.preToolUse, tool: "x", input: [:])
        #expect(r[0].exitCode == 2)
        let d = HookDecision.combine(r, event: .preToolUse)
        #expect(d.block == "no way")
        #expect(HookDecision.combine([result(2)], event: .stop).block == "Blocked by a hook.")
        #expect(HookDecision.combine([result(1, err: "boom")], event: .stop).block == nil)
    }

    @Test func jsonReplies() {
        func d(_ out: String, _ e: HookEvent = .preToolUse) -> HookDecision { HookDecision.combine([result(0, out: out)], event: e) }
        #expect(d("{\"decision\":\"block\",\"reason\":\"nope\"}").block == "nope")
        #expect(d("{\"decision\":\"approve\"}").permission == .allow)
        #expect(d("{\"hookSpecificOutput\":{\"permissionDecision\":\"allow\"}}").permission == .allow)
        #expect(d("{\"hookSpecificOutput\":{\"permissionDecision\":\"ask\"}}").permission == .ask)
        let deny = d("{\"hookSpecificOutput\":{\"permissionDecision\":\"deny\",\"permissionDecisionReason\":\"bad\"}}")
        #expect(deny.block == "bad")
        #expect(d("{\"hookSpecificOutput\":{\"additionalContext\":\"hello\"}}").context == "hello")
        #expect(d("plain text", .userPromptSubmit).context == "plain text")
        #expect(d("plain text", .sessionStart).context == "plain text")
        #expect(d("plain text", .preToolUse).context == nil)
        let stop = d("{\"continue\":false,\"stopReason\":\"enough\"}", .stop)
        #expect(stop.stopReason == "enough" && stop.block == "enough")
        // Several hooks: deny beats ask beats allow; contexts join.
        let many = HookDecision.combine([
            result(0, out: "{\"decision\":\"approve\"}"), result(0, out: "{\"hookSpecificOutput\":{\"permissionDecision\":\"ask\",\"additionalContext\":\"a\"}}"),
            result(0, out: "{\"hookSpecificOutput\":{\"additionalContext\":\"b\"}}"),
        ], event: .preToolUse)
        #expect(many.permission == .ask && many.block == nil && many.context == "a\n\nb")
        let mixed = HookDecision.combine([result(0, out: "{\"decision\":\"approve\"}"), result(2, err: "stop it")], event: .preToolUse)
        #expect(mixed.block == "stop it")
    }

    @Test func timeoutKillsTheCommand() async throws {
        let set = HookSet(commands: [hook(.stop, "", "sleep 5", timeout: 1)])
        let start = Date()
        let r = await set.run(.stop, input: [:])
        #expect(r[0].timedOut && r[0].exitCode == -1)
        #expect(Date().timeIntervalSince(start) < 4)
        #expect(HookDecision.combine(r, event: .stop).block == nil)
    }
}

/// A tool that counts its runs.
private final class CountingTool: AgentTool, @unchecked Sendable {
    let name: String
    let effect: ToolEffect
    private let lock = NSLock()
    private var _runs = 0
    var runs: Int { lock.withLock { _runs } }
    init(name: String = "run_command", effect: ToolEffect = .execute) { self.name = name; self.effect = effect }
    var description: String { "test" }
    var parameters: JSONValue { schema([:], required: []) }
    func preview(_ args: ToolArgs, _ ctx: ToolContext) throws -> ToolPreview {
        ToolPreview(kind: .command, title: "Run", command: "echo")
    }
    func run(_ args: ToolArgs, _ ctx: ToolContext) async throws -> ToolOutput {
        lock.withLock { _runs += 1 }
        return ToolOutput("tool output")
    }
}

struct HookLoopTests {
    private func run(_ model: ScriptedModel, tool: CountingTool, hooks: [HookCommand], mode: PermissionMode = .ask,
                     rec: Recorder = Recorder()) async throws -> (AgentOutcome, Recorder) {
        let ctx = ToolContext(root: try tempProject())
        ctx.hooks = HookSet(commands: hooks, root: ctx.root, sessionID: "t")
        let config = AgentConfig(model: "m", tools: [tool], mode: mode)
        let outcome = try await AgentLoop.run(client: model, messages: [.user("go")], config: config, context: ctx,
                                              ask: { r in rec.ask(r); return .allow }, events: { rec.add($0) })
        return (outcome, rec)
    }

    @Test func preToolUseExitTwoBlocksTheTool() async throws {
        let tool = CountingTool()
        let model = ScriptedModel([[call("run_command", [:])], [.content("ok")]])
        let (_, rec) = try await run(model, tool: tool, hooks: [hook(.preToolUse, "Bash", "echo 'not here' >&2; exit 2")])
        #expect(tool.runs == 0 && rec.asks.isEmpty)
        let toolMessage = try #require(model.requests[1].messages.last)
        #expect(toolMessage.text == "A hook blocked this call: not here")
        #expect(rec.events.contains("end denied"))
    }

    @Test func hookAllowSkipsTheAsk() async throws {
        let allow = "echo '{\"hookSpecificOutput\":{\"permissionDecision\":\"allow\"}}'"
        let tool = CountingTool()
        let (_, rec) = try await run(ScriptedModel([[call("run_command", [:])], [.content("ok")]]), tool: tool,
                                     hooks: [hook(.preToolUse, "", allow)])
        #expect(tool.runs == 1 && rec.asks.isEmpty)
        // Without the hook Ask mode asks.
        let tool2 = CountingTool()
        let (_, rec2) = try await run(ScriptedModel([[call("run_command", [:])], [.content("ok")]]), tool: tool2, hooks: [])
        #expect(tool2.runs == 1 && rec2.asks.count == 1)
    }

    @Test func hookAllowDoesNotOverridePlanMode() async throws {
        let allow = "echo '{\"decision\":\"approve\"}'"
        let tool = CountingTool()
        let (_, rec) = try await run(ScriptedModel([[call("run_command", [:])], [.content("ok")]]), tool: tool,
                                     hooks: [hook(.preToolUse, "", allow)], mode: .plan)
        #expect(tool.runs == 0 && rec.events.contains("end denied"))
    }

    @Test func hookAskForcesTheAsk() async throws {
        let ask = "echo '{\"hookSpecificOutput\":{\"permissionDecision\":\"ask\"}}'"
        let tool = CountingTool()
        let (_, rec) = try await run(ScriptedModel([[call("run_command", [:])], [.content("ok")]]), tool: tool,
                                     hooks: [hook(.preToolUse, "", ask)], mode: .bypass)
        #expect(tool.runs == 1 && rec.asks.count == 1)
    }

    @Test func postToolUseFeedbackIsAppended() async throws {
        let tool = CountingTool()
        let model = ScriptedModel([[call("run_command", [:])], [.content("ok")]])
        let hooks = [hook(.postToolUse, "Bash", "echo 'lint failed' >&2; exit 2"),
                     hook(.postToolUse, "Bash", "echo '{\"hookSpecificOutput\":{\"additionalContext\":\"extra note\"}}'")]
        _ = try await run(model, tool: tool, hooks: hooks, mode: .bypass)
        let text = try #require(model.requests[1].messages.last?.text)
        #expect(text == "tool output\n\nHook feedback: lint failed\n\nextra note")
    }

    @Test func stopHookContinuesAtMostThreeTimes() async throws {
        let dir = try tempProject()
        let log = dir.appendingPathComponent("stops.log")
        let cmd = "cat | python3 -c \"import sys,json; print(json.load(sys.stdin)['stop_hook_active'])\" >> '\(log.path)'; echo 'keep going' >&2; exit 2"
        let model = ScriptedModel([[.content("one")], [.content("two")], [.content("three")], [.content("four")], [.content("five")]])
        let (outcome, _) = try await run(model, tool: CountingTool(), hooks: [hook(.stop, "", cmd)])
        #expect(outcome == .finished)
        #expect(model.requests.count == 4)  // the first answer and three continuations
        #expect(model.requests[1].messages.last?.text == "A Stop hook says: keep going")
        let lines = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map(String.init)
        #expect(lines == ["False", "True", "True"])
    }

    @Test func continueFalseEndsTheRun() async throws {
        let tool = CountingTool()
        let model = ScriptedModel([[call("run_command", [:])], [.content("never")]])
        let (outcome, _) = try await run(model, tool: tool, hooks: [hook(.postToolUse, "", "echo '{\"continue\":false,\"stopReason\":\"done here\"}'")],
                                         mode: .bypass)
        #expect(outcome == .finished && model.requests.count == 1 && tool.runs == 1)
    }
}
