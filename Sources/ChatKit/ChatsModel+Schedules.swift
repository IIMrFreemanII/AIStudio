import Agent
import Foundation
import LLMClient
import Observation

/// What the scheduler keeps: the schedules (shared, observable) and the timer.
@MainActor @Observable
package final class ScheduleBoard {
    package static let shared = ScheduleBoard()
    package var schedules: [ChatSchedule] = []
    @ObservationIgnored var loaded = false
    @ObservationIgnored var timer: Timer?
    /// Chats known to hold wake-ups (so a hidden, unloaded chat is loaded when one is due).
    @ObservationIgnored var wakeChats: Set<UUID> = []
}

/// Wake-ups (`wake_me`) and scheduled prompts: a timer that sends messages into chats while the app is open.
extension ChatsModel {
    private var board: ScheduleBoard { ScheduleBoard.shared }
    private var scheduleStore: ScheduleStore { ScheduleStore() }
    private var schedulesPersist: Bool { host.persistSettings && !Self.isAutomatedRun }

    /// Every schedule (loaded from disk on first use; the first use also starts the timer).
    package var schedules: [ChatSchedule] {
        get {
            startScheduler()
            return board.schedules
        }
        set {
            board.schedules = newValue
            if schedulesPersist { try? scheduleStore.save(newValue) }
        }
    }

    package func addSchedule(_ s: ChatSchedule) { schedules.append(s) }

    package func updateSchedule(_ s: ChatSchedule) {
        guard let i = schedules.firstIndex(where: { $0.id == s.id }) else { return }
        schedules[i] = s
    }

    package func removeSchedule(_ id: UUID) { schedules.removeAll { $0.id == id } }

    /// The chat's title; nil when the chat no longer exists.
    package func scheduleChatTitle(_ id: UUID) -> String? {
        if let doc = chats.first(where: { $0.id == id }) { return doc.transcript.title.isEmpty ? "New Chat" : doc.transcript.title }
        guard chatStore.exists(id) else { return nil }
        return chatSummaries.first { $0.id == id }?.title ?? "Chat"
    }

    /// A wake-up the agent asked for: kept in the chat and saved.
    func addWakeup(_ w: Wakeup, to doc: ChatDocument) {
        var list = doc.transcript.wakeups ?? []
        list.append(w)
        doc.transcript.wakeups = list
        board.wakeChats.insert(doc.id)
        saveChat(doc)
        startScheduler()
    }

    /// Starts the timer (once): loads the schedules, and notes which saved chats hold wake-ups.
    package func startScheduler() {
        guard !Self.isAutomatedRun, !board.loaded else { return }
        board.loaded = true
        if host.persistSettings { board.schedules = scheduleStore.load() }
        let store = chatStore
        Task.detached(priority: .utility) {
            let files = (try? FileManager.default.contentsOfDirectory(at: store.root, includingPropertiesForKeys: nil)) ?? []
            var ids: [UUID] = []
            for u in files where u.pathExtension == "json" {
                guard let data = try? Data(contentsOf: u), data.range(of: Data("\"wakeups\"".utf8)) != nil,
                      let id = UUID(uuidString: u.deletingPathExtension().lastPathComponent) else { continue }
                ids.append(id)
            }
            await MainActor.run { ScheduleBoard.shared.wakeChats.formUnion(ids) }
        }
        board.timer = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.schedulerTick(now: Date()) }
        }
    }

    /// The chat for a wake-up or a schedule: the loaded one, else the saved one loaded in the background (hidden).
    private func scheduleTarget(_ id: UUID) -> ChatDocument? {
        if let doc = chats.first(where: { $0.id == id }) { return doc }
        guard var t = chatStore.load(id) else { return nil }
        t.stopRunningTools()
        let doc = ChatDocument(transcript: t)
        doc.isRecent = false
        chats.append(doc)
        return doc
    }

    /// Sends `text` as a message, keeping what the user had typed.
    private func sendScheduled(_ text: String, to doc: ChatDocument) {
        let saved = doc.draft
        doc.draft = text
        send(doc)
        doc.draft = saved
    }

    private static func hhmm(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f.string(from: d)
    }

    package func schedulerTick(now: Date) {
        // Wake-ups.
        for id in board.wakeChats {
            let loadedDoc = chats.first { $0.id == id }
            if let loadedDoc, loadedDoc.isStreaming || loadedDoc.compacting { continue }
            guard let doc = loadedDoc ?? scheduleTarget(id) else { board.wakeChats.remove(id); continue }
            guard let list = doc.transcript.wakeups, !list.isEmpty else {
                board.wakeChats.remove(id)
                continue
            }
            let due = Due.wakeups(list, now: now).sorted { $0.at < $1.at }
            guard !due.isEmpty else { continue }
            let rest = list.filter { w in !due.contains { $0.id == w.id } }
            doc.transcript.wakeups = rest.isEmpty ? nil : rest
            if rest.isEmpty { board.wakeChats.remove(id) }
            let lines = due.map { w -> String in
                "⏰ Wake-up: \(w.note)" + (now.timeIntervalSince(w.at) > 300 ? " (late: it was due at \(Self.hhmm(w.at)))" : "")
            }
            sendScheduled(lines.joined(separator: "\n"), to: doc)
            saveChat(doc)
        }
        // Scheduled prompts.
        var all = board.schedules
        var changed = false
        for s in Due.schedules(all, now: now) {
            let loadedDoc = chats.first { $0.id == s.chatID }
            if let loadedDoc, loadedDoc.isStreaming || loadedDoc.compacting { continue }
            guard let doc = loadedDoc ?? scheduleTarget(s.chatID), let i = all.firstIndex(where: { $0.id == s.id }) else { continue }
            sendScheduled(s.prompt, to: doc)
            all[i].lastRun = now
            all[i].nextRun = ChatSchedule.next(after: now, s.repeats)
            changed = true
        }
        if changed { schedules = all }
    }
}
