import Foundation
import Testing
@testable import Agent

private func tempDir() throws -> URL {
    let d = FileManager.default.temporaryDirectory.appendingPathComponent("instr-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
    return d.resolvingSymlinksInPath()
}

private func write(_ base: URL, _ path: String, _ text: String) throws {
    let url = base.appendingPathComponent(path)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try text.write(to: url, atomically: true, encoding: .utf8)
}

struct InstructionFilesTests {
    @Test func readsEveryProjectFileAndTheUsersOnce() throws {
        let home = try tempDir(), root = try tempDir()
        try write(home, ".claude/CLAUDE.md", "USER RULE")
        try write(root, "AGENTS.md", "AGENTS RULE")
        try write(root, "CLAUDE.md", "CLAUDE RULE")
        try write(root, ".claude/CLAUDE.md", "DOT RULE")
        try write(root, "CLAUDE.local.md", "AGENTS RULE")  // same text as AGENTS.md: once
        let files = InstructionFiles.load(root: root, user: [home.appendingPathComponent(".claude/CLAUDE.md")], home: home)
        #expect(files.map(\.text) == ["USER RULE", "AGENTS RULE", "CLAUDE RULE", "DOT RULE"])
        #expect(files.map(\.scope) == [.user, .project, .project, .project])
        #expect(files[0].label == "~/.claude/CLAUDE.md" && files[1].label == "AGENTS.md")
    }

    @Test func aLinkedAgentsFileComesOnce() throws {
        let root = try tempDir()
        try write(root, "CLAUDE.md", "RULES")
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("AGENTS.md"),
                                                   withDestinationURL: root.appendingPathComponent("CLAUDE.md"))
        let files = InstructionFiles.load(root: root, user: [])
        #expect(files.count == 1 && files[0].label == "AGENTS.md")
    }

    @Test func importsFollowAndStayInside() throws {
        let home = try tempDir(), root = try tempDir(), outside = try tempDir()
        try write(outside, "secret.md", "SECRET")
        try write(root, "docs/style.md", "STYLE @more.md")
        try write(root, "docs/more.md", "MORE @../CLAUDE.md")  // a loop back: read once
        try write(home, "notes/me.md", "ME")
        try write(root, "CLAUDE.md", """
        See @docs/style.md and @~/notes/me.md, not \(outside.path)/secret.md via @\(outside.path)/secret.md.
        Mail me at a@b.com, ping @alice, `@docs/ignored.md`
        ```
        @docs/fenced.md
        ```
        """)
        try write(root, "docs/ignored.md", "IGNORED")
        try write(root, "docs/fenced.md", "FENCED")
        let files = InstructionFiles.load(root: root, user: [], home: home)
        #expect(files.map(\.text).dropFirst() == ["STYLE @more.md", "MORE @../CLAUDE.md", "ME"])
        #expect(files[1].scope == .imported && files[1].label == "docs/style.md" && files[3].label == "~/notes/me.md")
    }

    @Test func importDepthIsCapped() throws {
        let root = try tempDir()
        for i in 0..<8 { try write(root, "f\(i).md", "F\(i) @f\(i + 1).md") }
        try write(root, "AGENTS.md", "@f0.md")
        let files = InstructionFiles.load(root: root, user: [])
        #expect(files.count == 1 + InstructionFiles.maxImportDepth)
    }

    @Test func folderFilesComeOnceOutermostFirst() throws {
        let root = try tempDir()
        try write(root, "AGENTS.md", "ROOT")
        try write(root, "Sources/CLAUDE.md", "SOURCES")
        try write(root, "Sources/App/AGENTS.md", "APP")
        try write(root, "Sources/App/main.swift", "x")
        let tracker = InstructionTracker()
        let first = tracker.take(for: root.appendingPathComponent("Sources/App/main.swift"), root: root)
        #expect(first.map(\.text) == ["SOURCES", "APP"] && first.map(\.label) == ["Sources/CLAUDE.md", "Sources/App/AGENTS.md"])
        #expect(tracker.take(for: root.appendingPathComponent("Sources/App/main.swift"), root: root).isEmpty)
        tracker.reset()
        #expect(tracker.take(for: root.appendingPathComponent("Sources/App/main.swift"), root: root).count == 2)
        #expect(tracker.take(for: root.appendingPathComponent("AGENTS.md"), root: root).isEmpty)  // root's own: in the prompt
    }

    @Test func readFileAddsFolderInstructionsOnce() async throws {
        let root = try tempDir()
        try write(root, "Sources/CLAUDE.md", "USE TABS HERE")
        try write(root, "Sources/a.swift", "let a = 1")
        try write(root, "Sources/b.swift", "let b = 2")
        let ctx = ToolContext(root: root)
        ctx.instructions = InstructionTracker()
        let a = try await ReadFileTool().run(ToolArgs(["path": "Sources/a.swift"]), ctx)
        #expect(a.text.contains("USE TABS HERE") && a.text.contains("Sources/CLAUDE.md"))
        let b = try await ReadFileTool().run(ToolArgs(["path": "Sources/b.swift"]), ctx)
        #expect(!b.text.contains("USE TABS HERE"))
        let plain = ToolContext(root: root)  // no tracker: nothing added
        #expect(!(try await ReadFileTool().run(ToolArgs(["path": "Sources/a.swift"]), plain)).text.contains("USE TABS"))
    }

    @Test func systemPromptHasThemAll() async throws {
        let home = try tempDir(), root = try tempDir()
        try write(home, "user.md", "USER WIDE")
        try write(root, "AGENTS.md", "FROM AGENTS")
        try write(root, "CLAUDE.md", "FROM CLAUDE")
        let p = await ProjectContext.systemPrompt(root: root, mode: .ask, userFiles: [home.appendingPathComponent("user.md")])
        #expect(p.contains("USER WIDE") && p.contains("FROM AGENTS") && p.contains("FROM CLAUDE"))
        #expect(p.contains("(AGENTS.md, the project's instructions)"))
        let none = await ProjectContext.systemPrompt(root: try tempDir(), mode: .ask, userFiles: [])
        #expect(!none.contains("# Instructions"))
    }

    @Test func limitsCut() {
        let big = String(repeating: "x", count: InstructionFiles.maxFile + 100)
        let f = InstructionFiles.File(url: URL(fileURLWithPath: "/a"), label: "a", text: big, scope: .project)
        let s = InstructionFiles.promptSection([f, f, f, f])
        #expect(s.contains("cut at 20k") && s.contains("left out"))
        #expect(s.count < InstructionFiles.maxTotal + 2_000)
    }
}
