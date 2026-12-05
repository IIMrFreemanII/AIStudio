import Agent
import AIStudioAppCore
import ChatKit
import Foundation
import LLMClient
import NodesRemote

/// A small standard-library MCP server (newline-delimited JSON over stdio) for the parity smoke.
private let parityFixtureScript = #"""
import json, sys

def reply(i, result=None, error=None):
    m = {"jsonrpc": "2.0", "id": i}
    if error is not None:
        m["error"] = error
    else:
        m["result"] = result
    sys.stdout.write(json.dumps(m) + "\n")
    sys.stdout.flush()

for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    try:
        msg = json.loads(line)
    except Exception:
        continue
    method = msg.get("method")
    i = msg.get("id")
    if i is None:
        continue  # notification
    params = msg.get("params") or {}
    if method == "initialize":
        reply(i, {"protocolVersion": params.get("protocolVersion", "2024-11-05"),
                  "capabilities": {"tools": {}},
                  "serverInfo": {"name": "fixture", "version": "1.0"},
                  "instructions": "Test fixture."})
    elif method == "tools/list":
        reply(i, {"tools": [{"name": "echo",
                             "description": "Echo back the given text, prefixed with ECHO:",
                             "inputSchema": {"type": "object",
                                             "properties": {"text": {"type": "string"}},
                                             "required": ["text"]}}]})
    elif method == "tools/call" and params.get("name") == "echo":
        text = (params.get("arguments") or {}).get("text", "")
        reply(i, {"content": [{"type": "text", "text": "ECHO:" + text}]})
    else:
        reply(i, error={"code": -32601, "message": "Method not found"})
"""#

extension SmokeTest {
    /// `--smoke-parity-real <model.gguf>`: a real local model (This Mac, llama.cpp) through a coding chat, checking the
    /// agent features: instruction files, MCP + deferred tools + hooks, memory, skills, subagent types,
    /// wait_for_output and slash commands.
    static func runParityReal(_ model: AppModel, gguf: String) async -> Bool {
        func say(_ s: String) { print("[smoke-parity] \(s)"); fflush(stdout) }
        let fm = FileManager.default
        struct Row { var step: String; var passed: Bool; var seconds: Double; var note: String; var main: Bool }
        var rows: [Row] = []
        var modelChecks: [(String, Bool)] = []
        func record(_ step: String, _ passed: Bool, _ t0: Date, _ note: String, main: Bool = true) {
            rows.append(Row(step: step, passed: passed, seconds: Date().timeIntervalSince(t0), note: note, main: main))
            say("\(step): \(passed ? "passed" : "FAILED") — \(note)")
        }
        func modelCheck(_ what: String, _ passed: Bool) {
            modelChecks.append((what, passed))
            say("model: \(what): \(passed ? "yes" : "no")")
        }

        let server = LocalServer.shared
        let llm = model.llm
        let chats = model.chatsModel
        let tmp = fm.temporaryDirectory
        let tag = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
        let project = tmp.appendingPathComponent("aistudio-parity-\(tag)")
        let fixture = tmp.appendingPathComponent("mcp-fixture-parity-\(tag).py")
        let hookLog = tmp.appendingPathComponent("hook-log-\(tag).jsonl")
        var docs: [ChatDocument] = []
        var answerers: [Task<Void, Never>] = []
        let key = LLMKey(serverID: LocalMacSource.serverID, modelID: "smoke-local")

        func cleanup() async {
            for d in docs where d.isStreaming { chats.stopReply(d) }
            for a in answerers { a.cancel() }
            await llm.stop(key)
            server.stop()
            if server.root.lastPathComponent.hasPrefix("aistudio-local-llm-") { try? fm.removeItem(at: server.root) }
            let store = MemoryStore.project(project)
            if store.folder.path.contains("aistudio-parity-") { try? fm.removeItem(at: store.folder) }
            MCPTrust().revoke(project)
            HookTrust().revoke(project)
            try? fm.removeItem(at: project)
            try? fm.removeItem(at: fixture)
            try? fm.removeItem(at: hookLog)
            SmokeConfig.projectOnly = false
        }

        func finish() -> Bool {
            say("summary:")
            for r in rows {
                say(String(format: "  %-22@ %@  %6.1f s  %@", r.step as NSString, (r.passed ? "passed" : "FAILED") as NSString, r.seconds, r.note))
            }
            let mp = modelChecks.filter { $0.1 }.count
            say("model checks passed: \(mp) of \(modelChecks.count) (not counted in the result)")
            for (w, p) in modelChecks { say("  model \(p ? "yes" : "no ") \(w)") }
            let ok = !rows.contains { $0.main && !$0.passed }
            say(ok ? "passed" : "FAILED")
            return ok
        }

        // MARK: 1. Setup
        var t0 = Date()
        guard server.available else { say("FAIL: uv or the server sources are missing"); return false }
        guard server.llamaServer != nil else { say("FAIL: no llama-server found (AISTUDIO_LLAMA_SERVER or the built llama.cpp copy)"); return false }
        guard fm.fileExists(atPath: gguf) else { say("FAIL: no such file \(gguf)"); return false }
        let modelURL = URL(fileURLWithPath: gguf)
        let projURL = GGUFLink.siblingProjector(of: modelURL)
        do { _ = try await server.ensureRunning() } catch {
            say("FAIL: the server didn't start: \(error.localizedDescription)"); await cleanup(); return false
        }
        let sid = LocalMacSource.serverID
        await llm.refresh(sid)
        guard let client = llm.client(sid) else { say("FAIL: no client for This Mac"); await cleanup(); return false }
        var installed = false
        for context in [32768, 16384] where !installed {
            do {
                _ = try await client.install(LLMInstallRequest(url: GGUFLink.make(model: modelURL, mmproj: projURL), id: "smoke-local", context: context))
            } catch { say("install with context \(context) failed: \(error.localizedDescription)"); continue }
            let deadline = Date().addingTimeInterval(60)
            while Date() < deadline {
                await llm.refresh(sid)
                if llm.model(key)?.installed == true { installed = true; break }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            if installed { say("installed with context \(llm.model(key)?.context ?? context)") }
        }
        guard installed else { record("setup", false, t0, "the model didn't install"); await cleanup(); _ = finish(); return false }
        let efforts = llm.model(key)?.efforts ?? []

        // The project.
        func write(_ rel: String, _ text: String) {
            let u = project.appendingPathComponent(rel)
            try? fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data(text.utf8).write(to: u)
        }
        try? fm.createDirectory(at: project, withIntermediateDirectories: true)
        write("AGENTS.md", "This is a tiny test project. Always end every reply with the word KIWI on its own last line.\n")
        write("Sources/CLAUDE.md", "Rule for files in Sources: their first line is the comment // PARITY-HEADER.\n")
        write("Sources/app.swift", "// PARITY-HEADER\nprint(\"hello\")\n")
        write(".claude/skills/greet/SKILL.md", """
            ---
            name: greet
            description: Greets the user in this project's style.
            ---
            Reply with exactly the two words PINEAPPLE GREETING and nothing else (then KIWI as AGENTS.md says).

            """)
        write(".claude/agents/counter.md", """
            ---
            name: counter
            description: Counts the Swift files in the project.
            tools: Glob, Read
            ---
            List the project's files, count the .swift files and reply with exactly COUNT=<number>.

            """)
        try? Data(parityFixtureScript.utf8).write(to: fixture)
        let mcp: [String: Any] = ["mcpServers": ["fixture": ["command": "/usr/bin/python3", "args": ["-u", fixture.path]]]]
        if let d = try? JSONSerialization.data(withJSONObject: mcp, options: [.prettyPrinted, .sortedKeys]) {
            try? d.write(to: project.appendingPathComponent(".mcp.json"))
        }
        let hookCmd = "cat >> '\(hookLog.path)'; echo >> '\(hookLog.path)'"
        let settings: [String: Any] = ["hooks": ["PreToolUse": [["matcher": "*", "hooks": [["type": "command", "command": hookCmd]]]]]]
        if let d = try? JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys]) {
            try? d.write(to: project.appendingPathComponent(".claude/settings.json"))
        }
        let git = await ShellRunner().run("git init -q && git add -A && git -c user.name=smoke -c user.email=smoke@example.com commit -q -m first", cwd: project)
        say("project \(project.path) (git: \(git.output.trimmingCharacters(in: .whitespacesAndNewlines)))")

        SmokeConfig.projectOnly = true
        MCPTrust().trust(project)
        HookTrust().trust(project)

        func openChat() -> ChatDocument {
            let d = chats.newCodingChat(project: project, model: key)
            d.mode = .bypass
            if efforts.contains("off") { d.reasoningEffort = "off" }
            docs.append(d)
            answerers.append(Task { @MainActor in
                while !Task.isCancelled {
                    if let r = d.permission { _ = r; d.answer(.allowAlways) }
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
            })
            return d
        }
        let doc = openChat()
        record("setup", true, t0, "model installed, project \(project.lastPathComponent), efforts \(efforts)")

        /// Sends a message; returns the turns it added and whether it timed out (the reply is stopped then).
        func send(_ d: ChatDocument, _ text: String, limit: TimeInterval = 600) async -> (turns: [ChatTurn], timedOut: Bool) {
            let before = d.transcript.turns.count
            d.draft = text
            chats.send(d)
            let start = Date()
            var timedOut = false
            while d.isStreaming {
                if Date().timeIntervalSince(start) > limit { timedOut = true; chats.stopReply(d); break }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            if timedOut { for _ in 0..<50 where d.isStreaming { try? await Task.sleep(nanoseconds: 100_000_000) } }
            return (Array(d.transcript.turns.dropFirst(before)), timedOut)
        }
        func toolNames(_ turns: [ChatTurn]) -> [String] { turns.flatMap { $0.toolCalls.map(\.name) } }
        func results(_ turns: [ChatTurn], _ name: String) -> [ChatTurn] {
            let ids = Set(turns.flatMap { $0.toolCalls }.filter { $0.name == name }.map(\.id))
            return turns.filter { $0.role == .tool && ($0.toolCallID.map(ids.contains) ?? false) }
        }
        func blob(_ t: ChatTurn) -> String { [t.text, t.toolTitle ?? "", t.toolDetail ?? ""].joined(separator: "\n") }
        func reply(_ turns: [ChatTurn]) -> String { turns.last { $0.role == .assistant && $0.notice == nil }?.text ?? "" }
        func report(_ step: String, _ r: (turns: [ChatTurn], timedOut: Bool)) {
            say("\(step) tools: \(toolNames(r.turns))\(r.timedOut ? " (TIMED OUT)" : "")")
            say("\(step) reply: \(reply(r.turns).prefix(300))")
            if let e = r.turns.last?.error { say("\(step) error: \(e)") }
        }

        // MARK: 2. Instruction files
        t0 = Date()
        var r = await send(doc, "Read Sources/app.swift and tell me its first line.")
        report("instructions", r)
        let reads = results(r.turns, "read_file")
        let attached = reads.contains { blob($0).contains("Sources/CLAUDE.md") }
        let text = reply(r.turns)
        record("instruction files", attached && !r.timedOut, t0,
               "read_file \(reads.count)x, folder file attached: \(attached)\(r.timedOut ? ", timed out" : "")")
        modelCheck("reply mentions PARITY-HEADER", text.contains("PARITY-HEADER"))
        modelCheck("reply ends with KIWI", text.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("KIWI"))

        // MARK: 3. MCP, deferred tools, hooks
        t0 = Date()
        r = await send(doc, "Use the echo tool from the fixture MCP server to echo the text parity-check, and tell me what it returned.")
        report("mcp", r)
        let names = toolNames(r.turns)
        let echoed = r.turns.contains { $0.role == .tool && blob($0).contains("ECHO:parity-check") }
        record("mcp echo", echoed, t0, "tools \(names)\(r.timedOut ? ", timed out" : "")")
        let searchIdx = names.firstIndex(of: "tool_search")
        let echoIdx = names.firstIndex { $0.contains("echo") }
        say("mcp: tool_search called: \(searchIdx != nil)")
        modelCheck("tool_search before the echo tool", searchIdx != nil && (echoIdx.map { searchIdx! < $0 } ?? true))
        t0 = Date()
        let log = (try? String(contentsOf: hookLog, encoding: .utf8)) ?? ""
        let hookLines = log.split(separator: "\n").filter { $0.contains("hook_event_name") && $0.contains("PreToolUse") }
        record("hooks (PreToolUse)", !hookLines.isEmpty, t0, "\(hookLines.count) logged call(s)")

        // MARK: 4. Memory
        t0 = Date()
        r = await send(doc, "Remember this for later chats: my favourite colour is teal.")
        report("memory", r)
        let wrote = results(r.turns, "memory_write")
        let wroteDone = wrote.contains { $0.toolStatus == "done" }
        let store = MemoryStore.project(project)
        let entries = store.list()
        let hasTeal = entries.contains { ($0.body + " " + $0.description).lowercased().contains("teal") }
        record("memory write", wroteDone && hasTeal, t0,
               "memory_write \(wrote.map { $0.toolStatus ?? "?" }), \(entries.count) entry(ies), teal stored: \(hasTeal)")
        t0 = Date()
        let doc2 = openChat()
        let r2 = await send(doc2, "What is my favourite colour? Answer in one word.")
        report("memory (new chat)", r2)
        let teal = reply(r2.turns).lowercased().contains("teal")
        rows.append(Row(step: "memory recall", passed: teal, seconds: Date().timeIntervalSince(t0), note: "second chat replied: \(reply(r2.turns).prefix(60))", main: false))
        modelCheck("second chat answers teal", teal)

        // MARK: 5. Skill
        t0 = Date()
        r = await send(doc, "/greet")
        report("skill", r)
        let pine = reply(r.turns).contains("PINEAPPLE")
        rows.append(Row(step: "skill /greet", passed: pine, seconds: Date().timeIntervalSince(t0), note: "tools \(toolNames(r.turns))", main: false))
        modelCheck("/greet reply contains PINEAPPLE", pine)

        // MARK: 6. Subagent type
        t0 = Date()
        r = await send(doc, "Use the task tool with agent counter to count the Swift files, then tell me the count.")
        report("subagent", r)
        let tasks = results(r.turns, "task")
        let count = tasks.contains { blob($0).contains("COUNT=") } || reply(r.turns).contains("COUNT=")
        rows.append(Row(step: "subagent counter", passed: !tasks.isEmpty && count, seconds: Date().timeIntervalSince(t0),
                        note: "task calls \(tasks.count), COUNT= seen: \(count)", main: false))
        modelCheck("task tool called with the counter agent", !tasks.isEmpty)
        modelCheck("COUNT= in the task result or reply", count)

        // MARK: 7. wait_for_output
        t0 = Date()
        r = await send(doc, "Run the command `sleep 3; echo DONE-MARK` in the background, then use wait_for_output to wait until it prints DONE-MARK, and tell me when it did.")
        report("wait_for_output", r)
        let waits = results(r.turns, "wait_for_output")
        if waits.isEmpty {
            record("wait_for_output", true, t0, "the model never called wait_for_output (model behaviour): tools \(toolNames(r.turns))")
            modelCheck("wait_for_output was called", false)
        } else {
            let seen = waits.contains { blob($0).contains("DONE-MARK") }
            record("wait_for_output", seen, t0, "\(waits.count) call(s), DONE-MARK seen: \(seen)")
            modelCheck("wait_for_output was called", true)
        }

        // MARK: 8. Commands
        t0 = Date()
        var before = doc.transcript.turns.count
        doc.draft = "/help"
        chats.send(doc)
        try? await Task.sleep(nanoseconds: 500_000_000)
        var added = Array(doc.transcript.turns.dropFirst(before))
        var helpOK = !doc.isStreaming && doc.transcript.turns.last?.notice?.contains("/agents") == true
            && !added.contains { $0.role == .assistant && $0.notice == nil }
        record("command /help", helpOK, t0, "turns added \(added.count), streaming \(doc.isStreaming), notice \(doc.transcript.turns.last?.notice?.prefix(60) ?? "none")")
        t0 = Date()
        before = doc.transcript.turns.count
        doc.draft = "/agents"
        chats.send(doc)
        try? await Task.sleep(nanoseconds: 500_000_000)
        added = Array(doc.transcript.turns.dropFirst(before))
        helpOK = !doc.isStreaming && doc.transcript.turns.last?.notice?.contains("counter") == true
        record("command /agents", helpOK, t0, "turns added \(added.count), notice \(doc.transcript.turns.last?.notice?.prefix(60) ?? "none")")

        // MARK: 9. Cleanup
        await cleanup()
        say("cleanup done")
        return finish()
    }
}
