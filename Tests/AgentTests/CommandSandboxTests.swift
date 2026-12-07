import Foundation
import Testing
@testable import Agent
@testable import LLMClient

final class SandboxAsked: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [PermissionRequest] = []
    func add(_ r: PermissionRequest) { lock.withLock { items.append(r) } }
    var all: [PermissionRequest] { lock.withLock { items } }
}

@Suite struct CommandSandboxTests {
    var home: String { NSHomeDirectory() }

    func outsideFile() -> URL {
        URL(fileURLWithPath: home).appendingPathComponent("Library/Application Support/AIStudio-sandbox-test-\(UUID().uuidString).txt")
    }

    @Test func profileListsAndEscapesPaths() {
        let sb = CommandSandbox(writable: [URL(fileURLWithPath: "/tmp/a"), URL(fileURLWithPath: "/tmp/we\"ird\\dir")])
        let p = sb.profile
        #expect(p.contains("(subpath \"/tmp/a\")"))
        #expect(p.contains("(subpath \"/tmp/we\\\"ird\\\\dir\")"))
        #expect(p.contains("(deny file-write*)"))
        for u in CommandSandbox.forProject(URL(fileURLWithPath: "/private/tmp/xyz")).writable {
            #expect(CommandSandbox.forProject(URL(fileURLWithPath: "/private/tmp/xyz")).profile.contains(u.path))
        }
    }

    @Test func forProjectResolvesSymlinks() throws {
        let root = try tempProject()
        let sb = CommandSandbox.forProject(root)
        #expect(sb.writable.first?.path == CommandSandbox.realPath(root.path))
        #expect(sb.writable.first?.path.hasPrefix("/private/var/") == true)
        #expect(sb.writable.contains { $0.path == "/private/tmp" })
        #expect(sb.writable.allSatisfy { !$0.path.hasPrefix("/var/") && !$0.path.hasPrefix("/tmp/") })
    }

    @Test func worktreeGitFileAddsCommonGitDir() throws {
        let root = try tempProject()
        let common = FileManager.default.temporaryDirectory.appendingPathComponent("repo-\(UUID().uuidString)/.git")
        let wt = common.appendingPathComponent("worktrees/x")
        try FileManager.default.createDirectory(at: wt, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: common.deletingLastPathComponent()) }
        try "gitdir: \(wt.path)\n".write(to: root.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
        let sb = CommandSandbox.forProject(root)
        #expect(sb.writable.contains(URL(fileURLWithPath: CommandSandbox.realPath(common.path))))
    }

    @Test func realRunsAreRestricted() async throws {
        let root = try tempProject()
        let sb = CommandSandbox.forProject(root)
        let runner = ShellRunner(sandbox: sb)
        let a = await runner.run("echo hi > out.txt", cwd: root)
        #expect(a.status == 0)
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("out.txt").path))
        let b = await runner.run("echo hi > \"$TMPDIR/sbx-\(UUID().uuidString)\"", cwd: root)
        #expect(b.status == 0, "\(b.output)")
        let out = outsideFile()
        defer { try? FileManager.default.removeItem(at: out) }
        let c = await runner.run("echo no > '\(out.path)'", cwd: root)
        #expect(c.status != 0)
        #expect(CommandSandbox.looksDenied(c.output), "\(c.output)")
        #expect(!FileManager.default.fileExists(atPath: out.path))
        let d = await ShellRunner().run("echo yes > '\(out.path)'", cwd: root)
        #expect(d.status == 0)
        #expect(FileManager.default.fileExists(atPath: out.path))
    }

    @Test func backgroundStartIsRestricted() async throws {
        let root = try tempProject()
        let out = outsideFile()
        defer { try? FileManager.default.removeItem(at: out) }
        let jobs = BackgroundJobs()
        let job = try jobs.start("echo no > '\(out.path)'", cwd: root, sandbox: CommandSandbox.forProject(root))
        for _ in 0..<100 where job.isRunning { try await Task.sleep(nanoseconds: 100_000_000) }
        #expect(job.status != 0)
        #expect(!FileManager.default.fileExists(atPath: out.path))
        #expect(CommandSandbox.looksDenied(job.output()))
    }

    @Test func runCommandToolHintAndPreview() async throws {
        let root = try tempProject()
        let ctx = ToolContext(root: root)
        ctx.sandbox = CommandSandbox.forProject(root)
        let out = outsideFile()
        defer { try? FileManager.default.removeItem(at: out) }
        let tool = RunCommandTool()
        let r = try await tool.run(try ToolArgs(json: #"{"command":"echo no > '\#(out.path)'"}"#), ctx)
        #expect(r.isError && r.text.contains(CommandSandbox.deniedHint))

        let off = try tool.preview(try ToolArgs(json: #"{"command":"ls","sandbox":false}"#), ctx)
        #expect(off.alwaysAsk != nil && off.title.hasSuffix("(no sandbox)"))
        let on = try tool.preview(try ToolArgs(json: #"{"command":"ls"}"#), ctx)
        #expect(on.alwaysAsk == nil)
        let bare = ToolContext(root: root)
        let none = try tool.preview(try ToolArgs(json: #"{"command":"ls","sandbox":false}"#), bare)
        #expect(none.alwaysAsk == nil)
    }

    func runLoopCall(mode: PermissionMode, asked: SandboxAsked) async throws {
        let root = try tempProject()
        let ctx = ToolContext(root: root)
        ctx.sandbox = CommandSandbox.forProject(root)
        ctx.mode = mode
        var rules = AllowRules(commandPrefixes: ["echo"])
        let call = ToolCall(id: "c1", name: "run_command", arguments: #"{"command":"echo hi","sandbox":false}"#)
        let (out, _) = await AgentLoop.runCall(call, byName: ["run_command": RunCommandTool()], rules: &rules, ctx: ctx,
                                               ask: { req in asked.add(req); return .allowAlways },
                                               rulesChanged: { _ in }, events: { _ in })
        #expect(!out.isError, "\(out.text)")
        #expect(rules.commandPrefixes == ["echo"])
    }

    @Test func unsandboxedCallAlwaysAsks() async throws {
        let asked = SandboxAsked()
        try await runLoopCall(mode: .acceptEdits, asked: asked)
        #expect(asked.all.count == 1)
        #expect(asked.all.first?.reviewNote == "Runs outside the sandbox: it can change files anywhere on this Mac.")
        #expect(asked.all.first?.preview.alwaysAsk != nil)
    }

    @Test func bypassDoesNotAsk() async throws {
        let asked = SandboxAsked()
        try await runLoopCall(mode: .bypass, asked: asked)
        #expect(asked.all.isEmpty)
    }

    @Test func runCommandAddsTheInnerSandboxFlag() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sbx-swift-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("Sources"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try "// swift-tools-version:5.9\nimport PackageDescription\nlet package = Package(name: \"T\", targets: [.executableTarget(name: \"T\", path: \"Sources\")])\n"
            .write(to: dir.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)
        try "print(1)\n".write(to: dir.appendingPathComponent("Sources/main.swift"), atomically: true, encoding: .utf8)
        let ctx = ToolContext(root: dir)
        ctx.sandbox = CommandSandbox.forProject(dir)
        let out = try await RunCommandTool().run(ToolArgs(["command": "swift build"]), ctx)
        #expect(out.text.hasPrefix("ran as: swift build --disable-sandbox"), Comment(rawValue: out.text))
        #expect(!out.isError, Comment(rawValue: out.text))
    }
}
