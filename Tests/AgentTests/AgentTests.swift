import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import Agent
@testable import LLMClient

/// A model that answers from a script: one list of events per request. Records the requests.
final class ScriptedModel: ChatStreaming, @unchecked Sendable {
    private let lock = NSLock()
    private var replies: [[ChatEvent]]
    private(set) var requests: [ChatRequest] = []
    var repeatLast = false

    init(_ replies: [[ChatEvent]]) { self.replies = replies }

    func stream(_ request: ChatRequest) -> AsyncThrowingStream<ChatEvent, Error> {
        let events: [ChatEvent] = lock.withLock {
            requests.append(request)
            if replies.count == 1, repeatLast { return replies[0] }
            return replies.isEmpty ? [.content("(no more script)")] : replies.removeFirst()
        }
        return AsyncThrowingStream { c in
            for e in events { c.yield(e) }
            c.finish()
        }
    }
}

final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [String] = []
    private var _asks: [PermissionRequest] = []
    var events: [String] { lock.withLock { _events } }
    var asks: [PermissionRequest] { lock.withLock { _asks } }
    func add(_ e: AgentEvent) {
        let s: String
        switch e {
        case .assistantStarted: s = "assistant"
        case .delta: return
        case .assistantFinished(_, _, let calls): s = "finished(\(calls.map(\.name).joined(separator: ",")))"
        case .toolStarted(let call, _): s = "start \(call.name)"
        case .toolOutput: return
        case .toolFinished(_, _, let status): s = "end \(status.rawValue)"
        case .compacted: s = "compacted"
        case .reviewed(_, let allowed, _): s = allowed ? "reviewed allow" : "reviewed block"
        case .userMessage(let text): s = "user \(text)"
        }
        lock.withLock { _events.append(s) }
    }
    func ask(_ r: PermissionRequest) { lock.withLock { _asks.append(r) } }
}

func tempProject() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agent-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir.appendingPathComponent("Sources"), withIntermediateDirectories: true)
    try "line one\nline two\nline three\n".write(to: dir.appendingPathComponent("Sources/a.txt"), atomically: true, encoding: .utf8)
    try "# Readme\n".write(to: dir.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
    return dir
}

func call(_ name: String, _ args: [String: Any], id: String = "c1") -> ChatEvent {
    let json = String(decoding: try! JSONSerialization.data(withJSONObject: args), as: UTF8.self)
    return .toolCall(index: 0, id: id, name: name, arguments: json)
}

struct PermissionTests {
    @Test func autoModeReviewsWhatAskWouldAsk() {
        func d(_ e: ToolEffect, outside: Bool = false, rules: AllowRules = AllowRules(), cmd: String? = nil,
               domain: String? = nil, app: String? = nil) -> PermissionDecision {
            PermissionEngine.decide(effect: e, inProject: !outside, command: cmd, domain: domain, app: app, mode: .auto, rules: rules)
        }
        let rules = AllowRules(commandPrefixes: ["swift test", "git push"], domains: ["swift.org"], controlApps: ["TextEdit"])
        #expect(d(.read) == .allow && d(.edit) == .allow && d(.graphEdit) == .allow)
        #expect(d(.read, outside: true) == .review && d(.edit, outside: true) == .review)
        #expect(d(.execute, rules: rules, cmd: "swift test") == .allow && d(.execute, rules: rules, cmd: "rm -rf build") == .review)
        #expect(d(.execute, rules: rules, cmd: "git push") == .review)  // git-risky: reviewed whatever the rules say
        #expect(d(.network, rules: rules, domain: "docs.swift.org") == .allow && d(.network, rules: rules, domain: "x.com") == .review)
        #expect(d(.network) == .allow)  // the project's own page, no host
        #expect(d(.run) == .review && d(.run, rules: AllowRules(runs: true)) == .allow && d(.orchestrate) == .review)
        #expect(d(.control, rules: rules, app: "TextEdit") == .allow && d(.control, rules: rules, app: "Mail") == .review)
        #expect(d(.observe, rules: rules, app: "TextEdit") == .allow && d(.observe, app: "Mail") == .review)
        // The other modes never review.
        for m in [PermissionMode.ask, .acceptEdits, .plan, .bypass] {
            for e in [ToolEffect.read, .edit, .execute, .network, .run, .orchestrate, .observe, .control] {
                #expect(PermissionEngine.decide(effect: e, inProject: false, command: "ls", domain: "x.com", app: "Mail",
                                                mode: m, rules: AllowRules()) != .review)
            }
        }
    }

    @Test func theMatrix() {
        func d(_ e: ToolEffect, _ m: PermissionMode, outside: Bool = false, rules: AllowRules = AllowRules(),
               cmd: String? = nil) -> PermissionDecision {
            PermissionEngine.decide(effect: e, inProject: !outside, command: cmd, mode: m, rules: rules)
        }
        #expect(d(.read, .ask) == .allow && d(.read, .ask, outside: true) == .ask && d(.read, .bypass, outside: true) == .allow)
        #expect(d(.edit, .ask) == .ask && d(.edit, .acceptEdits) == .allow && d(.edit, .acceptEdits, outside: true) == .ask)
        #expect(d(.edit, .ask, rules: AllowRules(edits: true)) == .allow)
        #expect(d(.execute, .acceptEdits, cmd: "ls") == .ask && d(.execute, .bypass, cmd: "rm -rf x") == .allow)
        if case .deny = d(.edit, .plan) {} else { Issue.record("plan mode must refuse edits") }
        if case .deny = d(.execute, .plan, cmd: "ls") {} else { Issue.record("plan mode must refuse commands") }
        let git = AllowRules(commandPrefixes: ["git status", "ls"])
        #expect(d(.execute, .ask, rules: git, cmd: "git status --short") == .allow)
        #expect(d(.execute, .ask, rules: git, cmd: "git status && ls -la") == .allow)
        #expect(d(.execute, .ask, rules: git, cmd: "git status; rm -rf /") == .ask)
        #expect(d(.execute, .ask, rules: git, cmd: "ls > out.txt") == .ask)
        #expect(d(.execute, .ask, rules: git, cmd: "ls $(rm x)") == .ask)
        // The graph helper: edits are free (one undo step), runs ask until always-allowed; plan mode refuses both.
        #expect(d(.graphEdit, .ask) == .allow && d(.graphEdit, .acceptEdits) == .allow)
        #expect(d(.run, .ask) == .ask && d(.run, .acceptEdits) == .ask && d(.run, .bypass) == .allow)
        #expect(d(.run, .ask, rules: AllowRules(runs: true)) == .allow)
        if case .deny = d(.graphEdit, .plan) {} else { Issue.record("plan mode must refuse graph edits") }
        if case .deny = d(.run, .plan) {} else { Issue.record("plan mode must refuse runs") }
    }

    @Test func prefixes() {
        #expect(AllowRules.prefix(of: "git commit -m x") == "git commit")
        #expect(AllowRules.prefix(of: "swift build -c release") == "swift build")
        #expect(AllowRules.prefix(of: "ls -la") == "ls")
        #expect(AllowRules.prefix(of: "npm --version") == "npm")
        #expect(AllowRules.prefix(of: "python3 -m unittest discover -s tests") == "python3 -m unittest")
        // A chain remembers every part, so the same command runs without asking next time.
        // (`2>&1` and `>/dev/null` can't write a file, so they don't make it ask.)
        let cmd = "cd /tmp/proj && python3 -m unittest discover -s tests 2>&1 | tail -20"
        let ps = AllowRules.prefixes(of: cmd)
        #expect(ps == ["cd", "python3 -m unittest", "tail"])
        #expect(AllowRules(commandPrefixes: ps).allows(command: cmd))
        #expect(AllowRules(commandPrefixes: ps).allows(command: "cd /tmp/proj && python3 -m unittest -v >/dev/null"))
        #expect(!AllowRules(commandPrefixes: ps).allows(command: "cd /tmp/proj && python3 -c 'import os'"))
        // Writing a file or substituting a command always asks, so "Always" has nothing to remember.
        #expect(AllowRules.prefixes(of: "cd x && python3 -m unittest > out.txt").isEmpty)
        #expect(AllowRules.prefixes(of: "cd x && tail $(cat list)").isEmpty)
        #expect(!AllowRules(commandPrefixes: ["tail"]).allows(command: "tail x 2>&1 > log"))
        // A here-document's lines are input, not commands: only the command that reads them is remembered.
        let script = "cd app && python3 - <<'EOF'\nimport json\nprint(json.dumps({}))\nEOF\necho done"
        #expect(AllowRules.prefixes(of: script) == ["cd", "python3", "echo"])
        #expect(AllowRules(commandPrefixes: ["cd", "python3", "echo"]).allows(command: script))
        #expect(AllowRules.prefixes(of: "cat <<-END | wc -l\n\tone\n\tEND") == ["cat", "wc"])
        #expect(AllowRules.prefixes(of: "grep x <<< \"$var\"\nls") == ["grep", "ls"])
        // An unquoted here-document expands $(…) in its text, so it still asks.
        #expect(AllowRules.prefixes(of: "cat <<EOF\n$(rm -rf x)\nEOF").isEmpty)
    }

    /// A project or skill under /tmp or /var (symlinks to /private/…) contains its own files, whichever spelling each
    /// side uses, and whether or not the file exists yet.
    @Test func containsUnderPrivateSymlinks() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("contains-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let real = dir.resolvingSymlinksInPath().path
        let priv = real.hasPrefix("/private/") ? real : "/private" + real
        let bare = String(priv.dropFirst("/private".count))
        for folder in [priv, bare] {
            for file in [priv + "/SKILL.md", bare + "/SKILL.md", priv + "/new/file.txt", priv, bare] {
                #expect(ToolContext.contains(URL(fileURLWithPath: folder), URL(fileURLWithPath: file)), "\(folder) ∌ \(file)")
            }
            #expect(!ToolContext.contains(URL(fileURLWithPath: folder), URL(fileURLWithPath: priv + "-other/x")))
        }
    }
}

struct ToolTests {
    @Test func readNumbersLinesAndPages() async throws {
        let ctx = ToolContext(root: try tempProject())
        let all = try await ReadFileTool().run(ToolArgs(["path": "Sources/a.txt"]), ctx)
        #expect(all.text.contains("     1\tline one") && all.text.contains("     3\tline three"))
        let page = try await ReadFileTool().run(ToolArgs(["path": "Sources/a.txt", "offset": 2, "limit": 1]), ctx)
        #expect(page.text.hasPrefix("     2\tline two") && page.text.contains("more lines; use offset 3"))
        await #expect(throws: ToolError.self) { _ = try await ReadFileTool().run(ToolArgs(["path": "nope.txt"]), ctx) }
    }

    @Test func readShowsImagesAsPictures() async throws {
        let root = try tempProject()
        // A 3000×1000 PNG: comes back as a JPEG scaled to the read size, with its real size in the text.
        let ctx2 = try #require(CGContext(data: nil, width: 3000, height: 1000, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx2.setFillColor(red: 1, green: 0.5, blue: 0, alpha: 1)
        ctx2.fill(CGRect(x: 0, y: 0, width: 3000, height: 1000))
        let png = root.appendingPathComponent("frame.png")
        let dest = try #require(CGImageDestinationCreateWithURL(png as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, try #require(ctx2.makeImage()), nil)
        #expect(CGImageDestinationFinalize(dest))

        let out = try await ReadFileTool().run(ToolArgs(["path": "frame.png"]), ToolContext(root: root))
        #expect(out.text == "frame.png: PNG image, 3000×1000 pixels.")
        let url = try #require(out.images.first)
        #expect(out.images.count == 1 && url.hasPrefix("data:image/jpeg;base64,"))
        let jpeg = try #require(Data(base64Encoded: String(url.dropFirst("data:image/jpeg;base64,".count))))
        let src = try #require(CGImageSourceCreateWithData(jpeg as CFData, nil))
        let back = try #require(CGImageSourceCreateImageAtIndex(src, 0, nil))
        #expect(back.width == ImageFiles.readMaxSide && back.height == 523)

        // Not really an image: a clear error, not text garbage.
        try Data("not a png".utf8).write(to: root.appendingPathComponent("broken.png"))
        await #expect(throws: ToolError.self) {
            _ = try await ReadFileTool().run(ToolArgs(["path": "broken.png"]), ToolContext(root: root))
        }
    }

    @Test func editNeedsAFreshReadAndAUniqueMatch() async throws {
        let root = try tempProject()
        let ctx = ToolContext(root: root)
        let edit = EditFileTool()
        let args = ToolArgs(["path": "Sources/a.txt", "old_string": "line two", "new_string": "line 2"])
        // Not read yet: an old_string that isn't there fails; one that is would apply (see unreadEditsNeedAnExactMatch).
        await #expect(throws: ToolError.self) {
            _ = try await edit.run(ToolArgs(["path": "Sources/a.txt", "old_string": "line 9", "new_string": "x"]), ctx)
        }
        _ = try await ReadFileTool().run(ToolArgs(["path": "Sources/a.txt"]), ctx)
        let p = try edit.preview(args, ctx)
        #expect(p.kind == .diff && p.added == 1 && p.removed == 1 && p.detail?.contains("-line two") == true)
        _ = try await edit.run(args, ctx)
        let text = try String(contentsOf: root.appendingPathComponent("Sources/a.txt"), encoding: .utf8)
        #expect(text == "line one\nline 2\nline three\n")
        // "line" is there three times.
        await #expect(throws: ToolError.self) {
            _ = try await edit.run(ToolArgs(["path": "Sources/a.txt", "old_string": "line", "new_string": "row"]), ctx)
        }
        _ = try await edit.run(ToolArgs(["path": "Sources/a.txt", "old_string": "line", "new_string": "row", "replace_all": true]), ctx)
        // Changed on disk after the last read: refused.
        try await Task.sleep(nanoseconds: 1_100_000_000)
        try "someone else\n".write(to: root.appendingPathComponent("Sources/a.txt"), atomically: true, encoding: .utf8)
        await #expect(throws: ToolError.self) {
            _ = try await edit.run(ToolArgs(["path": "Sources/a.txt", "old_string": "someone", "new_string": "x"]), ctx)
        }
    }

    @Test func readsCarryToTheNextRunAndUnreadEditsArentAsked() async throws {
        let root = try tempProject()
        let first = ToolContext(root: root)
        _ = try await ReadFileTool().run(ToolArgs(["path": "Sources/a.txt"]), first)
        // The chat's next reply: a new context seeded with the first one's reads may edit without reading again.
        let next = ToolContext(root: root)
        next.seedReads(first.reads)
        let args = ToolArgs(["path": "Sources/a.txt", "old_string": "line two", "new_string": "line 2"])
        _ = try EditFileTool().preview(args, next)
        _ = try await EditFileTool().run(args, next)
        // An unread file (or an old_string that isn't there) fails before the user is asked to allow it.
        let model = ScriptedModel([
            [call("edit_file", ["path": "README.md", "old_string": "NOT-THERE", "new_string": "Read me"]), .finish(reason: "tool_calls")],
            [.content("OK"), .finish(reason: "stop")],
        ])
        let rec = Recorder()
        _ = try await AgentLoop.run(client: model, messages: [.user("x")], config: AgentConfig(model: "m"),
                                    context: next, ask: { r in rec.ask(r); return .allow }, events: { rec.add($0) })
        #expect(rec.asks.isEmpty && rec.events.contains("end failed"))
        #expect(model.requests[1].messages.last?.text.contains("isn't in README.md") == true)
        await #expect(throws: ToolError.self) {
            _ = try EditFileTool().preview(ToolArgs(["path": "Sources/a.txt", "old_string": "nope", "new_string": "x"]), next)
        }
    }

    @Test func unreadEditsNeedAnExactMatch() async throws {
        let root = try tempProject()
        let ctx = ToolContext(root: root)
        // Never read in this chat: an exact match applies.
        _ = try await EditFileTool().run(ToolArgs(["path": "Sources/a.txt", "old_string": "line two", "new_string": "line 2"]), ctx)
        #expect(try String(contentsOf: root.appendingPathComponent("Sources/a.txt"), encoding: .utf8) == "line one\nline 2\nline three\n")
        // Read, then changed on disk by someone else: refused until read again.
        try await Task.sleep(nanoseconds: 1_100_000_000)
        try "someone else\n".write(to: root.appendingPathComponent("Sources/a.txt"), atomically: true, encoding: .utf8)
        await #expect(throws: ToolError.self) {
            _ = try await EditFileTool().run(ToolArgs(["path": "Sources/a.txt", "old_string": "someone", "new_string": "x"]), ctx)
        }
        // write_file still needs a read to replace a file.
        let other = ToolContext(root: root)
        await #expect(throws: ToolError.self) {
            _ = try await WriteFileTool().run(ToolArgs(["path": "Sources/a.txt", "content": "new"]), other)
        }
    }

    @Test func writeCreatesFoldersAndNeedsAReadToReplace() async throws {
        let root = try tempProject()
        let ctx = ToolContext(root: root)
        let out = try await WriteFileTool().run(ToolArgs(["path": "new/dir/b.swift", "content": "let b = 1\n"]), ctx)
        #expect(out.text.hasPrefix("Created new/dir/b.swift"))
        await #expect(throws: ToolError.self) {
            _ = try await WriteFileTool().run(ToolArgs(["path": "README.md", "content": "x"]), ctx)
        }
        #expect(ctx.display(ctx.resolve("../outside.txt")).hasPrefix("/") && !ctx.inProject(ctx.resolve("../outside.txt")))
    }

    @Test func listAndSearch() async throws {
        let ctx = ToolContext(root: try tempProject())
        let swift = try await ListFilesTool().run(ToolArgs(["pattern": "**/*.txt"]), ctx)
        #expect(swift.text == "Sources/a.txt")
        let all = try await ListFilesTool().run(ToolArgs([:]), ctx)
        #expect(all.text.contains("README.md") && all.text.contains("Sources/a.txt"))
        let found = try await SearchTool().run(ToolArgs(["pattern": "line t[a-z]+"]), ctx)
        #expect(found.text.contains("Sources/a.txt:2:line two") && found.text.contains("Sources/a.txt:3:line three"))
    }

    @Test func todos() async throws {
        let ctx = ToolContext(root: try tempProject())
        let out = try await TodoWriteTool().run(ToolArgs(["todos": [["content": "a", "status": "completed"],
                                                                      ["content": "b", "status": "pending"]]]), ctx)
        #expect(out.text == "To-do list updated: 1 of 2 done." && ctx.todos.count == 2)
    }

    @Test func todoActiveFormAndOldLists() throws {
        let list = TodoWriteTool.list(json: #"{"todos":[{"content":"Run the tests","status":"in_progress","activeForm":"Running the tests"},{"content":"Ship","status":"pending","activeForm":" "},{"status":"pending"}]}"#)
        #expect(list == [ToolContext.Todo(content: "Run the tests", status: "in_progress", activeForm: "Running the tests"),
                         ToolContext.Todo(content: "Ship", status: "pending")])
        #expect(TodoWriteTool.list(json: "not json").isEmpty)
        // A list saved before activeForm existed still decodes.
        let old = try JSONDecoder().decode(ToolContext.Todo.self, from: Data(#"{"content":"a","status":"pending"}"#.utf8))
        #expect(old.activeForm == nil)
    }

    @Test func diffText() {
        let t = UnifiedDiff.text("a\nb\nc\nd\ne\nf\ng\nh\n", "a\nb\nc\nD\ne\nf\ng\nh\n", context: 1)
        #expect(t == "@@ -3,3 +3,3 @@\n c\n-d\n+D\n e")
        // Two distant changes are two hunks, each with its own line numbers; a new file starts at line 1.
        let two = UnifiedDiff.text("1\n2\n3\n4\n5\n6\n7\n8", "1\nX\n3\n4\n5\n6\nY\n8", context: 0)
        #expect(two == "@@ -2,1 +2,1 @@\n-2\n+X\n@@ -7,1 +7,1 @@\n-7\n+Y")
        #expect(UnifiedDiff.text("", "a\nb").hasPrefix("@@ -1,1 +1,2 @@"))
        // A hunk below the top of the file opens with ⋯; then new-file numbers, old ones for removed lines.
        let rows = DiffNumbers.rows("@@ -3,3 +3,4 @@\n c\n-d\n+D\n+E\n e")
        #expect(rows.first?.gap == true)
        #expect(rows.dropFirst().map(\.number) == [3, 4, 4, 5, 6])
        #expect(DiffNumbers.rows("@@\n+x").map(\.number) == [nil, nil])  // saved before hunks had numbers
        #expect(UnifiedDiff.counts("", "x\ny") == (2, 1))
    }
}

struct ShellTests {
    @Test func outputAndStatus() async throws {
        let dir = try tempProject()
        let r = await ShellRunner().run("echo hi; ls Sources; echo err >&2; exit 3", cwd: dir)
        #expect(r.status == 3 && r.output.contains("hi\na.txt\nerr") && !r.timedOut)
    }

    @Test func aTimeoutEndsTheWholeGroup() async throws {
        let start = Date()
        let r = await ShellRunner().run("sleep 30 & sleep 30; echo never", cwd: FileManager.default.temporaryDirectory, timeout: 1)
        #expect(r.timedOut && !r.output.contains("never"))
        #expect(Date().timeIntervalSince(start) < 8)
    }

    @Test func cancelStopsIt() async throws {
        let task = Task { await ShellRunner().run("sleep 30", cwd: FileManager.default.temporaryDirectory) }
        try await Task.sleep(nanoseconds: 300_000_000)
        task.cancel()
        let r = await task.value
        #expect(r.cancelled)
    }
}

struct LoopTests {
    @Test func toolCallAskedAllowedRunAndAnswered() async throws {
        let root = try tempProject()
        let model = ScriptedModel([
            [.reasoning("I'll create it."), call("write_file", ["path": "hello.txt", "content": "hi\n"]), .finish(reason: "tool_calls")],
            [.content("Created hello.txt."), .finish(reason: "stop")],
        ])
        let rec = Recorder()
        let outcome = try await AgentLoop.run(client: model, messages: [.user("make hello.txt")],
                                              config: AgentConfig(model: "m"), context: ToolContext(root: root),
                                              ask: { r in rec.ask(r); return .allow }, events: { rec.add($0) })
        #expect(outcome == .finished)
        #expect(rec.events == ["assistant", "finished(write_file)", "start write_file", "end done", "assistant", "finished()"])
        #expect(rec.asks.count == 1 && rec.asks[0].preview.title == "Create hello.txt" && rec.asks[0].effect == .edit)
        #expect(try String(contentsOf: root.appendingPathComponent("hello.txt"), encoding: .utf8) == "hi\n")
        // The second request carries the call and its result; tools went with both.
        let second = model.requests[1].messages
        #expect(second.map(\.role) == [.user, .assistant, .tool] && second[1].toolCalls.first?.name == "write_file")
        #expect(second[2].toolCallID == "c1" && second[2].text.hasPrefix("Created hello.txt"))
        #expect(model.requests.allSatisfy { $0.tools.count == CodingTools.all.count })
    }

    @Test func declinedAndPlanModeCallsDontRun() async throws {
        let root = try tempProject()
        let script: [[ChatEvent]] = [[call("run_command", ["command": "touch made.txt"])], [.content("OK")]]
        let model = ScriptedModel(script)
        _ = try await AgentLoop.run(client: model, messages: [.user("x")], config: AgentConfig(model: "m"),
                                    context: ToolContext(root: root), ask: { _ in .deny }, events: { _ in })
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("made.txt").path))
        #expect(model.requests[1].messages.last?.text.contains("declined") == true)

        let plan = ScriptedModel(script)
        let rec = Recorder()
        var config = AgentConfig(model: "m")
        config.mode = .plan
        _ = try await AgentLoop.run(client: plan, messages: [.user("x")], config: config, context: ToolContext(root: root),
                                    ask: { r in rec.ask(r); return .allow }, events: { rec.add($0) })
        #expect(rec.asks.isEmpty && rec.events.contains("end denied"))
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("made.txt").path))
    }

    @Test func alwaysAllowRemembersTheCommandPrefix() async throws {
        let root = try tempProject()
        let model = ScriptedModel([[call("run_command", ["command": "ls Sources"])],
                                   [call("run_command", ["command": "ls -la"], id: "c2")], [.content("done")]])
        let rec = Recorder()
        let saved = Recorder()
        _ = try await AgentLoop.run(client: model, messages: [.user("x")], config: AgentConfig(model: "m"),
                                    context: ToolContext(root: root), ask: { r in rec.ask(r); return .allowAlways },
                                    rulesChanged: { rules in saved.ask(PermissionRequest(
                                        call: ToolCall(id: "", name: rules.commandPrefixes.joined(separator: ","), arguments: ""),
                                        preview: ToolPreview(kind: .command, title: ""), effect: .execute, inProject: true)) },
                                    events: { _ in })
        #expect(rec.asks.count == 1)  // the second ls didn't ask
        #expect(saved.asks.first?.call.name == "ls")
        #expect(model.requests[1].messages.last?.text.contains("a.txt") == true)
    }

    @Test func stepLimitAndUnknownTools() async throws {
        let model = ScriptedModel([[call("nope", [:])]])
        model.repeatLast = true
        var config = AgentConfig(model: "m")
        config.maxSteps = 3
        let rec = Recorder()
        let outcome = try await AgentLoop.run(client: model, messages: [.user("x")], config: config,
                                              context: ToolContext(root: try tempProject()), ask: { _ in .allow },
                                              events: { rec.add($0) })
        // Three steps, then a report without tools.
        #expect(outcome == .stepLimit && model.requests.count == 4 && rec.events.filter { $0 == "end failed" }.count == 3)
    }

    @Test func systemPromptHasTheProjectInstructions() async throws {
        let root = try tempProject()
        try "Use tabs.".write(to: root.appendingPathComponent("AGENTS.md"), atomically: true, encoding: .utf8)
        let p = await ProjectContext.systemPrompt(root: root, mode: .plan)
        #expect(p.contains(root.path) && p.contains("Use tabs.") && p.contains("plan mode"))
        // Commands it can't run go to the user in a ```bash block, which gets a Run button.
        #expect(p.contains("```bash") && p.contains("Run button"))
    }

    /// A run-type tool that returns an image, like the graph helper's queue_run / get_last_outputs.
    struct PictureTool: AgentTool {
        var name = "picture"
        var description = "makes a picture"
        var parameters: JSONValue = .object(["type": .string("object")])
        var effect = ToolEffect.run
        func preview(_ args: ToolArgs, _ ctx: ToolContext) throws -> ToolPreview { ToolPreview(kind: .run, title: "Picture") }
        func run(_ args: ToolArgs, _ ctx: ToolContext) async throws -> ToolOutput {
            ToolOutput("made one", images: ["data:image/jpeg;base64,AAAA"])
        }
    }

    @Test func runsAreAskedOnceWithAlwaysAndImagesGoToVisionModels() async throws {
        let model = ScriptedModel([[call("picture", [:], id: "a")], [call("picture", [:], id: "b")], [.content("nice")]])
        var config = AgentConfig(model: "m", tools: [PictureTool()])
        config.vision = true
        let rec = Recorder()
        let saved = Recorder()
        _ = try await AgentLoop.run(client: model, messages: [.user("x")], config: config,
                                    context: ToolContext(root: try tempProject()), ask: { r in rec.ask(r); return .allowAlways },
                                    rulesChanged: { rules in if rules.runs { saved.ask(PermissionRequest(
                                        call: ToolCall(id: "", name: "runs", arguments: ""),
                                        preview: ToolPreview(kind: .run, title: ""), effect: .run, inProject: true)) } },
                                    events: { _ in })
        #expect(rec.asks.count == 1 && rec.asks.first?.effect == .run)
        #expect(saved.asks.count == 1)
        // After each tool result: a user message with the image.
        let second = model.requests[1].messages
        #expect(second.last?.role == .user)
        #expect(second.last?.parts.contains(.image(url: "data:image/jpeg;base64,AAAA")) == true)
        #expect(second[second.count - 2].role == .tool)
    }

    @Test func imagesAreLeftOutForTextModels() async throws {
        let model = ScriptedModel([[call("picture", [:])], [.content("ok")]])
        let config = AgentConfig(model: "m", tools: [PictureTool()], mode: .bypass)
        _ = try await AgentLoop.run(client: model, messages: [.user("x")], config: config,
                                    context: ToolContext(root: try tempProject()), ask: { _ in .deny }, events: { _ in })
        let last = model.requests[1].messages.last
        #expect(last?.role == .tool)
        #expect(last?.text.contains("can't see images") == true)
    }
}
