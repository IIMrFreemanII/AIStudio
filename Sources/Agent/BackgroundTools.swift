import Foundation
import LLMClient

/// The message for an id that isn't a background command of this chat.
private func unknownJob(_ id: String, _ ctx: ToolContext) -> ToolOutput {
    let running = ctx.jobs?.running.map(\.id) ?? []
    let tail = running.isEmpty ? "None are running." : "Running: \(running.joined(separator: ", "))."
    return ToolOutput("There is no background command \(id). \(tail)", isError: true)
}

/// Reads the new output of a background command.
public struct CommandOutputTool: AgentTool {
    public init() {}
    public let name = "command_output"
    public let description = "Read the new output of a background command (since the last read) and whether it's still running."
    public var parameters: JSONValue {
        schema(["id": ("string", "The job id, like job1"),
                "wait": ("integer", "Seconds (0 to 60) to wait for new output or for it to end. Default 0.")],
               required: ["id"])
    }
    public let effect = ToolEffect.read

    public func preview(_ args: ToolArgs, _ ctx: ToolContext) throws -> ToolPreview {
        let id = try args.required("id")
        return ToolPreview(kind: .command, title: "Output of \(id)", paths: [ctx.root])
    }

    public func run(_ args: ToolArgs, _ ctx: ToolContext) async throws -> ToolOutput {
        let id = try args.required("id")
        guard let job = ctx.jobs?.job(id) else { return unknownJob(id, ctx) }
        let wait = min(60, max(0, args.int("wait") ?? 0))
        let deadline = Date().addingTimeInterval(TimeInterval(wait))
        var output = job.readNew()
        while output.isEmpty, job.isRunning, Date() < deadline {
            try? await Task.sleep(nanoseconds: 200_000_000)
            if Task.isCancelled { break }
            output = job.readNew()
        }
        if output.isEmpty, !job.isRunning { output = job.readNew() }
        let head: String
        if let status = job.status {
            head = "\(id): ended with exit status \(status)"
        } else {
            head = "\(id): running (\(Int(Date().timeIntervalSince(job.started))) s)"
        }
        return ToolOutput(head + "\n" + (output.isEmpty ? "(no new output)" : output))
    }
}

/// Waits for a background command to print a line, end, or time out.
public struct WaitForOutputTool: AgentTool {
    public init() {}
    public let name = "wait_for_output"
    public let description = "Wait for a background command: until a new output line matches pattern (a regular expression), or until it ends when there's no pattern, or until timeout_seconds pass. Returns the matching lines and the latest output. Use it instead of polling command_output."
    public var parameters: JSONValue {
        schema(["job": ("string", "The background command's id, like job1"),
                "pattern": ("string", "A regular expression matched against each new output line. Absent: wait until the command ends."),
                "timeout_seconds": ("integer", "How long to wait at most (default 600, at most 1800)")],
               required: ["job"])
    }
    public let effect = ToolEffect.read

    public func preview(_ args: ToolArgs, _ ctx: ToolContext) throws -> ToolPreview {
        let job = try args.required("job")
        let what = args.string("pattern").map { " to print /\($0)/" } ?? " to finish"
        return ToolPreview(kind: .read, title: "Wait for \(job)" + what)
    }

    public func run(_ args: ToolArgs, _ ctx: ToolContext) async throws -> ToolOutput {
        let id = try args.required("job")
        guard let job = ctx.jobs?.job(id) else { return unknownJob(id, ctx) }
        var regex: NSRegularExpression?
        if let p = args.string("pattern"), !p.isEmpty {
            do { regex = try NSRegularExpression(pattern: p) } catch { throw ToolError("invalid regular expression: \(p)") }
        }
        let timeout = min(1800, max(1, args.int("timeout_seconds") ?? 600))
        let start = Date()
        let deadline = start.addingTimeInterval(TimeInterval(timeout))
        var all = ""
        var partial = ""
        var matches: [String] = []
        var head: String?
        func elapsed() -> Int { Int(Date().timeIntervalSince(start)) }
        func take(_ chunk: String) {
            all += chunk
            partial += chunk
            var lines = partial.components(separatedBy: "\n")
            partial = lines.removeLast()
            guard let regex else { return }
            for l in lines where regex.firstMatch(in: l, range: NSRange(l.startIndex..., in: l)) != nil { matches.append(l) }
        }
        while true {
            if Task.isCancelled { return ToolOutput("Stopped waiting.") }
            take(job.readNew())
            if !matches.isEmpty { head = "\(id) printed a matching line after \(elapsed()) s."; break }
            if !job.isRunning {
                take(job.readNew())
                // A last line without a newline counts too.
                if !partial.isEmpty { take("\n") }
                if !matches.isEmpty { head = "\(id) printed a matching line after \(elapsed()) s." }
                else { head = "\(id) ended with status \(job.status ?? 0) after \(elapsed()) s." }
                break
            }
            if Date() >= deadline { head = "Still running after \(elapsed()) s (timed out)."; break }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        var out = head ?? ""
        if !matches.isEmpty { out += "\nMatching lines:\n" + matches.prefix(20).joined(separator: "\n") }
        let latest = all.components(separatedBy: "\n").suffix(40).joined(separator: "\n")
        let clipped = latest.count > 10_000 ? String(latest.suffix(10_000)) : latest
        if !clipped.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { out += "\nLatest output:\n" + clipped }
        return ToolOutput(out)
    }
}

/// Stops a background command and everything it started.
public struct StopCommandTool: AgentTool {
    public init() {}
    public let name = "stop_command"
    public let description = "Stop a background command and everything it started."
    public var parameters: JSONValue { schema(["id": ("string", "The job id, like job1")], required: ["id"]) }
    public let effect = ToolEffect.read

    public func preview(_ args: ToolArgs, _ ctx: ToolContext) throws -> ToolPreview {
        let id = try args.required("id")
        return ToolPreview(kind: .command, title: "Stop \(id)", paths: [ctx.root])
    }

    public func run(_ args: ToolArgs, _ ctx: ToolContext) async throws -> ToolOutput {
        let id = try args.required("id")
        guard let job = ctx.jobs?.job(id) else { return unknownJob(id, ctx) }
        job.stop()
        for _ in 0..<30 where job.isRunning {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        let output = job.readNew()
        return ToolOutput("Stopped \(id)." + (output.isEmpty ? "" : "\n" + output))
    }
}
