import Foundation
import Testing
@testable import Agent

@Suite struct ToolCallLogTests {
    func tempFolder() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("toolcalllog-\(UUID().uuidString)", isDirectory: true)
    }

    func rec(_ tool: String, _ status: ToolStatus = .done, error: String? = nil, agent: String = "coding",
             model: String = "m") -> ToolCallRecord {
        ToolCallRecord(date: Date(timeIntervalSince1970: 1_700_000_000), agent: agent, model: model, tool: tool,
                       status: status, ms: 5, outputChars: 10, error: error, argKeys: ["a", "b"])
    }

    @Test func appendRoundTripAndClear() async throws {
        let folder = tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = ToolCallLog(folder: folder)
        #expect(await log.records().isEmpty)
        await log.append(rec("read_file"))
        await log.append(rec("edit_file", .failed, error: "nope"))
        let all = await log.records()
        #expect(all == [rec("read_file"), rec("edit_file", .failed, error: "nope")])
        try "not json\n".write(to: log.fileURL, atomically: false, encoding: .utf8)
        #expect(await log.records().isEmpty)
        await log.clear()
        #expect(!FileManager.default.fileExists(atPath: log.fileURL.path))
        #expect(await log.records().isEmpty)
    }

    @Test func rotatesAtMaxBytes() async throws {
        let folder = tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = ToolCallLog(folder: folder, maxBytes: 200)
        for i in 0..<12 { await log.append(rec("t\(i)")) }
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("tool-calls.1.jsonl").path))
        let all = await log.records()
        #expect(all.last?.tool == "t11")
        #expect(all.count > 1 && all.count <= 12)
        let names = all.map(\.tool)
        #expect(names == names.sorted { Int($0.dropFirst())! < Int($1.dropFirst())! })
    }

    @Test func summarizeCountsGroupsAndSorts() {
        let e1 = "old_string isn't in Sources/a.swift (it must match exactly)"
        let e2 = "old_string isn't in Lib/b.swift (it must match exactly)"
        let records = [
            rec("edit_file", .failed, error: e1), rec("edit_file", .failed, error: e2),
            rec("edit_file", .failed, error: "other 12"), rec("edit_file"),
            rec("bash", .failed, error: "boom"), rec("bash"), rec("bash"), rec("bash", .denied, error: "denied"),
            rec("read_file"), rec("read_file"), rec("read_file"), rec("grep", agent: "studio", model: "x"),
        ]
        let s = ToolCallStats.summarize(records)
        #expect(s.map(\.tool) == ["edit_file", "bash", "read_file", "grep"])
        let edit = s[0]
        #expect(edit.calls == 4 && edit.failed == 3 && edit.denied == 0)
        #expect(edit.failureRate == 0.75)
        #expect(edit.topErrors == [ErrorCount(message: "old_string isn't in <path> (it must match exactly)", count: 2),
                                   ErrorCount(message: "other #", count: 1)])
        #expect(s[1].denied == 1 && s[1].failed == 1 && s[1].failureRate == 0.25)
        #expect(ToolCallStats.summarize(records, agent: "studio").map(\.tool) == ["grep"])
        #expect(ToolCallStats.summarize(records, model: "x").map(\.tool) == ["grep"])
        #expect(ToolCallStats.summarize(records, model: "nope").isEmpty)
    }

    @Test func normalizeGroupsSimilarMessages() {
        let a = ToolCallStats.normalize("old_string isn't in Sources/a.swift (it must match exactly)")
        let b = ToolCallStats.normalize("old_string isn't in Lib/b.swift (it must match exactly)")
        #expect(a == b)
        #expect(ToolCallStats.normalize("line 42 of 7\nsecond line") == "line # of #")
        #expect(ToolCallStats.normalize("no file 'x y' or \"z\" at /Users/me/a.txt") == "no file … or … at <path>")
        #expect(ToolCallStats.normalize(String(repeating: "a", count: 300)).count == 120)
    }

    @Test func loopLogsEveryCall() async throws {
        let folder = tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = ToolCallLog(folder: folder)
        let root = try tempProject()
        let model = ScriptedModel([
            [call("write_file", ["path": "a.txt", "content": "hi\n"], id: "c1"),
             .toolCall(index: 1, id: "c2", name: "no_such_tool", arguments: "{\"x\":1}"), .finish(reason: "tool_calls")],
            [.content("Done."), .finish(reason: "stop")],
        ])
        var config = AgentConfig(model: "m1")
        config.callLog = log
        config.logLabel = "test-agent"
        _ = try await AgentLoop.run(client: model, messages: [.user("go")], config: config,
                                    context: ToolContext(root: root), ask: { _ in .allow }, events: { _ in })
        let all = await log.records()
        #expect(all.count == 2)
        #expect(all.map(\.tool) == ["write_file", "no_such_tool"])
        #expect(all.map(\.status) == [.done, .failed])
        #expect(all[0].error == nil && all[0].argKeys == ["content", "path"])
        #expect(all[1].error?.contains("There is no tool named no_such_tool") == true)
        #expect(all.allSatisfy { $0.agent == "test-agent" && $0.model == "m1" })
    }
}
