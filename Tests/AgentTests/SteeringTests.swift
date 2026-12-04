import Foundation
import Testing
@testable import Agent
@testable import LLMClient

/// Keeping a long agent reply on track: the user's messages mid-reply, notes when it goes round in circles, a report
/// when it runs out of steps, and no out-of-date project map.
@Suite struct SteeringTests {
    final class Inbox: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String]
        init(_ items: [String]) { self.items = items }
        func take() -> [String] { lock.withLock { defer { items = [] }; return items } }
    }

    @Test func messagesSentMidReplyReachTheNextStep() async throws {
        let model = ScriptedModel([[call("read_file", ["path": "README.md"])], [.content("ok, switching")]])
        let ctx = ToolContext(root: try tempProject())
        let inbox = Inbox(["use the runtime compiler instead"])
        ctx.userMessages = { inbox.take() }
        let rec = Recorder()
        _ = try await AgentLoop.run(client: model, messages: [.user("x")], config: AgentConfig(model: "m"), context: ctx,
                                    ask: { _ in .allow }, events: { rec.add($0) })
        // Not before the first request (it already has the user's message), then once.
        #expect(!model.requests[0].messages.contains { $0.text == "use the runtime compiler instead" })
        #expect(model.requests[1].messages.last?.text == "use the runtime compiler instead")
        #expect(rec.events.filter { $0.hasPrefix("user ") } == ["user use the runtime compiler instead"])
    }

    @Test func theSameErrorThreeTimesEarnsOneNote() {
        var w = StuckWatch()
        let out = "/tmp/p/Plugin.swift:15:30: error: cannot convert value of type '[URL]' to expected argument type '[Path]'"
        #expect(w.record(outputs: [out], todos: []).isEmpty)
        #expect(w.record(outputs: [out.replacingOccurrences(of: "15:30", with: "15:35")], todos: []).isEmpty)
        let notes = w.record(outputs: [out], todos: [])
        #expect(notes.count == 1 && notes[0].contains("come back 3 times") && notes[0].contains("cannot convert value"))
        #expect(w.record(outputs: [out], todos: []).isEmpty)  // once
        // Generic lines don't count.
        var g = StuckWatch()
        for _ in 0..<5 { #expect(g.record(outputs: ["1 error generated."], todos: []).isEmpty) }
    }

    @Test func aStalledToDoListEarnsOneNote() {
        var w = StuckWatch()
        let list = [ToolContext.Todo(content: "Write shaders", status: "in_progress")]
        var notes: [String] = []
        for _ in 0...StuckWatch.stallSteps { notes += w.record(outputs: ["ok"], todos: list) }
        #expect(notes.count == 1 && notes[0].contains("hasn't changed"))
        // Done lists don't count.
        var d = StuckWatch()
        let done = [ToolContext.Todo(content: "Write shaders", status: "completed")]
        for _ in 0...StuckWatch.stallSteps { #expect(d.record(outputs: ["ok"], todos: done).isEmpty) }
    }

    @Test func repeatedErrorsReachTheModelAsANote() async throws {
        let model = ScriptedModel([[call("run_command", ["command": "echo 'error: build planning stopped due to build-tool plugin failures'; exit 1"])]])
        model.repeatLast = true
        var config = AgentConfig(model: "m")
        config.maxSteps = 4
        config.mode = .bypass
        _ = try await AgentLoop.run(client: model, messages: [.user("x")], config: config,
                                    context: ToolContext(root: try tempProject()), ask: { _ in .allow }, events: { _ in })
        let noted = model.requests.map { $0.messages.contains { $0.text.contains("the same error has come back") } }
        #expect(noted == [false, false, false, true, true])  // after the third failure; the last is the report
    }

    @Test func outOfStepsItReportsWithoutTools() async throws {
        let model = ScriptedModel([[call("nope", [:])], [call("nope", [:], id: "c2")],
                                   [.content("Did two steps; stuck on nope."), call("nope", [:], id: "c3")]])
        var config = AgentConfig(model: "m")
        config.maxSteps = 2
        let rec = Recorder()
        let outcome = try await AgentLoop.run(client: model, messages: [.user("x")], config: config,
                                              context: ToolContext(root: try tempProject()), ask: { _ in .allow },
                                              events: { rec.add($0) })
        #expect(outcome == .stepLimit && model.requests.count == 3)
        #expect(model.requests[2].tools.isEmpty)
        #expect(model.requests[2].messages.last?.text.contains("used all its 2 steps") == true)
        #expect(rec.events.last == "finished()")  // the call it wrote anyway is dropped
    }

    @Test func aCachedMapOlderThanTheFolderIsLeftOut() async throws {
        let fm = FileManager.default
        let root = try tempProject()
        let cache = fm.temporaryDirectory.appendingPathComponent("cg-cache-\(UUID().uuidString)")
        let bin = fm.temporaryDirectory.appendingPathComponent("fake-graphify-\(UUID().uuidString)")
        try "#!/bin/sh\necho 'God nodes (most connected):'\necho '  1. SnakeGame - 40 edges'\n"
            .write(to: bin, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.path)
        let graphs = ProjectGraphs(cacheRoot: cache, binary: bin.path)
        // A cached graph as `graphFile` leaves it.
        let out = await graphs.cachedGraph(root)
        try fm.createDirectory(at: out.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "{}".write(to: out, atomically: true, encoding: .utf8)
        try fm.setAttributes([.modificationDate: Date()], ofItemAtPath: out.path)
        try fm.setAttributes([.modificationDate: Date().addingTimeInterval(-60)], ofItemAtPath: root.path)
        #expect(await graphs.hubs(root: root) == "Main hubs: SnakeGame")
        // The folder changes after the map was made: no map.
        try fm.setAttributes([.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: root.path)
        #expect(await graphs.hubs(root: root) == "")
    }
}

@Suite struct StuckWatchFailureTests {
    @Test func aToolFailingThreeTimesInARowEarnsOneNote() {
        var w = StuckWatch()
        let miss = "old_text wasn't found in Sources/Model.swift"
        #expect(w.record(outputs: [miss], todos: [], failures: [("edit_file", true)]).isEmpty)
        #expect(w.record(outputs: [miss], todos: [], failures: [("edit_file", true)]).isEmpty)
        let notes = w.record(outputs: [miss], todos: [], failures: [("edit_file", true)])
        #expect(notes.count == 1 && notes[0].contains("edit_file has failed 3 times") && notes[0].contains("write_file"))
        #expect(w.record(outputs: [miss], todos: [], failures: [("edit_file", true)]).isEmpty)  // once
    }

    @Test func aSuccessResetsTheStreak() {
        var w = StuckWatch()
        for ok in [false, false, true, false, false] {
            #expect(w.record(outputs: ["x"], todos: [], failures: [("run_command", !ok)]).isEmpty)
        }
    }
}
