import Foundation
import LLMClient

// Wake-ups (`wake_me`) and scheduled chat prompts: the pure parts. The app sends the messages (ChatKit).

public enum WakeTime {
    /// in_minutes (1…1440) wins; else `at`: ISO 8601 ("2026-12-06T09:30:00Z" or with offset) or "HH:MM" local (today,
    /// or tomorrow if that's past). Nil when neither is valid.
    public static func resolve(inMinutes: Double?, at: String?, now: Date, calendar: Calendar = .current) -> Date? {
        if let m = inMinutes {
            guard m >= 1, m <= 1440 else { return nil }
            return now.addingTimeInterval(m * 60)
        }
        guard let at = at?.trimmingCharacters(in: .whitespaces), !at.isEmpty else { return nil }
        let iso = ISO8601DateFormatter()
        if let d = iso.date(from: at) { return d }
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = iso.date(from: at) { return d }
        let parts = at.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, let h = Int(parts[0]), let m = Int(parts[1]), (0..<24).contains(h), (0..<60).contains(m),
              let today = calendar.date(bySettingHour: h, minute: m, second: 0, of: now) else { return nil }
        return today > now ? today : calendar.date(byAdding: .day, value: 1, to: today)
    }
}

/// Asks to be woken later: the chat gets a message with the note at that time.
public struct WakeMeTool: AgentTool {
    public init() {}
    public let name = "wake_me"
    public let description = "Ask to be woken later: this chat gets a message with your note at that time (the app must be running). Use it to check back on long jobs (renders, training, cloud GPU runs) instead of waiting. After calling it, end your reply."
    public var parameters: JSONValue {
        schema(["in_minutes": ("number", "Minutes from now (1 to 1440)"),
                "at": ("string", "A time: ISO 8601 (2026-12-06T09:30:00Z or with an offset) or HH:MM local time (today, or tomorrow if past)"),
                "note": ("string", "What to do when woken")],
               required: ["note"])
    }
    public let effect = ToolEffect.read

    private func time(_ args: ToolArgs) -> Date? {
        let minutes = args.raw["in_minutes"].flatMap { ($0 as? Double) ?? ($0 as? Int).map(Double.init) ?? ($0 as? String).flatMap(Double.init) }
        return WakeTime.resolve(inMinutes: minutes, at: args.string("at"), now: Date())
    }

    private static func clock(_ d: Date, weekday: Bool = false) -> String {
        let f = DateFormatter()
        f.dateFormat = weekday ? "EEE HH:mm" : "HH:mm"
        return f.string(from: d)
    }

    public func preview(_ args: ToolArgs, _ ctx: ToolContext) throws -> ToolPreview {
        ToolPreview(kind: .read, title: "Wake me" + (time(args).map { " at " + Self.clock($0) } ?? ""))
    }

    public func run(_ args: ToolArgs, _ ctx: ToolContext) async throws -> ToolOutput {
        let note = try args.required("note")
        guard let at = time(args) else { throw ToolError("give in_minutes (1–1440) or at (ISO time or HH:MM)") }
        guard let schedule = ctx.scheduleWake else { throw ToolError("Wake-ups don't work in this chat.") }
        schedule(Wakeup(at: at, note: note))
        return ToolOutput("I'll wake this chat at \(Self.clock(at, weekday: true)) with: \(note). End your reply now.")
    }
}

/// A prompt sent into a chat on a timer.
public struct ChatSchedule: Codable, Equatable, Identifiable, Sendable {
    public enum Repeat: Codable, Equatable, Sendable {
        case every(minutes: Int)
        case daily(hour: Int, minute: Int)
    }

    public var id: UUID
    public var chatID: UUID
    public var prompt: String
    public var repeats: Repeat
    public var enabled: Bool
    public var lastRun: Date?
    public var nextRun: Date

    public init(id: UUID = UUID(), chatID: UUID, prompt: String, repeats: Repeat, enabled: Bool = true,
                lastRun: Date? = nil, nextRun: Date) {
        self.id = id
        self.chatID = chatID
        self.prompt = prompt
        self.repeats = repeats
        self.enabled = enabled
        self.lastRun = lastRun
        self.nextRun = nextRun
    }

    /// every: after + minutes (at least 5); daily: the next HH:MM strictly after `after`.
    public static func next(after: Date, _ r: Repeat, calendar: Calendar = .current) -> Date {
        switch r {
        case .every(let minutes):
            return after.addingTimeInterval(TimeInterval(max(5, minutes)) * 60)
        case .daily(let hour, let minute):
            let c = DateComponents(hour: min(23, max(0, hour)), minute: min(59, max(0, minute)), second: 0)
            return calendar.nextDate(after: after, matching: c, matchingPolicy: .nextTime) ?? after.addingTimeInterval(86_400)
        }
    }

    /// "Every 30 min", "Every 2 h", "Daily at 09:00".
    public var repeatText: String {
        switch repeats {
        case .every(let m): return m % 60 == 0 && m >= 60 ? "Every \(m / 60) h" : "Every \(m) min"
        case .daily(let h, let m): return String(format: "Daily at %02d:%02d", h, m)
        }
    }
}

/// The schedules on disk.
public struct ScheduleStore {
    public var file: URL

    public static var defaultFile: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AIStudio/schedules.json")
    }

    public init(file: URL = ScheduleStore.defaultFile) { self.file = file }

    public func load() -> [ChatSchedule] {
        guard let data = try? Data(contentsOf: file) else { return [] }
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return (try? d.decode([ChatSchedule].self, from: data)) ?? []
    }

    public func save(_ s: [ChatSchedule]) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        try e.encode(s).write(to: file, options: .atomic)
    }
}

/// What is due.
public enum Due {
    /// Wake-ups at or before now.
    public static func wakeups(_ w: [Wakeup], now: Date) -> [Wakeup] { w.filter { $0.at <= now } }
    /// Enabled schedules whose nextRun is at or before now.
    public static func schedules(_ s: [ChatSchedule], now: Date) -> [ChatSchedule] { s.filter { $0.enabled && $0.nextRun <= now } }
}
