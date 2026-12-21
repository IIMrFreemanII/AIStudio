import Agent
import LLMClient
import MGDesign
import SwiftUI
import ChatKit

enum FlowFormat {
    /// "42s", "3m 05s", "1h 02m".
    static func duration(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds))
        if s < 60 { return "\(s)s" }
        if s < 3600 { return "\(s / 60)m " + String(format: "%02d", s % 60) + "s" }
        return "\(s / 3600)h " + String(format: "%02d", (s % 3600) / 60) + "m"
    }

    /// "850", "12.3k", "1.2M".
    static func tokens(_ n: Int) -> String {
        if n < 1000 { return "\(n)" }
        if n < 1_000_000 { return String(format: "%.1fk", Double(n) / 1000) }
        return String(format: "%.1fM", Double(n) / 1_000_000)
    }

    static func cost(_ usd: Double) -> String { String(format: "≈ $%.2f GPU", usd) }
    static let costHelp = "Estimate: run time × the GPU's price. Parallel agents share the GPU."

    static func tint(_ status: FlowStatus) -> Color {
        switch status {
        case .running: return MG.accent
        case .done: return MG.success
        case .failed: return MG.destructive
        case .stopped: return MG.secondaryLabel
        }
    }

    static func tint(_ status: FlowAgentStatus) -> Color {
        switch status {
        case .running: return MG.accent
        case .done, .cached: return MG.success
        case .failed: return MG.destructive
        case .stopped: return MG.secondaryLabel
        }
    }

    /// Phase titles in order: the meta's, then any the agents named.
    static func phases(_ run: FlowRun) -> [String] {
        var out = run.meta.phases
        for a in run.agents { if let p = a.phase, !out.contains(p) { out.append(p) } }
        return out
    }
}

struct FlowStatusGlyph: View {
    let status: FlowStatus

    var body: some View {
        switch status {
        case .running: MGSpinner().controlSize(.mini)
        case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(MG.success)
        case .failed: Image(systemName: "xmark.circle.fill").foregroundStyle(MG.destructive)
        case .stopped: Image(systemName: "stop.circle.fill").foregroundStyle(MG.secondaryLabel)
        }
    }
}

/// Elapsed time and estimated cost of a run, live while it runs.
struct FlowClock: View {
    let run: FlowRun
    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { ctx in
            let now = run.isFinished ? (run.endedAt ?? ctx.date) : ctx.date
            HStack(spacing: 8) {
                Text(FlowFormat.duration(now.timeIntervalSince(run.startedAt))).monospacedDigit()
                if let c = run.estimatedCost(now: now) {
                    Text(FlowFormat.cost(c)).monospacedDigit().mgHelp(FlowFormat.costHelp)
                }
            }
        }
    }
}
