import Foundation
import Testing
@testable import LLMClient

/// `runningToolsSince`: when a reply started waiting on tools still running (the app stops keeping the model warm after
/// about one cold start of that).
struct RunningToolsTests {
    let t0 = Date(timeIntervalSince1970: 1_000_000)

    func tool(_ id: String, status: String, at seconds: Double) -> ChatTurn {
        var t = ChatTurn(role: .tool, text: "", toolCallID: id, date: t0.addingTimeInterval(seconds))
        t.toolStatus = status
        return t
    }

    func chat() -> ChatTranscript {
        var t = ChatTranscript(title: "t", serverID: "s", modelID: "m")
        t.append(ChatTurn(role: .user, text: "make a chest", date: t0))
        let calls = [ToolCall(id: "a", name: "make_model", arguments: "{}"), ToolCall(id: "b", name: "object_state", arguments: "{}")]
        t.append(ChatTurn(role: .assistant, text: "", toolCalls: calls, date: t0.addingTimeInterval(5)))
        return t
    }

    @Test func aRunningToolCountsFromTheFirstToolTurnOfTheBatch() {
        var t = chat()
        t.append(tool("a", status: "running", at: 6))
        t.append(tool("b", status: "done", at: 7))
        #expect(t.runningToolsSince == t0.addingTimeInterval(6))
    }

    @Test func finishedToolsOrModelTextAreNoWait() {
        var t = chat()
        t.append(tool("a", status: "done", at: 6))
        t.append(tool("b", status: "failed", at: 7))
        #expect(t.runningToolsSince == nil)
        t.append(ChatTurn(role: .assistant, text: "Done.", date: t0.addingTimeInterval(9)))
        #expect(t.runningToolsSince == nil)
        #expect(chat().runningToolsSince == nil)
    }

    @Test func onlyTheLastBatchCounts() {
        var t = chat()
        t.append(tool("a", status: "done", at: 6))
        t.append(tool("b", status: "done", at: 7))
        t.append(ChatTurn(role: .assistant, text: "", toolCalls: [ToolCall(id: "c", name: "adjust", arguments: "{}")],
                          date: t0.addingTimeInterval(400)))
        t.append(tool("c", status: "running", at: 401))
        #expect(t.runningToolsSince == t0.addingTimeInterval(401))
    }
}
