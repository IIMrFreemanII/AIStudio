import AIStudioAppCore
import AppKit
import ChatKit
import LLMClient

extension SmokeTest {
    /// `--perf-chats [pairs]` (no server): two chats with long Markdown replies (headings, lists, code, tables,
    /// thinking), switched back and forth, then scrolled top to bottom, and a streamed reply. Prints how long each
    /// switch and each scroll step takes to build, lay out and draw in the window's tree (`runPerfChatsTree`). A
    /// measurement, not a pass/fail check: it exits 0 unless the window is missing.
    static func runPerfChats(_ model: AppModel) async -> Bool {
        await runPerfChatsTree(model)
    }

    /// A long chat like a real one: questions and Markdown answers with thinking, each a few KB.
    static func perfTranscript(title: String, pairs: Int, seed: Int) -> ChatTranscript {
        var t = ChatTranscript(title: title, serverID: "perf", modelID: "perf-model")
        for i in 0..<pairs {
            let n = i + seed * 1000
            t.append(ChatTurn(role: .user, text: "Question \(n): how should I structure part \(i) of the plan, and what are the trade-offs?"))
            var r = ChatTurn(role: .assistant, text: perfAnswer(n), reasoning: String(repeating: "Considering option \(n): the user wants a plan with steps and trade-offs. ", count: 12))
            r.thinkingSeconds = 3
            r.model = "perf-model"
            t.append(r)
        }
        return t
    }

    static func perfAnswer(_ n: Int) -> String {
        var s = "## Part \(n): the plan\n\nHere is a **structured** approach with `concrete` steps, trade-offs and a sample. "
            + "Each step builds on the previous one, so work through them in order and *check* the result before moving on.\n\n"
        s += "### Steps\n\n"
        for k in 1...8 {
            s += "\(k). **Step \(k)**: read the `section_\(k)` notes, write a short summary, and link it to [the docs](https://example.com/\(n)/\(k)).\n"
        }
        s += "\n### Things to watch\n\n"
        for k in 1...6 { s += "- Item \(k): keep the *scope* small and measure `metric_\(k)` weekly.\n" }
        s += "  - A nested point that is long enough to wrap onto a second line, so the indent of wrapped list lines shows how it lines up under the text.\n"
        s += "\n```swift\n"
        for k in 0..<22 { s += "let value\(k) = compute(step: \(k), seed: \(n)) // keeps the pipeline \(k) deterministic\n" }
        s += "```\n\n| Option | Cost | Time | Risk |\n|---|---|---|---|\n"
        for k in 1...6 { s += "| Option \(k) | $\(k * 10) | \(k) weeks | \(k % 3 == 0 ? "high" : "low") |\n" }
        s += "\n> Tip: revisit this part after two weeks and adjust the plan.\n\nIn short, start small, measure, and iterate."
        return s
    }
}
