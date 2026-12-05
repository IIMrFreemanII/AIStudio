import Foundation
import LLMClient
import Testing
@testable import Agent

private var utc: Calendar {
    var c = Calendar(identifier: .gregorian)
    c.timeZone = TimeZone(identifier: "UTC")!
    return c
}

private func date(_ iso: String) -> Date { ISO8601DateFormatter().date(from: iso)! }

private final class Box<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var _v: [T] = []
    func add(_ x: T) { lock.withLock { _v.append(x) } }
    var all: [T] { lock.withLock { _v } }
}

@Suite struct SchedulesTests {
    let now = date("2026-12-05T10:00:00Z")

    @Test func wakeTimeMinutes() {
        #expect(WakeTime.resolve(inMinutes: 30, at: "12:00", now: now, calendar: utc) == now.addingTimeInterval(1800))
        #expect(WakeTime.resolve(inMinutes: 0, at: nil, now: now, calendar: utc) == nil)
        #expect(WakeTime.resolve(inMinutes: 1441, at: nil, now: now, calendar: utc) == nil)
    }

    @Test func wakeTimeISO() {
        #expect(WakeTime.resolve(inMinutes: nil, at: "2026-12-06T09:30:00Z", now: now, calendar: utc) == date("2026-12-06T09:30:00Z"))
        #expect(WakeTime.resolve(inMinutes: nil, at: "2026-12-06T09:30:00+02:00", now: now, calendar: utc) == date("2026-12-06T07:30:00Z"))
    }

    @Test func wakeTimeClock() {
        #expect(WakeTime.resolve(inMinutes: nil, at: "12:30", now: now, calendar: utc) == date("2026-12-05T12:30:00Z"))
        #expect(WakeTime.resolve(inMinutes: nil, at: "08:00", now: now, calendar: utc) == date("2026-12-06T08:00:00Z"))
        #expect(WakeTime.resolve(inMinutes: nil, at: "25:00", now: now, calendar: utc) == nil)
        #expect(WakeTime.resolve(inMinutes: nil, at: "soon", now: now, calendar: utc) == nil)
        #expect(WakeTime.resolve(inMinutes: nil, at: nil, now: now, calendar: utc) == nil)
    }

    @Test func nextRun() {
        #expect(ChatSchedule.next(after: now, .every(minutes: 30), calendar: utc) == now.addingTimeInterval(1800))
        #expect(ChatSchedule.next(after: now, .every(minutes: 1), calendar: utc) == now.addingTimeInterval(300))
        #expect(ChatSchedule.next(after: now, .daily(hour: 12, minute: 0), calendar: utc) == date("2026-12-05T12:00:00Z"))
        #expect(ChatSchedule.next(after: now, .daily(hour: 9, minute: 0), calendar: utc) == date("2026-12-06T09:00:00Z"))
        // Strictly after: at the time itself, the next one is tomorrow.
        #expect(ChatSchedule.next(after: now, .daily(hour: 10, minute: 0), calendar: utc) == date("2026-12-06T10:00:00Z"))
    }

    @Test func storeRoundTrip() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("sched-\(UUID().uuidString)/schedules.json")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let store = ScheduleStore(file: file)
        #expect(store.load().isEmpty)
        let a = ChatSchedule(chatID: UUID(), prompt: "check the render", repeats: .every(minutes: 30), lastRun: now, nextRun: now)
        let b = ChatSchedule(chatID: UUID(), prompt: "daily", repeats: .daily(hour: 9, minute: 15), enabled: false, nextRun: now)
        try store.save([a, b])
        #expect(store.load() == [a, b])
    }

    @Test func due() {
        let w = [Wakeup(at: now.addingTimeInterval(-10), note: "a"), Wakeup(at: now, note: "b"), Wakeup(at: now.addingTimeInterval(10), note: "c")]
        #expect(Due.wakeups(w, now: now).map(\.note) == ["a", "b"])
        let chat = UUID()
        let s = [ChatSchedule(chatID: chat, prompt: "x", repeats: .every(minutes: 5), nextRun: now),
                 ChatSchedule(chatID: chat, prompt: "off", repeats: .every(minutes: 5), enabled: false, nextRun: now),
                 ChatSchedule(chatID: chat, prompt: "later", repeats: .every(minutes: 5), nextRun: now.addingTimeInterval(60))]
        #expect(Due.schedules(s, now: now).map(\.prompt) == ["x"])
    }

    @Test func wakeMeTool() async throws {
        let ctx = ToolContext(root: try tempProject())
        let box = Box<Wakeup>()
        ctx.scheduleWake = { box.add($0) }
        let out = try await WakeMeTool().run(try ToolArgs(json: #"{"in_minutes":20,"note":"check the render"}"#), ctx)
        #expect(!out.isError)
        #expect(out.text.contains("check the render"))
        #expect(out.text.contains("End your reply"))
        #expect(box.all.count == 1)
        #expect(box.all[0].note == "check the render")
        #expect(abs(box.all[0].at.timeIntervalSinceNow - 1200) < 5)

        await #expect(throws: ToolError.self) { _ = try await WakeMeTool().run(try ToolArgs(json: #"{"note":"x"}"#), ctx) }
        let bare = ToolContext(root: try tempProject())
        await #expect(throws: ToolError.self) { _ = try await WakeMeTool().run(try ToolArgs(json: #"{"in_minutes":5,"note":"x"}"#), bare) }
    }

    @Test func waitForOutputMatches() async throws {
        let ctx = ToolContext(root: try tempProject())
        let jobs = BackgroundJobs()
        defer { jobs.stopAll() }
        ctx.jobs = jobs
        let job = try jobs.start("for i in 1 2 3; do echo line $i; sleep 0.3; done; echo READY; sleep 5", cwd: ctx.root)
        let start = Date()
        let out = try await WaitForOutputTool().run(try ToolArgs(json: #"{"job":"\#(job.id)","pattern":"READY","timeout_seconds":30}"#), ctx)
        #expect(Date().timeIntervalSince(start) < 8)
        #expect(out.text.contains("printed a matching line"))
        #expect(out.text.contains("Matching lines:\nREADY"))
        #expect(out.text.contains("Latest output:"))
        #expect(out.text.contains("line 1"))
    }

    @Test func waitForOutputEnds() async throws {
        let ctx = ToolContext(root: try tempProject())
        let jobs = BackgroundJobs()
        defer { jobs.stopAll() }
        ctx.jobs = jobs
        let job = try jobs.start("echo hi", cwd: ctx.root)
        let out = try await WaitForOutputTool().run(try ToolArgs(json: #"{"job":"\#(job.id)"}"#), ctx)
        #expect(out.text.contains("ended with status 0"))
        #expect(out.text.contains("hi"))
    }

    @Test func waitForOutputTimesOutAndErrors() async throws {
        let ctx = ToolContext(root: try tempProject())
        let jobs = BackgroundJobs()
        defer { jobs.stopAll() }
        ctx.jobs = jobs
        let job = try jobs.start("sleep 5", cwd: ctx.root)
        let out = try await WaitForOutputTool().run(try ToolArgs(json: #"{"job":"\#(job.id)","timeout_seconds":1}"#), ctx)
        #expect(out.text.contains("Still running after"))
        #expect(out.text.contains("timed out"))
        let unknown = try await WaitForOutputTool().run(try ToolArgs(json: #"{"job":"job99"}"#), ctx)
        #expect(unknown.isError)
        await #expect(throws: ToolError.self) {
            _ = try await WaitForOutputTool().run(try ToolArgs(json: #"{"job":"\#(job.id)","pattern":"("}"#), ctx)
        }
    }

    @Test func transcriptWakeups() throws {
        let t = ChatTranscript(title: "x")
        var data = try JSONEncoder().encode(t)
        #expect(!String(decoding: data, as: UTF8.self).contains("wakeups"))
        let back = try JSONDecoder().decode(ChatTranscript.self, from: data)
        #expect(back.wakeups == nil)
        var t2 = t
        t2.wakeups = [Wakeup(at: now, note: "n")]
        data = try JSONEncoder().encode(t2)
        #expect(try JSONDecoder().decode(ChatTranscript.self, from: data).wakeups?.first?.note == "n")
    }
}
