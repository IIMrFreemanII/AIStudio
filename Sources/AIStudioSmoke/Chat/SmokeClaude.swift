import Agent
import AIStudioAppCore
import ChatKit
import ClaudeEngine
import Foundation
import LLMClient

extension SmokeTest {
    /// `--smoke-claude`: a coding chat on Claude, through a fake `claude` CLI (a Python script that speaks stream-json
    /// and calls our MCP server). The fake asks for write_file: the chat's permission card comes up (Ask mode), is
    /// allowed, the file is written, the result goes back through MCP and the fake's next message quotes it. A second
    /// message goes to the same CLI process. Stop ends the process. No network, no subscription.
    static func runClaude(_ model: AppModel) async -> Bool {
        func say(_ s: String) { print("[smoke-claude] \(s)"); fflush(stdout) }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("smoke-claude-\(UUID().uuidString.prefix(8))")
        let bin = dir.appendingPathComponent("claude")
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try fakeClaude.write(to: bin, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.path)
        } catch { say("can't write the fake CLI: \(error)"); return false }
        ClaudeCode.configure(ClaudeLaunch(binary: bin, configDir: dir.appendingPathComponent("cfg"),
                                          workDir: dir.appendingPathComponent("work"), token: { "smoke" }))
        LLMCatalog.recheckClaude()
        let llm = model.llm
        var ok = true
        func expect(_ c: Bool, _ what: String) { if !c { say("FAIL: \(what)"); ok = false } }
        expect(llm.servers.contains { $0.id == ClaudeSource.serverID }, "Claude is listed as a model source")
        expect(llm.models.contains { $0.server.id == ClaudeSource.serverID && $0.model.id == "claude-opus-5-5" }, "Opus is listed")
        let key = LLMKey(serverID: ClaudeSource.serverID, modelID: "claude-opus-5-5")
        expect(llm.status(key)?.state == "ready", "Claude models are always ready")

        let repo = dir.appendingPathComponent("repo")
        try? FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        _ = await ShellRunner().run("git init -q && echo '# Smoke' > README.md", cwd: repo)
        let doc = model.chatsModel.newCodingChat(project: repo, model: key)
        doc.mode = .ask
        var asked: [String] = []
        let answerer = Task { @MainActor in
            while !Task.isCancelled {
                if let r = doc.permission { asked.append(r.call.name); doc.answer(.allow) }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }
        func send(_ text: String) async -> ChatTurn? {
            doc.draft = text
            model.chatsModel.send(doc)
            let start = Date()
            while doc.isStreaming, Date().timeIntervalSince(start) < 60 { try? await Task.sleep(nanoseconds: 100_000_000) }
            return doc.transcript.turns.last
        }
        func starts() -> Int {
            ((try? String(contentsOf: dir.appendingPathComponent("cfg/starts.log"), encoding: .utf8)) ?? "")
                .split(separator: "\n").count
        }

        let reply = await send("USE_TOOL: write hello.txt")
        say("reply: \(reply?.text ?? reply?.error ?? "none")")
        let written = try? String(contentsOf: repo.appendingPathComponent("hello.txt"), encoding: .utf8)
        expect(written == "hi from claude\n", "hello.txt written (\(written ?? "missing"))")
        expect(asked == ["write_file"], "asked once for write_file (\(asked))")
        let tools = doc.transcript.turns.filter { $0.role == .tool }
        expect(tools.map(\.toolStatus) == ["done"], "one done tool turn (\(tools.map(\.toolStatus)))")
        expect(reply?.text.hasPrefix("Tool said:") == true, "the tool result came back to the model")
        expect(reply?.error == nil, "no error (\(reply?.error ?? ""))")

        let again = await send("again")
        say("second reply: \(again?.text ?? again?.error ?? "none")")
        expect(again?.text == "Echo: again", "the follow-up is answered")
        expect(starts() == 1, "one CLI process for the chat (\(starts()) started)")
        // The weekly-limit warning the CLI sent with that reply reaches the chat's notice.
        try? await Task.sleep(nanoseconds: 200_000_000)
        let notice = model.chatsModel.llm.claudeLimit?.notice()
        say("limit notice: \(notice ?? "none")")
        expect(notice?.hasPrefix("Claude's weekly limit is 88% used.") == true, "the weekly-limit notice shows")

        // Stop mid-reply: the stream ends, the process goes.
        doc.draft = "SLOW"
        model.chatsModel.send(doc)
        try? await Task.sleep(nanoseconds: 700_000_000)
        model.chatsModel.stopReply(doc)
        let stopStart = Date()
        while doc.isStreaming, Date().timeIntervalSince(stopStart) < 10 { try? await Task.sleep(nanoseconds: 100_000_000) }
        expect(!doc.isStreaming, "Stop ends the reply")
        try? await Task.sleep(nanoseconds: 500_000_000)
        expect(ClaudeCode.liveSessions == 0, "Stop ends the CLI process")

        answerer.cancel()
        ClaudeCode.shutdown()
        say(ok ? "passed" : "FAILED")
        return ok
    }

    static let fakeClaude = #"""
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
    mcp = json.loads(opt("--mcp-config")) if opt("--mcp-config") else None
    session = opt("--session-id") or opt("--resume") or "s"
    def out(obj):
        sys.stdout.write(json.dumps(obj) + "\n"); sys.stdout.flush()
    def ev(e):
        out({"type": "stream_event", "event": e, "session_id": session})
    def message(text, tool=None):
        ev({"type": "message_start", "message": {"id": "msg", "usage": {"input_tokens": 10}}})
        ev({"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}})
        ev({"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": text}})
        ev({"type": "content_block_stop", "index": 0})
        if tool:
            ev({"type": "content_block_start", "index": 1, "content_block": {"type": "tool_use", "id": "toolu_w1", "name": "mcp__aistudio__" + tool[0], "input": {}}})
            ev({"type": "content_block_delta", "index": 1, "delta": {"type": "input_json_delta", "partial_json": json.dumps(tool[1])}})
            ev({"type": "content_block_stop", "index": 1})
        ev({"type": "message_delta", "delta": {"stop_reason": "tool_use" if tool else "end_turn"}, "usage": {"output_tokens": 3}})
        ev({"type": "message_stop"})
    def call_tool(name, arguments):
        server = mcp["mcpServers"]["aistudio"]
        body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": name, "arguments": arguments}}).encode()
        req = urllib.request.Request(server["url"], data=body, headers={"Content-Type": "application/json", **server["headers"]})
        with urllib.request.urlopen(req, timeout=120) as r:
            res = json.loads(r.read())["result"]
        return "".join(c.get("text", "") for c in res["content"] if c["type"] == "text")
    out({"type": "system", "subtype": "init", "session_id": session, "tools": []})
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        content = json.loads(line)["message"]["content"]
        text = content if isinstance(content, str) else "".join(b.get("text", "") for b in content if b.get("type") == "text")
        if "SLOW" in text:
            time.sleep(60)
        if "USE_TOOL" in text and mcp:
            a = {"path": "hello.txt", "content": "hi from claude\n"}
            message("Writing it.", ("write_file", a))
            said = call_tool("write_file", a)
            message("Tool said: " + said[:80])
        else:
            message("Echo: " + text[:40])
        if "again" in text:
            out({"type": "rate_limit_event", "rate_limit_info": {"status": "allowed_warning", "resetsAt": 1796590800, "rateLimitType": "seven_day", "utilization": 0.88}})
        out({"type": "result", "subtype": "success", "is_error": False, "result": "ok"})
    """#
}
