import Foundation
import Testing
@testable import Agent
@testable import LLMClient

private func tempStore() throws -> MemoryStore {
    let d = FileManager.default.temporaryDirectory.appendingPathComponent("memory-test-\(UUID().uuidString)")
    return MemoryStore(folder: d)
}

private func text(_ url: URL) -> String? { try? String(contentsOf: url, encoding: .utf8) }

struct MemoryStoreTests {
    @Test func sanitize() {
        #expect(MemoryStore.sanitize("User Prefers  Swift!") == "user-prefers-swift")
        #expect(MemoryStore.sanitize("--a__b--") == "a-b")
        #expect(MemoryStore.sanitize("///") == "")
        #expect(MemoryStore.sanitize(String(repeating: "a", count: 80)).count == 60)
        #expect(!MemoryStore.sanitize(String(repeating: "ab ", count: 40)).hasSuffix("-"))
    }

    @Test func writeMakesFileAndIndex() throws {
        let s = try tempStore()
        let e = try s.write(name: "Likes Tests", description: "line one\nline two", type: .feedback, body: "Run them.\n")
        #expect(e.name == "likes-tests" && e.description == "line one line two")
        #expect(text(s.url("likes-tests")) == "---\nname: likes-tests\ndescription: line one line two\nmetadata:\n  type: feedback\n---\n\nRun them.\n")
        try s.write(name: "a-first", description: "d", type: .user, body: "x")
        #expect(s.index() == "- [a-first](a-first.md) — d\n- [likes-tests](likes-tests.md) — line one line two\n")
        #expect(throws: ToolError.self) { try s.write(name: "!!!", description: "d", type: .user, body: "x") }
    }

    @Test func overwriteThenUndo() throws {
        let s = try tempStore()
        try s.write(name: "n", description: "old", type: .project, body: "old body")
        let before = text(s.url("n"))
        try s.write(name: "n", description: "new", type: .project, body: "new body")
        #expect(s.entry("n")?.body == "new body")
        #expect(try s.undo("n"))
        #expect(text(s.url("n")) == before)
        #expect(s.index().contains("— old"))
    }

    @Test func newThenUndoRemoves() throws {
        let s = try tempStore()
        try s.write(name: "n", description: "d", type: .user, body: "b")
        #expect(try s.undo("n"))
        #expect(s.entry("n") == nil && s.list().isEmpty && s.index() == "")
        #expect(try s.undo("n") == false)
    }

    @Test func deleteThenUndo() throws {
        let s = try tempStore()
        try s.write(name: "n", description: "d", type: .reference, body: "b")
        let before = text(s.url("n"))
        try s.delete("n")
        #expect(s.entry("n") == nil && s.index() == "")
        #expect(throws: ToolError.self) { try s.delete("n") }
        #expect(try s.undo("n"))
        #expect(text(s.url("n")) == before && s.index().contains("[n](n.md)"))
    }

    @Test func undoWithoutHistory() throws {
        let s = try tempStore()
        #expect(try s.undo("nothing") == false)
    }

    @Test func listAndParse() throws {
        let s = try tempStore()
        try FileManager.default.createDirectory(at: s.folder, withIntermediateDirectories: true)
        try "---\nname: b\ndescription: \"quoted: yes\"\ntype: user\n---\nBody B\n".write(to: s.url("b"), atomically: true, encoding: .utf8)
        try "---\nname: a\ndescription: d\nmetadata:\n  type: project\n---\n\nBody A\n".write(to: s.url("a"), atomically: true, encoding: .utf8)
        try "no frontmatter".write(to: s.url("c"), atomically: true, encoding: .utf8)
        try "---\nname: d\ndescription: x\n---\nno type".write(to: s.url("d"), atomically: true, encoding: .utf8)
        try "- index".write(to: s.indexURL, atomically: true, encoding: .utf8)
        let all = s.list()
        #expect(all.map(\.name) == ["a", "b"])
        #expect(all[0].type == .project && all[0].body == "Body A")
        #expect(all[1].type == .user && all[1].description == "quoted: yes" && all[1].body == "Body B")
        #expect(s.entry("B")?.name == "b" && s.entry("zzz") == nil)
    }

    @Test func indexCutAt200Lines() throws {
        let s = try tempStore()
        try FileManager.default.createDirectory(at: s.folder, withIntermediateDirectories: true)
        try (1...250).map { "line \($0)" }.joined(separator: "\n").write(to: s.indexURL, atomically: true, encoding: .utf8)
        let lines = s.index().components(separatedBy: "\n")
        #expect(lines.count == 200 && lines.last == "line 200")
    }

    @Test func folders() {
        let base = URL(fileURLWithPath: "/b")
        let p = MemoryStore.project(URL(fileURLWithPath: "/Users/x/my proj"), base: base)
        #expect(p.folder.path == "/b/projects/-Users-x-my proj")
        #expect(MemoryStore.studio(base: base).folder.path == "/b/studio")
    }
}

struct MemoryToolTests {
    @Test func tools() async throws {
        let s = try tempStore()
        let ctx = ToolContext(root: s.folder)
        let names = MemoryStore.tools(s).map(\.name)
        #expect(names == ["memory_write", "memory_read", "memory_delete"])
        let w = MemoryWriteTool(store: s)
        let args = ToolArgs(["name": "My Note", "description": "why", "type": "user", "content": "Hello"])
        let p = try w.preview(args, ctx)
        #expect(p.title == "Save memory my-note" && p.detail == "Hello" && p.kind == .read && w.effect == .read)
        let out = try await w.run(args, ctx)
        #expect(out.text == "Saved memory my-note." && out.detail == "why" && !out.isError)
        let r = MemoryReadTool(store: s)
        let read = try await r.run(ToolArgs(["name": "my-note"]), ctx)
        #expect(read.text == "my-note (user): why\n\nHello")
        let bad = try await r.run(ToolArgs(["name": "zzz"]), ctx)
        #expect(bad.isError && bad.text == "There is no memory named zzz. The memories are: my-note.")
        let d = MemoryDeleteTool(store: s)
        #expect(try d.preview(ToolArgs(["name": "my-note"]), ctx).title == "Delete memory my-note")
        let del = try await d.run(ToolArgs(["name": "my-note"]), ctx)
        #expect(del.text == "Deleted memory my-note.")
        await #expect(throws: ToolError.self) { try await d.run(ToolArgs(["name": "my-note"]), ctx) }
    }

    @Test func promptSection() throws {
        let s = try tempStore()
        let empty = MemoryStore.promptSection(s, scope: "for this project")
        #expect(empty.hasPrefix("# Memory\n\nYou have a memory that lasts across chats, for this project.") && empty.hasSuffix("## Index\n(no memories yet)"))
        try s.write(name: "n", description: "d", type: .user, body: "b")
        #expect(MemoryStore.promptSection(s, scope: "x").hasSuffix("## Index\n- [n](n.md) — d"))
    }
}
