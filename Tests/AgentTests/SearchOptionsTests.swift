import Foundation
import Testing
@testable import Agent

@Suite(.serialized) struct SearchOptionsTests {
    func project() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("search-opts-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("src"), withIntermediateDirectories: true)
        try "alpha\nneedle one\nbeta\ngamma\ndelta\nneedle two\nomega\n".write(to: dir.appendingPathComponent("src/a.txt"), atomically: true, encoding: .utf8)
        try "nothing\nneedle three\n".write(to: dir.appendingPathComponent("src/b.txt"), atomically: true, encoding: .utf8)
        try "empty\n".write(to: dir.appendingPathComponent("src/c.txt"), atomically: true, encoding: .utf8)
        return dir
    }

    func search(_ args: [String: Any], fallback: Bool, root: URL) async throws -> [String] {
        SearchTool.forceFallback = fallback
        defer { SearchTool.forceFallback = false }
        let out = try await SearchTool().run(ToolArgs(args), ToolContext(root: root))
        return out.text.components(separatedBy: "\n")
    }

    @Test(arguments: [false, true]) func plainLines(fallback: Bool) async throws {
        let root = try project()
        defer { try? FileManager.default.removeItem(at: root) }
        let r = try await search(["pattern": "needle"], fallback: fallback, root: root)
        #expect(r == ["src/a.txt:2:needle one", "src/a.txt:6:needle two", "src/b.txt:2:needle three"])
    }

    @Test(arguments: [false, true]) func contextLines(fallback: Bool) async throws {
        let root = try project()
        defer { try? FileManager.default.removeItem(at: root) }
        let r = try await search(["pattern": "needle", "context": 1, "path": "src/a.txt"], fallback: fallback, root: root)
        #expect(r.contains("src/a.txt-1-alpha") || r.contains("a.txt-1-alpha"))
        #expect(r.contains { $0.hasSuffix(":2:needle one") })
        #expect(r.contains { $0.hasSuffix("-3-beta") })
        #expect(r.contains { $0.hasSuffix("-5-delta") })
        #expect(r.contains { $0.hasSuffix(":6:needle two") })
        #expect(r.contains { $0.hasSuffix("-7-omega") })
        #expect(r.filter { $0 == "--" }.count == 1)
        #expect(!r.contains { $0.contains("gamma") })
        let all = try await search(["pattern": "needle", "context": 1], fallback: fallback, root: root)
        #expect(all.filter { $0 == "--" }.count == 2)
    }

    @Test(arguments: [false, true]) func filesAndCount(fallback: Bool) async throws {
        let root = try project()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await search(["pattern": "needle", "output": "files"], fallback: fallback, root: root)
        #expect(f == ["src/a.txt", "src/b.txt"])
        let c = try await search(["pattern": "needle", "output": "count"], fallback: fallback, root: root)
        #expect(c == ["src/a.txt:2", "src/b.txt:1"])
    }

    @Test(arguments: [false, true]) func paging(fallback: Bool) async throws {
        let root = try project()
        defer { try? FileManager.default.removeItem(at: root) }
        let p1 = try await search(["pattern": "needle", "limit": 2], fallback: fallback, root: root)
        #expect(p1 == ["src/a.txt:2:needle one", "src/a.txt:6:needle two",
                       "… 1 more results: call search again with offset 2"])
        let p2 = try await search(["pattern": "needle", "limit": 2, "offset": 2], fallback: fallback, root: root)
        #expect(p2 == ["src/b.txt:2:needle three"])
    }

    @Test(arguments: [false, true]) func noMatches(fallback: Bool) async throws {
        let root = try project()
        defer { try? FileManager.default.removeItem(at: root) }
        let r = try await search(["pattern": "zzzzqq"], fallback: fallback, root: root)
        #expect(r == ["(no matches)"])
    }
}
