import Foundation
import MetalGraphicsLib
import QuartzCore

/// What `--perf-chats` and `--perf-stream` time in the MetalGraphics chat: the window thread's work for a switch (the
/// surfaces built, then the frame that lays out and draws it, from its start to its end) and for a scroll step, and
/// where a transcript is. The frame is timed from its start (a wake asked for it) to the thread's next turn, so the
/// time a covered window waits for its frame is left out. Costs a lock and a time stamp per switch and per scroll it is
/// asked for; nothing per frame.
public final class ChatPerfProbe: @unchecked Sendable {
    public static let shared = ChatPerfProbe()

    private let lock = NSLock()
    private var marks: [String: Double] = [:]
    private var transcripts: [String: (executor: ThreadExecutor, view: WeakTranscript)] = [:]

    final class WeakTranscript: @unchecked Sendable {
        weak var view: ChatTranscriptView?
        init(_ view: ChatTranscriptView) { self.view = view }
    }

    private var counts: [String: Int] = [:]
    private var parts: [String: (before: Double, frame: Double)] = [:]
    /// The timers waiting for their frame (a wake holds its target weakly).
    private var timers: [ObjectIdentifier: AnyObject] = [:]

    /// The last measurement of `key` ("front:<chat>", "scroll:<chat>"): how many there were, and its seconds.
    public func measured(_ key: String) -> (count: Int, seconds: Double) {
        self.lock.withLock { (self.counts[key] ?? 0, self.marks[key] ?? 0) }
    }

    /// The last measurement's parts: the work before the frame (building, the scroll) and the frame's.
    public func parts(_ key: String) -> (before: Double, frame: Double) { self.lock.withLock { self.parts[key] ?? (0, 0) } }

    private func record(_ key: String, before: Double, frame: Double) {
        self.lock.withLock {
            self.parts[key] = (before, frame)
            self.marks[key] = before + frame
            self.counts[key, default: 0] += 1
        }
    }

    /// Times the next frame, from its start to the thread's next turn (laid out and drawn), plus `before` seconds
    /// already spent (building the surfaces, the scroll itself).
    func measureFrame(_ key: String, before: Double, _ context: UIContext) {
        let timer = FrameTimer(key: key, before: before, probe: self, executor: ThreadState.current.executor)
        self.lock.withLock { self.timers[ObjectIdentifier(timer)] = timer }
        context.requestWake(at: context.clock(), for: timer)
        context.invalidate(.render)
    }

    private final class FrameTimer: WakeTarget, @unchecked Sendable {
        let key: String
        let before: Double
        weak var probe: ChatPerfProbe?
        let executor: ThreadExecutor

        init(key: String, before: Double, probe: ChatPerfProbe, executor: ThreadExecutor) {
            self.key = key
            self.before = before
            self.probe = probe
            self.executor = executor
        }

        func wake(_ context: UIContext, now: Double) {
            let start = CACurrentMediaTime()
            self.executor.post { [self] in
                self.probe?.record(self.key, before: self.before, frame: CACurrentMediaTime() - start)
                self.probe?.release(self)
            }
        }
    }

    private func release(_ timer: AnyObject) {
        self.lock.withLock { self.timers[ObjectIdentifier(timer)] = nil }
    }

    func register(_ view: ChatTranscriptView, chat: String) {
        let executor = ThreadState.current.executor
        self.lock.withLock { self.transcripts[chat] = (executor, WeakTranscript(view)) }
    }

    func unregister(chat: String, _ view: ChatTranscriptView) {
        self.lock.withLock { if self.transcripts[chat]?.view.view === view { self.transcripts[chat] = nil } }
    }

    /// Scrolls the chat's transcript by `points` (down), as the wheel does; "scroll:<chat>" is marked once it is drawn.
    public func scroll(chat: String, by points: Float) {
        guard let entry = self.lock.withLock({ self.transcripts[chat] }) else { return }
        let view = entry.view
        entry.executor.post { [weak self] in
            guard let self, let v = view.view, let context = v.context else { return }
            let t0 = CACurrentMediaTime()
            v.transcript.scroll(by: points, context)
            self.measureFrame("scroll:" + chat, before: CACurrentMediaTime() - t0, context)
        }
    }

    /// Scrolls the chat's transcript to its top or bottom.
    public func scroll(chat: String, toBottom: Bool) {
        guard let entry = self.lock.withLock({ self.transcripts[chat] }) else { return }
        let view = entry.view
        entry.executor.post { [weak self] in
            guard let self, let v = view.view, let context = v.context else { return }
            let t0 = CACurrentMediaTime()
            if toBottom { v.transcript.scrollToBottom(context) } else { v.transcript.scrollToRow(at: 0, anchor: .top, context) }
            self.measureFrame("scroll:" + chat, before: CACurrentMediaTime() - t0, context)
        }
    }

    /// Where the transcript is: its offset, how far it scrolls, and whether it is pinned to the bottom.
    public struct Place: Sendable {
        public var offset: Float
        public var scrollable: Float
        public var pinned: Bool
        public var rows: Int
        public var built: Int
        public var distanceFromEnd: Float { self.scrollable - self.offset }
    }

    /// Reads the place on the transcript's thread; `done` runs on main.
    public func place(chat: String, _ done: @escaping @MainActor @Sendable (Place?) -> Void) {
        guard let entry = self.lock.withLock({ self.transcripts[chat] }) else {
            DispatchQueue.main.async { done(nil) }
            return
        }
        let view = entry.view
        entry.executor.post {
            let place = view.view.map { v in
                Place(offset: v.transcript.offset, scrollable: v.transcript.scrollableHeight, pinned: v.transcript.isPinnedToBottom,
                      rows: v.transcript.rowCount, built: v.transcript.builtRows.count)
            }
            DispatchQueue.main.async { done(place) }
        }
    }
}
