import Foundation
import Testing
@testable import Agent

struct MultiEditTests {
    func project(_ text: String = "alpha\nbeta\ngamma\nbeta\n") throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("multiedit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try text.write(to: root.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        return root.resolvingSymlinksInPath()
    }
    func read(_ root: URL) -> String { (try? String(contentsOf: root.appendingPathComponent("a.txt"), encoding: .utf8)) ?? "" }
    func edit(_ o: String, _ n: String, all: Bool? = nil) -> [String: Any] {
        var d: [String: Any] = ["old_string": o, "new_string": n]
        if let all { d["replace_all"] = all }
        return d
    }
    func prime(_ ctx: ToolContext) async throws { _ = try await ReadFileTool().run(ToolArgs(["path": "a.txt"]), ctx) }

    @Test func appliesInOrder() async throws {
        let root = try project()
        let ctx = ToolContext(root: root)
        try await prime(ctx)
        // The second edit matches text the first one produced.
        let out = try await MultiEditTool().run(ToolArgs(["path": "a.txt", "edits": [edit("alpha", "ALPHA"), edit("ALPHA", "Omega")]]), ctx)
        #expect(out.text.hasPrefix("Edited a.txt with 2 changes"))
        #expect(read(root) == "Omega\nbeta\ngamma\nbeta\n")
    }

    @Test func failingEditLeavesFileUntouched() async throws {
        let root = try project()
        let ctx = ToolContext(root: root)
        try await prime(ctx)
        let args = ToolArgs(["path": "a.txt", "edits": [edit("alpha", "A"), edit("nope", "x")]])
        await #expect(throws: ToolError.self) { _ = try await MultiEditTool().run(args, ctx) }
        do { _ = try await MultiEditTool().run(args, ctx) } catch let e as ToolError {
            #expect(e.message.hasPrefix("edit 2 of 2: old_string isn't in a.txt"))
        }
        #expect(read(root) == "alpha\nbeta\ngamma\nbeta\n")
        // "beta" twice without replace_all.
        let dup = ToolArgs(["path": "a.txt", "edits": [edit("beta", "B")]])
        await #expect(throws: ToolError.self) { _ = try await MultiEditTool().run(dup, ctx) }
    }

    @Test func replaceAllAndSameStringAndEmpty() async throws {
        let root = try project()
        let ctx = ToolContext(root: root)
        try await prime(ctx)
        _ = try await MultiEditTool().run(ToolArgs(["path": "a.txt", "edits": [edit("beta", "B", all: true)]]), ctx)
        #expect(read(root) == "alpha\nB\ngamma\nB\n")
        do { _ = try await MultiEditTool().run(ToolArgs(["path": "a.txt", "edits": [edit("x", "x")]]), ctx); Issue.record("no error") }
        catch let e as ToolError { #expect(e.message == "edit 1 of 1: old_string and new_string are the same") }
        do { _ = try await MultiEditTool().run(ToolArgs(["path": "a.txt", "edits": [Any]()]), ctx); Issue.record("no error") }
        catch let e as ToolError { #expect(e.message == "edits is empty") }
    }

    @Test func editsAsJSONString() async throws {
        let root = try project()
        let ctx = ToolContext(root: root)
        try await prime(ctx)
        let json = #"[{"old_string":"alpha","new_string":"A"},{"old_string":"gamma","new_string":"G"}]"#
        _ = try await MultiEditTool().run(ToolArgs(["path": "a.txt", "edits": json]), ctx)
        #expect(read(root) == "A\nbeta\nG\nbeta\n")
    }

    @Test func unreadNeedsExactMatchesAndStaleReadsFail() async throws {
        let root = try project()
        let ctx = ToolContext(root: root)
        // Unread: a missing old_string fails, exact ones apply.
        await #expect(throws: ToolError.self) {
            _ = try await MultiEditTool().run(ToolArgs(["path": "a.txt", "edits": [edit("nope", "A")]]), ctx)
        }
        _ = try await MultiEditTool().run(ToolArgs(["path": "a.txt", "edits": [edit("alpha", "A")]]), ctx)
        #expect(read(root) == "A\nbeta\ngamma\nbeta\n")
        // Changed on disk after the tool's own write (its read stamp): refused.
        try await Task.sleep(nanoseconds: 1_100_000_000)
        try "zeta\n".write(to: root.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        await #expect(throws: ToolError.self) {
            _ = try await MultiEditTool().run(ToolArgs(["path": "a.txt", "edits": [edit("zeta", "Z")]]), ctx)
        }
    }

    @Test func previewIsADiffWithCounts() async throws {
        let root = try project()
        let ctx = ToolContext(root: root)
        try await prime(ctx)
        let p = try MultiEditTool().preview(ToolArgs(["path": "a.txt", "edits": [edit("alpha", "A"), edit("gamma", "G")]]), ctx)
        #expect(p.kind == .diff && p.title == "Edit a.txt (2 changes)" && p.added == 2 && p.removed == 2)
        #expect(p.detail?.contains("-alpha") == true && p.detail?.contains("+G") == true)
        #expect(read(root) == "alpha\nbeta\ngamma\nbeta\n")
    }

    @Test func savesOneCheckpoint() async throws {
        let root = try project()
        let store = CheckpointStore(folder: root.appendingPathComponent("store"))
        let ctx = ToolContext(root: root)
        ctx.checkpoints = store
        let turn = UUID()
        ctx.turnID = turn
        try await prime(ctx)
        _ = try await MultiEditTool().run(ToolArgs(["path": "a.txt", "edits": [edit("alpha", "A"), edit("gamma", "G")]]), ctx)
        #expect(await store.entries().count == 1)
        try await store.restore(turns: [turn])
        #expect(read(root) == "alpha\nbeta\ngamma\nbeta\n")
    }
}
