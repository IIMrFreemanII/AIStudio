import Foundation
import LLMClient

/// A model engine's state in words: the label and the tooltip of the engine chip (cold, waiting for a GPU, loading
/// with progress, ready with price, failed). No UI: the chat header's SwiftUI `EngineChip` and the Servers panel's
/// MetalGraphics rows both say it this way.
package struct EngineText {
    package let status: LLMStatus?
    package let model: LLMModel?
    package var streaming = false
    /// When the wait began (the reply's request, else the server's boot time): starting and loading show the time
    /// so far.
    package var since: Date? = nil
    /// "$1.12 so far" (the GPU's warm period) in the label.
    package var showsCost = true

    package init(status: LLMStatus?, model: LLMModel?, streaming: Bool = false, since: Date? = nil, showsCost: Bool = true) {
        self.status = status; self.model = model; self.streaming = streaming; self.since = since; self.showsCost = showsCost
    }

    /// The state the chip shows ("cold" when there is none).
    package var state: String { status?.state ?? "cold" }

    package var helpText: String { help(state) }

    package func label(_ s: String, now: Date = Date(), cost: Bool? = nil) -> String {
        let withCost = cost ?? showsCost
        let gpu = status?.count.map { c in c > 1 ? "\(c)× \(status?.gpu ?? "")" : status?.gpu ?? "" } ?? model?.gpuLabel ?? ""
        // "1:20" so far while it starts.
        let waited = since.map { d -> String in
            let t = max(0, Int(now.timeIntervalSince(d)))
            return " · " + String(format: "%d:%02d", t / 60, t % 60)
        } ?? ""
        switch s {
        case "starting": return (status?.phase ?? "Waiting for a GPU") + waited + usually
        case "loading":
            if let p = status?.progress, p < 1 { return "\(status?.phase ?? "Loading") \(Int(p * 100))%" + waited + usually }
            return (status?.phase ?? "Loading") + waited + usually
        case "ready":
            var parts = [streaming ? "Generating" : "Ready", gpu]
            if withCost, let c = status?.costUSD, c > 0 { parts.append(String(format: "$%.2f so far", c)) }
            return parts.filter { !$0.isEmpty }.joined(separator: " · ")
        case "failed": return "Failed to start"
        case "stopping":
            var parts = ["Shutting down", gpu]
            if withCost, let c = status?.costUSD, c > 0 { parts.append(String(format: "$%.2f so far", c)) }
            return parts.filter { !$0.isEmpty }.joined(separator: " · ")
        default:
            // Cold: the GPU it starts on next (its settings), not the one its last start used.
            let next = model?.gpuLabel ?? gpu
            return next.isEmpty ? "Cold" : "Cold · \(next)"
        }
    }

    /// " · usually ~3 min" while starting, once the model has started before.
    var usually: String {
        guard let t = status?.coldStart?.typicalSeconds else { return "" }
        return " · usually ~" + ColdStartRecord.duration(t >= 60 ? (t / 60).rounded() * 60 : t)
    }

    /// "Last start: 3 min 12 s (Waiting for a GPU 20 s · Loading weights 2 min …)".
    var lastStart: String? {
        guard let last = status?.coldStart?.last else { return nil }
        let how = last.how == "snapshot" ? ", from a snapshot" : ""
        return "Last start: \(ColdStartRecord.duration(last.seconds))\(how) (\(last.breakdown))."
    }

    package func help(_ s: String) -> String {
        switch s {
        case "failed": return status?.error ?? "The model didn't start"
        case "ready":
            let rate = (status?.usdPerSecond ?? 0) * 3600
            let run = rate > 0 ? String(format: "Running: $%.2f an hour while warm. It shuts down a few minutes after the last message.", rate)
                : "Running."
            let spent = (status?.costUSD ?? 0) > 0
                ? String(format: "$%.2f so far since it started, for every chat.", status?.costUSD ?? 0) : nil
            return [run, spent, lastStart].compactMap { $0 }.joined(separator: "\n")
        case "stopping":
            return "Shutting the GPU down: it finishes the replies in progress, then stops (usually 15–25 s). Billing ends when it's gone."
        case "cold":
            return ["No GPU running: the first message starts one (big models take a few minutes).", lastStart]
                .compactMap { $0 }.joined(separator: "\n")
        default:
            return ["Starting the model" + (status?.bootSeconds.map { " (\(ColdStartRecord.duration($0)) so far)" } ?? "") + ".",
                    lastStart].compactMap { $0 }.joined(separator: "\n")
        }
    }
}
