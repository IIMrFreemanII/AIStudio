import Foundation
import Testing
@testable import Agent
@testable import LLMClient

/// The user changes the permission mode or the thinking effort while a reply runs: the loop takes them on the fly.
@Suite struct LiveSettingsTests {
    @Test func modeSwitchWhileTheCardWaitsDecidesTheCallAgain() async throws {
        let root = try tempProject()
        let model = ScriptedModel([[call("write_file", ["path": "hello.txt", "content": "hi\n"])], [.content("done")]])
        let ctx = ToolContext(root: root)
        let rec = Recorder()
        _ = try await AgentLoop.run(client: model, messages: [.user("x")], config: AgentConfig(model: "m"), context: ctx,
                                    ask: { r in
                                        rec.ask(r)
                                        // What the chat does when the user picks Accept Edits while the card waits.
                                        ctx.userChangedMode(.acceptEdits)
                                        return .recheck
                                    }, events: { rec.add($0) })
        #expect(rec.asks.count == 1)
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("hello.txt").path))
        // The model is told, once: its system prompt still says "ask".
        let notes = model.requests[1].messages.filter { $0.text.contains("switched the permission mode") }
        #expect(notes.count == 1 && notes[0].text.contains(PermissionMode.acceptEdits.promptLine))
    }

    @Test func switchingToPlanRefusesTheWaitingEditAndOffersExitPlan() async throws {
        let root = try tempProject()
        let model = ScriptedModel([[call("write_file", ["path": "hello.txt", "content": "hi\n"])], [.content("planning")]])
        let ctx = ToolContext(root: root)
        let rec = Recorder()
        _ = try await AgentLoop.run(client: model, messages: [.user("x")],
                                    config: AgentConfig(model: "m", tools: CodingTools.all + [ExitPlanTool()]), context: ctx,
                                    ask: { r in rec.ask(r); ctx.userChangedMode(.plan); return .recheck },
                                    events: { rec.add($0) })
        #expect(rec.events.contains("end denied"))
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("hello.txt").path))
        #expect(!model.requests[0].tools.contains { $0.name == "exit_plan" })
        #expect(model.requests[1].tools.contains { $0.name == "exit_plan" })
    }

    @Test func modeSwitchBetweenCallsGoesByTheNewMode() async throws {
        let root = try tempProject()
        let model = ScriptedModel([[call("read_file", ["path": "README.md"])],
                                   [call("write_file", ["path": "hello.txt", "content": "hi\n"], id: "c2")],
                                   [.content("done")]])
        let ctx = ToolContext(root: root)
        let rec = Recorder()
        _ = try await AgentLoop.run(client: model, messages: [.user("x")], config: AgentConfig(model: "m"), context: ctx,
                                    ask: { r in rec.ask(r); return .deny },
                                    events: { e in
                                        rec.add(e)
                                        if case .toolFinished = e { ctx.userChangedMode(.bypass) }
                                    })
        #expect(rec.asks.isEmpty)
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("hello.txt").path))
    }

    @Test func effortChangeReachesTheNextRequest() async throws {
        let model = ScriptedModel([[call("read_file", ["path": "README.md"])], [.content("done")]])
        let ctx = ToolContext(root: try tempProject())
        var config = AgentConfig(model: "m")
        config.reasoningEffort = "low"
        _ = try await AgentLoop.run(client: model, messages: [.user("x")], config: config, context: ctx,
                                    ask: { _ in .allow },
                                    events: { e in if case .toolFinished = e { ctx.reasoningEffort = "high" } })
        #expect(model.requests.map(\.reasoningEffort) == ["low", "high"])
    }
}
