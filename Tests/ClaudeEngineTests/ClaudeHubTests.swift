import Foundation
import Synchronization
import Testing
@testable import ClaudeEngine
import LLMClient

/// The hub end to end against a fake `claude` (a Python script speaking stream-json and calling our MCP server).
@Suite(.serialized)
struct ClaudeHubTests {
    /// Writes the fake CLI and points `ClaudeCode` at it; returns the folder (its `starts.log` counts launches).
    static func installFake(token: String? = "test-token") throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("claude-fake-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let bin = dir.appendingPathComponent("claude")
        try fakeScript.write(to: bin, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.path)
        ClaudeCode.configure(ClaudeLaunch(binary: bin, configDir: dir.appendingPathComponent("cfg"),
                                          workDir: dir.appendingPathComponent("work"), token: { token }))
        return dir
    }

    static func starts(_ dir: URL) -> Int {
        ((try? String(contentsOf: dir.appendingPathComponent("cfg/starts.log"), encoding: .utf8)) ?? "")
            .split(separator: "\n").count
    }

    struct Step { var text = ""; var calls: [ToolCall] = []; var finish: String?; var usage: (Int, Int)? }

    static func run(_ request: ChatRequest) async throws -> Step {
        var step = Step()
        var calls: [Int: ToolCall] = [:]
        for try await e in ClaudeCode.stream(request) {
            switch e {
            case .content(let t): step.text += t
            case .toolCall(let i, let id, let name, let args):
                calls[i] = ToolCall(id: id ?? "", name: name ?? "", arguments: args)
            case .finish(let r): step.finish = r
            case .usage(let p, let c): step.usage = (p, c)
            default: break
            }
        }
        step.calls = calls.keys.sorted().compactMap { calls[$0] }
        return step
    }

    static let echoTool = ToolSpec(name: "echo", description: "Echo a message",
                                   parameters: .object(["type": .string("object"),
                                                        "properties": .object(["msg": .object(["type": .string("string")])])]))

    @Test func plainTurnStreamsText() async throws {
        let dir = try Self.installFake()
        defer { ClaudeCode.shutdown() }
        let step = try await Self.run(ChatRequest(model: "claude-haiku-5-5", messages: [.system("Be terse."), .user("hello")]))
        #expect(step.text == "Echo: hello")
        #expect(step.finish == "stop")
        #expect(step.usage?.0 == 12)
        #expect(step.usage?.1 == 3)
        #expect(Self.starts(dir) == 1)
    }

    @Test func toolStepParksUntilResultsThenContinues() async throws {
        let dir = try Self.installFake()
        defer { ClaudeCode.shutdown() }
        var messages: [ChatMessage] = [.system("You use tools."), .user("USE_TOOL please")]
        var request = ChatRequest(model: "claude-opus-5-5", messages: messages)
        request.tools = [Self.echoTool]
        let first = try await Self.run(request)
        #expect(first.text == "Reading.")
        #expect(first.finish == "tool_calls")
        #expect(first.calls.count == 1)
        #expect(first.calls.first?.name == "echo")
        #expect(first.calls.first.map { Session.canonical($0.arguments) } == #"{"msg":"hi"}"#)

        // The loop runs the tool and sends the result back.
        let call = try #require(first.calls.first)
        messages.append(ChatMessage(role: .assistant, parts: [.text(first.text)], toolCalls: [call]))
        messages.append(ChatMessage(role: .tool, parts: [.text("pong")], toolCallID: call.id))
        request.messages = messages
        let second = try await Self.run(request)
        #expect(second.text == "Tool said: pong")
        #expect(second.finish == "stop")

        // The next user turn goes to the same process.
        messages.append(.assistant(second.text))
        messages.append(.user("again"))
        request.messages = messages
        let third = try await Self.run(request)
        #expect(third.text == "Echo: again")
        #expect(Self.starts(dir) == 1)
        #expect(ClaudeHub.shared.sessionCount == 1)
    }

    @Test func promptTellsClaudeTheToolsFullNames() async throws {
        #expect(Session.toolNamesNote([]) == nil)
        let note = try #require(Session.toolNamesNote(["read_file", "run_command", "search"]))
        #expect(note.contains("mcp__aistudio__run_command") && note.contains("read_file, run_command, search"))

        // The prompt file the CLI is started with carries it.
        let dir = try Self.installFake()
        defer { ClaudeCode.shutdown() }
        var request = ChatRequest(model: "claude-opus-5-5", messages: [.system("You use tools."), .user("hello")])
        request.tools = [Self.echoTool]
        _ = try await Self.run(request)
        let prompts = dir.appendingPathComponent("cfg/prompts")
        let files = try FileManager.default.contentsOfDirectory(at: prompts, includingPropertiesForKeys: nil)
        let text = try String(contentsOf: try #require(files.first), encoding: .utf8)
        #expect(text.hasPrefix("You use tools."))
        #expect(text.contains("e.g. mcp__aistudio__echo"))
    }

    @Test func userMessageWhileToolsRunRidesWithTheResult() async throws {
        _ = try Self.installFake()
        defer { ClaudeCode.shutdown() }
        var messages: [ChatMessage] = [.system("s"), .user("USE_TOOL")]
        var request = ChatRequest(model: "claude-opus-5-5", messages: messages)
        request.tools = [Self.echoTool]
        let first = try await Self.run(request)
        let call = try #require(first.calls.first)
        messages.append(ChatMessage(role: .assistant, parts: [.text(first.text)], toolCalls: [call]))
        messages.append(ChatMessage(role: .tool, parts: [.text("pong")], toolCallID: call.id))
        messages.append(.user("stop soon"))
        request.messages = messages
        let second = try await Self.run(request)
        #expect(second.text.hasPrefix("Tool said: pong"))
        #expect(second.text.contains("stop soon"))
    }

    @Test func unknownHistoryStartsASeededSession() async throws {
        let dir = try Self.installFake()
        defer { ClaudeCode.shutdown() }
        let messages: [ChatMessage] = [.system("s"), .user("first"), .assistant("an answer"), .user("second")]
        let step = try await Self.run(ChatRequest(model: "claude-haiku-5-5", messages: messages))
        // The fake echoes the start of what it got: the transcript header.
        #expect(step.text.hasPrefix("Echo: [Earlier in this conversation"))
        #expect(Self.starts(dir) == 1)
    }

    @Test func authFailureSaysSignIn() async throws {
        _ = try Self.installFake()
        defer { ClaudeCode.shutdown() }
        await #expect(throws: ClaudeError.notSignedIn) {
            _ = try await Self.run(ChatRequest(model: "claude-haiku-5-5", messages: [.user("FAIL_AUTH")]))
        }
    }

    @Test func missingTokenSaysSignIn() async throws {
        _ = try Self.installFake(token: nil)
        defer { ClaudeCode.shutdown() }
        await #expect(throws: ClaudeError.notSignedIn) {
            _ = try await Self.run(ChatRequest(model: "claude-haiku-5-5", messages: [.user("hi")]))
        }
    }

    @Test func usageLimitIsReported() async throws {
        _ = try Self.installFake()
        defer { ClaudeCode.shutdown() }
        await #expect(throws: ClaudeError.usageLimit(resetsAt: Date(timeIntervalSince1970: 1_733_338_800))) {
            _ = try await Self.run(ChatRequest(model: "claude-haiku-5-5", messages: [.user("LIMIT")]))
        }
    }

    @Test func oldCLIIsRefusedBeforeStarting() async throws {
        let dir = try Self.installFake()
        let bin = dir.appendingPathComponent("claude")
        defer { ClaudeCode.shutdown(); ClaudeCode.recheckVersion() }
        ClaudeCode.noteVersion("2.1.261", for: bin)
        await #expect(throws: ClaudeError.outdated(found: "2.1.261", needed: ClaudeCode.minimumVersion)) {
            _ = try await Self.run(ChatRequest(model: "claude-opus-5-5", messages: [.user("hello")]))
        }
        #expect(Self.starts(dir) == 0)  // no process, no request
        ClaudeCode.noteVersion("2.1.337", for: bin)
        let step = try await Self.run(ChatRequest(model: "claude-opus-5-5", messages: [.user("hello")]))
        #expect(step.text == "Echo: hello")
    }

    @Test func cliVersionRefusalIsExplained() async throws {
        _ = try Self.installFake()
        defer { ClaudeCode.shutdown() }
        await #expect(throws: ClaudeError.outdated(found: "2.1.261", needed: "2.1.280")) {
            _ = try await Self.run(ChatRequest(model: "claude-opus-5-5", messages: [.user("OLD_CLI")]))
        }
    }

    @Test func versionsCompare() {
        #expect(ClaudeCLI.versionParts("2.1.337") == [2, 1, 337])
        #expect(ClaudeCLI.versionParts("{\"type\":\"system\"}") == nil)
        #expect(ClaudeCLI.isOlder("2.1.261", than: "2.1.280"))
        #expect(!ClaudeCLI.isOlder("2.1.280", than: "2.1.280"))
        #expect(!ClaudeCLI.isOlder("2.2.0", than: "2.1.280"))
        #expect(ClaudeCLI.isOlder("1.9", than: "2.1.280"))
        #expect(!ClaudeCLI.isOlder("garbage", than: "2.1.280"))
        let v = ClaudeCLI.outdatedVersions(in: "API Error: 400 Claude Code 2.1.261 does not support this model; version 2.1.280 or newer is required.")
        #expect(v?.found == "2.1.261")
        #expect(v?.needed == "2.1.280")
        #expect(ClaudeCLI.outdatedVersions(in: "API Error: 400 bad request") == nil)
        #expect(ClaudeError.outdated(found: "2.1.261", needed: "2.1.280").errorDescription?
            .hasPrefix("Claude Code 2.1.261 is too old for Claude chats: they need 2.1.280 or newer.") == true)
    }

    @Test func versionIsReadFromTheCLI() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("claude-ver-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let bin = dir.appendingPathComponent("claude")
        try "#!/bin/sh\necho '2.1.337 (Claude Code)'\n".write(to: bin, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.path)
        #expect(ClaudeCLI.readVersion(bin, launch: ClaudeLaunch(configDir: dir, workDir: dir, token: { nil })) == "2.1.337")
    }

    @Test func lateResultDoesNotEndTheNextReply() async throws {
        let dir = try Self.installFake()
        defer { ClaudeCode.shutdown() }
        var messages: [ChatMessage] = [.user("LATE")]
        var request = ChatRequest(model: "claude-haiku-5-5", messages: messages)
        request.tools = [Self.echoTool]
        let first = try await Self.run(request)
        #expect(first.text == "Echo: LATE")
        messages += [.assistant(first.text), .user("again")]
        request.messages = messages
        let second = try await Self.run(request)
        #expect(second.text == "Echo: again")
        #expect(second.finish == "stop")
        #expect(Self.starts(dir) == 1)
    }

    @Test func limitWarningIsReported() async throws {
        _ = try Self.installFake()
        defer { ClaudeCode.shutdown(); ClaudeCode.onLimit = nil }
        let seen = Mutex<[ClaudeLimit]>([])
        ClaudeCode.onLimit = { l in seen.withLock { $0.append(l) } }
        let step = try await Self.run(ChatRequest(model: "claude-haiku-5-5", messages: [.user("WARN")]))
        #expect(step.text == "Echo: WARN")
        let expected = ClaudeLimit(status: "allowed_warning", resetsAt: Date(timeIntervalSince1970: 1_796_590_800),
                                   window: "seven_day", used: 0.88)
        #expect(ClaudeCode.limit == expected)
        #expect(seen.withLock { $0 } == [expected])
    }

    @Test func stoppingEndsTheProcess() async throws {
        _ = try Self.installFake()
        defer { ClaudeCode.shutdown() }
        let task = Task { try await Self.run(ChatRequest(model: "claude-haiku-5-5", messages: [.user("SLOW")])) }
        try await Task.sleep(nanoseconds: 500_000_000)
        task.cancel()
        _ = try? await task.value
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(ClaudeHub.shared.sessionCount == 0)
    }

    @Test func argumentsDisableBuiltInsAndSettings() {
        let a = ClaudeCLI.arguments(model: "claude-opus-5-5", effort: "high", systemPromptFile: URL(fileURLWithPath: "/tmp/p.txt"),
                                    mcpConfig: "{}", sessionID: "abc", resume: false, persist: true)
        #expect(a.contains("--strict-mcp-config"))
        let tools = try? #require(a.firstIndex(of: "--tools"))
        #expect(tools.map { a[$0 + 1] } == "")
        let sources = try? #require(a.firstIndex(of: "--setting-sources"))
        #expect(sources.map { a[$0 + 1] } == "")
        #expect(a.contains("--session-id"))
        #expect(ClaudeCLI.effort("off") == "low")
        #expect(ClaudeCLI.effort("xhigh") == "xhigh")
        #expect(ClaudeCLI.effort("on") == nil)
    }

    // MARK: the fake

    static let fakeScript = #"""
    #!/usr/bin/env python3
    import json, os, sys, time, urllib.request

    args = sys.argv[1:]
    if args == ["--version"]:
        print("2.1.337 (Claude Code)")
        sys.exit(0)
    def opt(name):
        return args[args.index(name) + 1] if name in args else None

    cfg = os.environ.get("CLAUDE_CONFIG_DIR", ".")
    os.makedirs(cfg, exist_ok=True)
    with open(os.path.join(cfg, "starts.log"), "a") as f:
        f.write(" ".join(args) + "\n")

    if not os.environ.get("CLAUDE_CODE_OAUTH_TOKEN"):
        sys.exit(3)

    mcp = json.loads(opt("--mcp-config")) if opt("--mcp-config") else None
    session = opt("--session-id") or opt("--resume") or "s"

    def out(obj):
        sys.stdout.write(json.dumps(obj) + "\n"); sys.stdout.flush()

    def ev(e):
        out({"type": "stream_event", "event": e, "session_id": session})

    def message(text, tool=None):
        ev({"type": "message_start", "message": {"id": "msg", "usage": {"input_tokens": 10, "cache_read_input_tokens": 2}}})
        ev({"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}})
        ev({"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": text}})
        ev({"type": "content_block_stop", "index": 0})
        if tool:
            ev({"type": "content_block_start", "index": 1, "content_block": {"type": "tool_use", "id": "toolu_1", "name": "mcp__aistudio__" + tool[0], "input": {}}})
            j = json.dumps(tool[1])
            ev({"type": "content_block_delta", "index": 1, "delta": {"type": "input_json_delta", "partial_json": j[:5]}})
            ev({"type": "content_block_delta", "index": 1, "delta": {"type": "input_json_delta", "partial_json": j[5:]}})
            ev({"type": "content_block_stop", "index": 1})
        ev({"type": "message_delta", "delta": {"stop_reason": "tool_use" if tool else "end_turn"}, "usage": {"output_tokens": 3}})
        ev({"type": "message_stop"})

    def call_tool(name, arguments):
        server = mcp["mcpServers"]["aistudio"]
        body = json.dumps({"jsonrpc": "2.0", "id": 7, "method": "tools/call", "params": {"name": name, "arguments": arguments}}).encode()
        req = urllib.request.Request(server["url"], data=body, headers={"Content-Type": "application/json", **server["headers"]})
        with urllib.request.urlopen(req, timeout=60) as r:
            res = json.loads(r.read())["result"]
        return "".join(c.get("text", "") for c in res["content"] if c["type"] == "text")

    out({"type": "system", "subtype": "init", "session_id": session, "tools": ["mcp__aistudio__echo"] if mcp else []})
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        msg = json.loads(line)
        content = msg["message"]["content"]
        text = content if isinstance(content, str) else "".join(b.get("text", "") for b in content if b.get("type") == "text")
        if "OLD_CLI" in text:
            msg = "API Error: 400 Claude Code 2.1.261 does not support this model; version 2.1.280 or newer is required. Run 'claude update', or update the Claude desktop app, then try again."
            out({"type": "assistant", "message": {"content": [{"type": "text", "text": msg}]}, "error": "invalid_request", "is_api_error_message": True})
            out({"type": "result", "subtype": "success", "is_error": True, "result": msg})
            continue
        if "FAIL_AUTH" in text:
            out({"type": "assistant", "message": {"content": [{"type": "text", "text": "Failed to authenticate"}]}, "error": "authentication_failed", "is_api_error_message": True})
            out({"type": "result", "subtype": "success", "is_error": True, "result": "Failed to authenticate"})
            continue
        if "LIMIT" in text:
            out({"type": "result", "subtype": "success", "is_error": True, "result": "Claude AI usage limit reached|1733338800"})
            continue
        if "WARN" in text:
            out({"type": "rate_limit_event", "rate_limit_info": {"status": "allowed_warning", "resetsAt": 1796590800, "rateLimitType": "seven_day", "utilization": 0.88}})
        if "SLOW" in text:
            time.sleep(30)
        if "USE_TOOL" in text and mcp:
            message("Reading.", ("echo", {"msg": "hi"}))
            said = call_tool("echo", {"msg": "hi"})
            message("Tool said: " + said)
        else:
            message("Echo: " + text[:40])
        if "LATE" in text:
            time.sleep(0.4)  # the result line comes after the next request is already listening
        out({"type": "result", "subtype": "success", "is_error": False, "result": "ok"})
    """#
}
