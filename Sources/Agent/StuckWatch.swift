import Foundation

/// Notices an agent going round in circles within one reply, and writes it a note: the same error coming back from its
/// tools again and again, or a to-do list that stops moving. Each note is given once a reply. Weaker models otherwise
/// try variation after variation of a fix that can't work (a test run spent 45 steps on one build-plugin error).
public struct StuckWatch: Sendable {
    /// The same error this many times (in different tool results) earns a note.
    public static let repeatLimit = 3
    /// Steps without a change to an unfinished to-do list that earn a note.
    public static let stallSteps = 20
    /// The same tool failing this many times in a row (whatever its message) earns a note: an edit_file whose
    /// old_text never matches says so without the word "error".
    public static let failLimit = 3

    private var errorCounts: [String: Int] = [:]
    private var warnedErrors: Set<String> = []
    private var lastTodos: [ToolContext.Todo]?
    private var stepsSinceTodoChange = 0
    private var warnedStall = false
    private var failStreak: [String: Int] = [:]
    private var warnedTools: Set<String> = []

    public init() {}

    /// Takes one step's tool results and the to-do list after them; returns the notes to give the model (most often
    /// none).
    public mutating func record(outputs: [String], todos: [ToolContext.Todo],
                                failures: [(tool: String, failed: Bool)] = []) -> [String] {
        var notes: [String] = []
        for f in failures {
            failStreak[f.tool] = f.failed ? failStreak[f.tool, default: 0] + 1 : 0
        }
        if let tool = failStreak.filter({ $0.value >= Self.failLimit && !warnedTools.contains($0.key) }).keys.sorted().first {
            warnedTools.insert(tool)
            let tip = tool == "edit_file" || tool == "multi_edit"
                ? " Read the file again and copy old_text exactly from it (whitespace included), or rewrite the file with write_file."
                : " Change the approach instead of retrying it."
            notes.append("(Note from AIStudio, not from the user: \(tool) has failed \(failStreak[tool]!) times in a row.\(tip))")
        }
        var repeated: String?
        for output in outputs {
            for line in Set(Self.errorLines(output)) {
                errorCounts[line, default: 0] += 1
                if repeated == nil, errorCounts[line]! >= Self.repeatLimit, !warnedErrors.contains(line) { repeated = line }
            }
        }
        if let line = repeated {
            warnedErrors.insert(line)
            notes.append("(Note from AIStudio, not from the user: the same error has come back \(errorCounts[line]!) times: \"\(line)\". Don't try more variations of the same fix. Step back: take a simpler way to the goal that avoids this problem, check how it's meant to work, or ask the user.)")
        }
        if todos != lastTodos {
            lastTodos = todos
            stepsSinceTodoChange = 0
            warnedStall = false
        } else {
            stepsSinceTodoChange += 1
        }
        if !warnedStall, stepsSinceTodoChange >= Self.stallSteps, todos.contains(where: { $0.status != "completed" }) {
            warnedStall = true
            notes.append("(Note from AIStudio, not from the user: the to-do list hasn't changed in \(stepsSinceTodoChange) steps. If the current step is stuck, take a simpler way or ask the user; otherwise update the list so the user can see the progress.)")
        }
        return notes
    }

    /// The note for the last request of a reply that ran out of steps (sent without tools).
    public static func stepLimitNote(_ steps: Int) -> String {
        "(Note from AIStudio, not from the user: this reply has used all its \(steps) steps. Don't call tools now. In a few lines, tell the user what you've done, what's left, and what's blocking you or what you'd like them to decide; they'll say how to continue.)"
    }

    /// The error lines of a tool result, each from "error" on, lowercased, digits as #: the same compiler error at
    /// another line or column reads the same. Generic lines ("1 error generated.") are left out.
    static func errorLines(_ text: String) -> [String] {
        var lines: [String] = []
        for raw in text.split(whereSeparator: \.isNewline) {
            let lower = raw.lowercased()
            guard let r = lower.range(of: "error") else { continue }
            var line = String(lower[r.lowerBound...])
            line = String(line.map { $0.isNumber ? "#" : $0 }).trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("errors generated") || line.hasPrefix("error generated") || line.count < 16 { continue }
            lines.append(String(line.prefix(160)))
        }
        return lines
    }
}
