import Foundation

/// One tool call as logged: no argument values, only their names (so nothing private is kept).
public struct ToolCallRecord: Codable, Equatable, Sendable {
    public var date: Date
    /// `AgentConfig.logLabel`: which agent made the call.
    public var agent: String
    public var model: String
    public var tool: String
    public var status: ToolStatus
    /// Wall time of the call.
    public var ms: Int
    public var outputChars: Int
    /// Failed or denied calls: the first 300 characters of the output.
    public var error: String?
    /// Sorted top-level argument names.
    public var argKeys: [String]

    public init(date: Date = Date(), agent: String, model: String, tool: String, status: ToolStatus, ms: Int,
                outputChars: Int, error: String? = nil, argKeys: [String] = []) {
        self.date = date
        self.agent = agent
        self.model = model
        self.tool = tool
        self.status = status
        self.ms = ms
        self.outputChars = outputChars
        self.error = error
        self.argKeys = argKeys
    }
}

/// A local log of every agent tool call (`tool-calls.jsonl`, one JSON object per line), to see which tools models
/// misuse. Nothing leaves the Mac. When the file reaches `maxBytes` it becomes `tool-calls.1.jsonl`.
public actor ToolCallLog {
    /// ~/Library/Application Support/AIStudio/logs (a temporary folder under unit tests, so they never write there).
    public static let shared: ToolCallLog = {
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return ToolCallLog(folder: FileManager.default.temporaryDirectory
                .appendingPathComponent("AIStudio-test-logs-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true))
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return ToolCallLog(folder: support.appendingPathComponent("AIStudio/logs", isDirectory: true))
    }()

    public let maxBytes: Int
    private let folder: URL
    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.sortedKeys]
        return e
    }()

    public init(folder: URL, maxBytes: Int = 5 * 1024 * 1024) {
        self.folder = folder
        self.maxBytes = maxBytes
    }

    public nonisolated var fileURL: URL { folder.appendingPathComponent("tool-calls.jsonl") }
    private nonisolated var olderURL: URL { folder.appendingPathComponent("tool-calls.1.jsonl") }

    public func append(_ r: ToolCallRecord) {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let size = (try? fm.attributesOfItem(atPath: fileURL.path)[.size] as? Int) ?? 0
            if size >= maxBytes {
                try? fm.removeItem(at: olderURL)
                try fm.moveItem(at: fileURL, to: olderURL)
            }
            var line = try encoder.encode(r)
            line.append(0x0A)
            if !fm.fileExists(atPath: fileURL.path) { fm.createFile(atPath: fileURL.path, contents: nil) }
            let h = try FileHandle(forWritingTo: fileURL)
            defer { try? h.close() }
            try h.seekToEnd()
            try h.write(contentsOf: line)
        } catch {}
    }

    /// Oldest first; lines that don't decode are skipped.
    public func records() -> [ToolCallRecord] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var out: [ToolCallRecord] = []
        for url in [olderURL, fileURL] {
            guard let data = try? Data(contentsOf: url) else { continue }
            for line in data.split(separator: 0x0A) {
                if let r = try? decoder.decode(ToolCallRecord.self, from: Data(line)) { out.append(r) }
            }
        }
        return out
    }

    public func clear() {
        try? FileManager.default.removeItem(at: fileURL)
        try? FileManager.default.removeItem(at: olderURL)
    }
}

public struct ErrorCount: Equatable, Sendable {
    public var message: String
    public var count: Int
}

public struct ToolStat: Equatable, Sendable {
    public var tool: String
    public var calls: Int
    public var failed: Int
    public var denied: Int
    /// failed / calls (a denial is the user's choice, not a misuse).
    public var failureRate: Double
    /// Up to 3, most common first.
    public var topErrors: [ErrorCount]
}

public enum ToolCallStats {
    /// Per tool; sorted by failures, then calls, then name.
    public static func summarize(_ records: [ToolCallRecord], model: String? = nil, agent: String? = nil) -> [ToolStat] {
        var byTool: [String: [ToolCallRecord]] = [:]
        for r in records where (model == nil || r.model == model) && (agent == nil || r.agent == agent) {
            byTool[r.tool, default: []].append(r)
        }
        let stats = byTool.map { tool, rs -> ToolStat in
            let failed = rs.filter { $0.status == .failed }
            var counts: [String: Int] = [:]
            for r in failed { counts[normalize(r.error ?? ""), default: 0] += 1 }
            let top = counts.map { ErrorCount(message: $0.key, count: $0.value) }
                .sorted { $0.count != $1.count ? $0.count > $1.count : $0.message < $1.message }
            return ToolStat(tool: tool, calls: rs.count, failed: failed.count,
                            denied: rs.filter { $0.status == .denied }.count,
                            failureRate: Double(failed.count) / Double(rs.count), topErrors: Array(top.prefix(3)))
        }
        return stats.sorted {
            if $0.failed != $1.failed { return $0.failed > $1.failed }
            if $0.calls != $1.calls { return $0.calls > $1.calls }
            return $0.tool < $1.tool
        }
    }

    /// Groups similar messages: first line, numbers as "#", quoted text as "…", paths as "<path>", at most 120 characters.
    public static func normalize(_ error: String) -> String {
        var s = String(error.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "\n", omittingEmptySubsequences: false).first ?? "")
        func sub(_ pattern: String, _ with: String) {
            s = s.replacingOccurrences(of: pattern, with: with, options: .regularExpression)
        }
        // Apostrophes inside words ("isn't") are not quotes: a quote opens after a space or bracket.
        sub(#"(?<=^|[\s(\[:=])'[^']*'"#, "…")
        sub(#""[^"]*""#, "…")
        sub(#"[^\s()\[\]…,;:]*/[^\s()\[\]…,;]*"#, "<path>")
        sub(#"\d+"#, "#")
        sub(#"\s+"#, " ")
        return String(s.trimmingCharacters(in: .whitespaces).prefix(120))
    }
}
