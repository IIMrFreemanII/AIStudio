import Foundation
import Testing
@testable import Agent
@testable import LLMClient

private struct BigTool: AgentTool {
    let name = "big_output"
    let description = "returns 100k characters"
    var parameters: JSONValue { schema([:], required: []) }
    let effect = ToolEffect.read
    func preview(_ args: ToolArgs, _ ctx: ToolContext) throws -> ToolPreview {
        ToolPreview(kind: .read, title: "big", paths: [])
    }
    func run(_ args: ToolArgs, _ ctx: ToolContext) async throws -> ToolOutput {
        ToolOutput((0..<10_000).map { "line \($0) of the big output" }.joined(separator: "\n"))
    }
}

@Suite struct ToolOutputSpillTests {
    func tempFolder() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("spill-\(UUID().uuidString)", isDirectory: true)
    }

    func numbered(_ n: Int) -> String { (1...n).map { $0 == 1200 ? "MARKER-LINE-1200 \(String(repeating: "m", count: 20))" : "row \($0) " + String(repeating: "x", count: 40) }.joined(separator: "\n") }

    @Test func underLimitIsUnchanged() {
        let folder = tempFolder()
        let o = ToolOutput(String(repeating: "a", count: ToolOutputSpill.limit), isError: true)
        #expect(ToolOutputSpill.apply(o, callID: "c1", folder: folder) == o)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }

    @Test func overLimitSavesWholeAndKeepsEnds() throws {
        let folder = tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let text = numbered(5000)
        let o = ToolOutputSpill.apply(ToolOutput(text, isError: true, images: ["data:x"]), callID: "call_1", folder: folder)
        let file = folder.appendingPathComponent("call_1.txt")
        #expect(try String(contentsOf: file, encoding: .utf8) == text)
        #expect(o.text.contains(file.path))
        #expect(o.text.hasPrefix("row 1 "))
        #expect(o.text.hasSuffix("row 5000 " + String(repeating: "x", count: 40)))
        #expect(o.text.count < ToolOutputSpill.limit + 1000)
        #expect(!o.text.contains("MARKER-LINE-1200"))
        #expect(try String(contentsOf: file, encoding: .utf8).contains("MARKER-LINE-1200"))
        #expect(o.isError && o.images == ["data:x"])
        #expect(o.text.contains("5000 lines"))
    }

    @Test func callIDIsSanitized() throws {
        let folder = tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let big = ToolOutput(numbered(2000))
        _ = ToolOutputSpill.apply(big, callID: "../a b/c:d", folder: folder)
        let long = String(repeating: "z", count: 100)
        _ = ToolOutputSpill.apply(big, callID: long, folder: folder)
        _ = ToolOutputSpill.apply(big, callID: "", folder: folder)
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        #expect(names.count == 3)
        #expect(names.contains("abcd.txt"))
        #expect(names.contains(String(repeating: "z", count: 64) + ".txt"))
        #expect(names.allSatisfy { $0.range(of: "^[A-Za-z0-9_-]+\\.txt$", options: .regularExpression) != nil })
    }

    @Test func canReadSpillFolder() throws {
        let root = try tempProject()
        let folder = tempFolder()
        let ctx = ToolContext(root: root)
        ctx.spillFolder = folder
        #expect(ctx.canRead(folder.appendingPathComponent("x.txt")))
        #expect(!ctx.canRead(FileManager.default.temporaryDirectory.appendingPathComponent("elsewhere.txt")))
        #expect(ToolContext(root: root).outputFolder == ToolOutputSpill.defaultFolder)
    }

    @Test func loopSavesBigToolResult() async throws {
        let root = try tempProject()
        let folder = tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = ScriptedModel([
            [call("big_output", [:], id: "big1"), .finish(reason: "tool_calls")],
            [.content("Done."), .finish(reason: "stop")],
        ])
        var config = AgentConfig(model: "m", tools: [BigTool(), ReadFileTool()])
        config.callLog = nil
        let ctx = ToolContext(root: root)
        ctx.spillFolder = folder
        _ = try await AgentLoop.run(client: model, messages: [.user("go")], config: config, context: ctx,
                                    ask: { _ in .allow }, events: { _ in })
        let file = folder.appendingPathComponent("big1.txt")
        #expect(FileManager.default.fileExists(atPath: file.path))
        let toolMsg = model.requests.last?.messages.first { $0.role == .tool }
        let text = toolMsg?.parts.compactMap { part -> String? in if case .text(let t) = part { return t } else { return nil } }.joined() ?? ""
        #expect(text.contains(file.path))
        #expect(text.count < ToolOutputSpill.limit + 1000)
    }

    @Test func runCommandOutputIsSavedWhole() async throws {
        let root = try tempProject()
        let folder = tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let ctx = ToolContext(root: root)
        let out = try await RunCommandTool().run(
            ToolArgs(["command": "python3 -c \"for i in range(5000): print('x'*50, i)\""]), ctx)
        let spilled = ToolOutputSpill.apply(out, callID: "cmd1", folder: folder)
        let line = String(repeating: "x", count: 50) + " 1200"
        let saved = try String(contentsOf: folder.appendingPathComponent("cmd1.txt"), encoding: .utf8)
        #expect(saved.contains(line + "\n"))
        #expect(!spilled.text.contains(line))
    }
}
