import Foundation
import Testing
@testable import Agent
@testable import LLMClient

private func spec(_ name: String, _ desc: String, required: [String] = []) -> ToolSpec {
    ToolSpec(name: name, description: desc,
             parameters: schema(["x": ("string", "an x")], required: required))
}

private let sample = [
    spec("ui_click", "Click at a point in another app. Needs the app name.", required: ["app"]),
    spec("ui_type", "Type text into another app."),
    spec("web_search", "Search the web for pages."),
]
private let groups = [
    ToolGroup(name: "ui", summary: "drive other Mac apps", tools: ["ui_click", "ui_type"]),
    ToolGroup(name: "web", summary: "search the web", tools: ["web_search"]),
]

private func search(_ query: String, max: Int? = nil, ctx: ToolContext) async throws -> ToolOutput {
    var raw: [String: Any] = ["query": query]
    if let max { raw["max_results"] = max }
    return try await ToolSearchTool(deferred: sample, groups: groups).run(ToolArgs(raw), ctx)
}

struct ToolSearchTests {
    @Test func stubIsShortWithOpenSchema() {
        let long = spec("t", String(repeating: "word ", count: 60))
        let s = ToolDeferral.stub(long)
        #expect(s.name == "t")
        #expect(s.description.hasPrefix(String(repeating: "word ", count: 23)))
        #expect(s.description.contains("…"))
        #expect(s.description.hasSuffix("[Deferred: call tool_search with \"select:t\" to see what its parameters mean.]"))
        let first = ToolDeferral.stub(sample[0])
        #expect(first.description.hasPrefix("Click at a point in another app. [Deferred:"))
        // Names, types and required stay (llama.cpp drops arguments its schema doesn't list); descriptions go.
        #expect(first.parameters == .object(["type": .string("object"), "properties": .object(["x": .object(["type": .string("string")])]),
                                             "required": .array([.string("app")])]))
        let rich = ToolSpec(name: "r", description: "R.", parameters: .object([
            "type": .string("object"),
            "properties": .object(["mode": .object(["type": .string("string"), "enum": .array([.string("a")]), "description": .string("long")]),
                                   "any": .object(["description": .string("no type")])]),
        ]))
        #expect(ToolDeferral.stub(rich).parameters == .object(["type": .string("object"), "properties": .object([
            "mode": .object(["type": .string("string")]), "any": .object([:])])]))
    }

    @Test func promptSectionListsGroups() {
        let text = ToolDeferral.promptSection(groups + [ToolGroup(name: "none", summary: "x", tools: [])])
        #expect(text.hasPrefix("# Deferred tools\n\nThese tools are listed by name only."))
        #expect(text.contains("- ui (drive other Mac apps): ui_click, ui_type"))
        #expect(text.contains("- web (search the web): web_search"))
        #expect(!text.contains("none"))
        #expect(ToolDeferral.promptSection([]) == "")
        #expect(ToolDeferral.promptSection([ToolGroup(name: "a", summary: "b", tools: [])]) == "")
    }

    @Test func requiredKeysAndJSON() {
        #expect(ToolDeferral.requiredKeys(sample[0].parameters) == ["app"])
        #expect(ToolDeferral.requiredKeys(sample[1].parameters).isEmpty)
        #expect(ToolDeferral.requiredKeys(.string("x")).isEmpty)
        let line = ToolDeferral.json(sample[1])
        #expect(!line.contains("\n") && line.hasPrefix("{\"description\":"))
        #expect(line.contains("\"name\":\"ui_type\""))
    }

    @Test func selectLoadsAndMarks() async throws {
        let ctx = ToolContext(root: FileManager.default.temporaryDirectory)
        let out = try await search("select:ui_click, web_search ,nope", ctx: ctx)
        #expect(!out.isError)
        #expect(out.text.hasPrefix("Loaded 2 tool(s); call them by name.\n<functions>\n"))
        #expect(out.text.contains("\"name\":\"ui_click\"") && out.text.contains("\"name\":\"web_search\""))
        #expect(out.text.contains("Not deferred tools: nope"))
        #expect(ctx.loadedTools == ["ui_click", "web_search"])
    }

    @Test func groupLoadsAll() async throws {
        let ctx = ToolContext(root: FileManager.default.temporaryDirectory)
        let out = try await search("group:ui", ctx: ctx)
        #expect(out.text.hasPrefix("Loaded 2 tool(s)"))
        #expect(ctx.loadedTools == ["ui_click", "ui_type"])
    }

    @Test func keywordsScoreNamesAboveDescriptions() async throws {
        let ctx = ToolContext(root: FileManager.default.temporaryDirectory)
        let out = try await search("search web", ctx: ctx)
        #expect(out.text.hasPrefix("Loaded 1 tool(s)") && out.text.contains("web_search"))
        let capped = try await search("another app", max: 1, ctx: ctx)
        #expect(capped.text.hasPrefix("Loaded 1 tool(s)"))
        #expect(capped.text.contains("ui_click"))  // both ui tools match; ties go by name
        #expect(ctx.loadedTools == ["web_search", "ui_click"])
    }

    @Test func noMatchListsGroups() async throws {
        let ctx = ToolContext(root: FileManager.default.temporaryDirectory)
        let out = try await search("zzz", ctx: ctx)
        #expect(!out.isError)
        #expect(out.text == "No deferred tool matches \"zzz\". Groups: ui (drive other Mac apps): ui_click, ui_type; web (search the web): web_search")
        #expect(ctx.loadedTools.isEmpty)
        ctx.markLoaded(["a"])
        ctx.resetLoadedTools()
        #expect(ctx.loadedTools.isEmpty)
    }

    // MARK: in the loop

    @Test func loopSendsStubsAndEnforcesRequiredArguments() async throws {
        let root = try tempProject()
        let model = ScriptedModel([
            [call("write_file", ["content": "x"]), .finish(reason: "tool_calls")],
            [call("write_file", ["path": "hello.txt", "content": "hi\n"]), .finish(reason: "tool_calls")],
            [.content("Done."), .finish(reason: "stop")],
        ])
        var config = AgentConfig(model: "m")
        config.deferredTools = ["write_file"]
        let ctx = ToolContext(root: root)
        let outcome = try await AgentLoop.run(client: model, messages: [.user("go")], config: config, context: ctx,
                                              ask: { _ in .allow }, events: { _ in })
        #expect(outcome == .finished)
        #expect(model.requests.count == 3)
        for r in model.requests {
            let t = r.tools.first { $0.name == "write_file" }
            #expect(t?.description.contains("[Deferred: call tool_search") == true)
            #expect(t?.parameters == ToolDeferral.stub(WriteFileTool().spec).parameters)
            #expect(r.tools.map(\.name) == model.requests[0].tools.map(\.name))
        }
        // The first call lacked "path": not run, schema returned.
        let err = model.requests[1].messages.last { $0.role == .tool }?.text ?? ""
        #expect(err.hasPrefix("write_file is a deferred tool; missing path: its parameters are now loaded:\n<functions>\n"))
        #expect(err.hasSuffix("</functions>\nCall it again with them."))
        // The second had its arguments: it ran.
        #expect(try String(contentsOf: root.appendingPathComponent("hello.txt"), encoding: .utf8) == "hi\n")
        #expect(ctx.loadedTools == ["write_file"])
    }

    @Test func transcriptDecodesWithoutLoadedTools() throws {
        var t = ChatTranscript(title: "x")
        #expect(t.loadedTools == nil)
        let data = try JSONEncoder().encode(t)
        #expect(!String(decoding: data, as: UTF8.self).contains("loadedTools"))
        let back = try JSONDecoder().decode(ChatTranscript.self, from: data)
        #expect(back.loadedTools == nil)
        t.loadedTools = ["a", "b"]
        let again = try JSONDecoder().decode(ChatTranscript.self, from: JSONEncoder().encode(t))
        #expect(again.loadedTools == ["a", "b"])
    }
}
