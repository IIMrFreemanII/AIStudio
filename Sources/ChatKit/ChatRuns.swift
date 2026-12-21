import Agent
import Foundation
import LLMClient

// The chat's logic the MetalGraphics surface and its mirror use (no UI): a transcript's agent runs and the composer's
// suggestions. The SwiftUI chat that first held them is gone (phase 5.10 removed its last user, the Studio panel).

/// The agent runs in the shown messages: the replies between two of your messages (session reports and flow results
/// count as messages too). The last reply of each run gets the run's buttons and stats.
package struct AgentRuns {
    /// Each run's replies, by the id of its last reply.
    package var steps: [UUID: [ChatTurn]] = [:]
    /// The newest run's last reply (its buttons stay shown).
    package var latest: Set<UUID> = []
    /// Mid-run replies with nothing under them (no error, no other versions; their calls are rows of their own).
    package var bare: Set<UUID> = []

    package init(_ shown: [ChatTurn], transcript: ChatTranscript) {
        var current: [ChatTurn] = []
        func close() {
            guard let last = current.last else { return }
            steps[last.id] = current
            for t in current.dropLast() where t.error == nil && transcript.siblings(of: t.id).count <= 1 {
                bare.insert(t.id)
            }
            current = []
        }
        for t in shown {
            if t.role == .assistant { current.append(t) } else { close() }
        }
        close()
        if let last = shown.last(where: { $0.role == .assistant }) { latest.insert(last.id) }
    }
}

/// A line of the composer's suggestion list: a skill for "/", a project file for "@".
package struct ComposerSuggestion: Identifiable, Equatable {
    package var id: String { label }
    package let label: String
    package let detail: String
    /// A file's path (its icon).
    package var file: String?
    /// The draft once it's chosen.
    package let draft: String

    init(label: String, detail: String, draft: String) {
        self.label = label
        self.detail = detail
        self.draft = draft
    }

    init(file: String, draft: String) {
        label = (file as NSString).lastPathComponent
        let folder = (file as NSString).deletingLastPathComponent
        detail = folder
        self.file = file
        self.draft = draft
    }
}

package enum ComposerSuggestions {
    /// The skills and /compact that match a "/" draft, until the command is followed by a space.
    package static func slash(_ draft: String, skills: [Skill], commands: [(name: String, detail: String)] = []) -> [ComposerSuggestion] {
        let typed = draft.dropFirst().prefix { !$0.isWhitespace }.lowercased()
        guard !draft.contains(where: \.isWhitespace) else { return [] }
        let fixed = [(name: "compact", detail: "Summarize the conversation to free up context"),
                     (name: "memory", detail: "Show and edit what the agent remembers"),
                     (name: "schedule", detail: "Send a prompt into this chat on a timer")]
        let taken = Set((fixed + commands).map(\.name))
        let all = fixed + commands
            + skills.filter { $0.userInvocable && !taken.contains($0.name) }.map { (name: $0.name, detail: $0.description.replacingOccurrences(of: "\n", with: " ")) }
        return all.filter { typed.isEmpty || $0.name.lowercased().hasPrefix(typed) }.prefix(8)
            .map { ComposerSuggestion(label: "/" + $0.name, detail: $0.detail, draft: "/\($0.name) ") }
    }

    /// The word after an "@" at the end of the draft (the "@" starts the draft or follows a space), nil when there's
    /// none: "fix @gre" → "gre"; "mail a@b" → nil.
    package static func mentionQuery(_ draft: String) -> String? {
        guard let at = draft.lastIndex(of: "@") else { return nil }
        if at > draft.startIndex, !draft[draft.index(before: at)].isWhitespace { return nil }
        let word = draft[draft.index(after: at)...]
        guard !word.contains(where: { $0.isWhitespace || $0 == "`" }) else { return nil }
        return String(word)
    }

    /// The draft with its trailing "@word" replaced by the path in backticks (as Mention in Message writes it).
    package static func accept(mention path: String, in draft: String) -> String {
        guard let at = draft.lastIndex(of: "@") else { return draft }
        return String(draft[..<at]) + "`\(path)` "
    }
}
