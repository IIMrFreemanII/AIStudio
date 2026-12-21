import Agent
import Foundation
import LLMClient

/// How an agent's work shows in the transcript, as in Claude Code: its text at full size, each tool call as a step
/// row (a line, a short result under it) where it happened, and back-to-back look calls (reads, searches) as one line
/// that opens to them. Nothing folds away when the run ends; a status line under the newest step says what it does.
package struct StepLayout {
    /// Tool results by call ID.
    var results: [String: ChatTurn]
    /// The call waiting for permission.
    var asking: String?
    /// The chat has the status line (agent chats): a reply waiting for the model gets no waiting line of its own.
    package var statusLine: Bool

    package init(results: [String: ChatTurn], asking: String? = nil, statusLine: Bool = true) {
        self.results = results; self.asking = asking; self.statusLine = statusLine
    }

    /// Calls shown as full cards where they happen: the user answers them or their content is the point.
    static let cardTools: Set<String> = ["ask_user", "exit_plan", "show_widget", "propose_session", "flow", "draft"]

    /// Look tools that group (a screenshot keeps its own row: its picture is the point).
    static let groupTools: Set<String> = ToolCard.lookTools.subtracting(["ui_screenshot"])

    /// A call that joins a look group: a look tool that didn't fail and isn't waiting for permission.
    package func groups(_ call: ToolCall) -> Bool {
        guard Self.groupTools.contains(call.name), call.id != asking else { return false }
        let s = results[call.id]?.toolStatus
        return s != "failed" && s != "denied"
    }
}

/// Back-to-back look calls as one row: "Read 3 files, searched 2 patterns"; opened, the calls (and the thinking of the
/// replies they came in).
package struct LookGroupInfo {
    /// Its open state in `ChatDocument.openRuns`.
    package let key: String
    package let calls: [ToolCall]
    /// The replies its calls came in, in order.
    package let turns: [ChatTurn]
}

/// "0:42" and "2 min 14 s".
package enum StepClock {
    package static func clock(_ s: Double) -> String {
        let t = max(0, Int(s))
        return "\(t / 60):\(String(format: "%02d", t % 60))"
    }

    package static func duration(_ s: Double) -> String {
        s < 60 ? "\(max(1, Int(s.rounded()))) s" : "\(Int(s) / 60) min \(Int(s) % 60) s"
    }
}
