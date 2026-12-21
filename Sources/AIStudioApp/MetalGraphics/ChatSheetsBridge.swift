import AIStudioLibrary
import Agent
import AppKit
import ChatKit
import Foundation
import LLMClient
import MetalGraphicsLib
import MGChat
import MGSurfaces
import NodesRemote
import Observation

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// Keeps the chats' sheets (MGChat's `ChatSheetsModel`: Create Pull Request, Memory, Scheduled Prompts) in step with
/// the chat that asked for one (`prSheet`, `memoryPaneOpen`, `schedulePaneOpen`), on main, and does what they ask
/// (docs/metalgraphics-migration-plan.md, phase 5.5). A sheet closed with Escape or Done clears its chat's flag.
@MainActor
package final class ChatSheetsBridge {
    package static var current: ChatSheetsBridge?

    private weak var app: AppModel?
    let sheets: ChatSheetsModel
    private var pending = false
    private var watcher: ModelWatcher?
    /// The chat the sheets show.
    private(set) var doc: ChatDocument?
    private var reported: [String: String] = [:]
    /// The memory being edited: its text as typed.
    private var memoryEntries: [MemoryEntry] = []
    private var memoryDescription = ""
    private var memoryBody = ""
    private var memoryOpenFor: UUID?
    private var scheduleOpenFor: UUID?
    private var schedulePrompt = ""
    private var writing = false

    package init(model: AppModel, sheets: ChatSheetsModel = .shared) {
        self.app = model
        self.sheets = sheets
        let watcher = ModelWatcher { [weak self] in self?.treeChanged() }
        sheets.__observers(named: "*").add(watcher, token: 0)
        self.watcher = watcher
        self.mirror()
    }

    private var chats: ChatsModel? { self.app?.chatsModel }

    private func scheduleMirror() {
        guard !self.pending else { return }
        self.pending = true
        DispatchQueue.main.async {
            self.pending = false
            self.mirror()
        }
    }

    // MARK: Into the model

    package func mirror() {
        guard let app, let chats else { return }
        withObservationTracking {
            // The chat in front first, then the Graph Helper's and the Studio agent's (its panel is a window of its
            // own: its sheets are the main window's), then any other chat with a sheet up.
            let docs = [app.activeChat, app.existingHelper(app.active), app.studio.chat].compactMap { $0 } + app.chats
            let doc = docs.first { $0.prSheet != nil || $0.memoryPaneOpen || $0.schedulePaneOpen }
            self.write { self.fill(chats, doc) }
        } onChange: { [weak self] in
            Task { @MainActor in self?.scheduleMirror() }
        }
    }

    private func write(_ body: () -> Void) {
        self.writing = true
        body()
        self.writing = false
    }

    private func text(_ name: String, _ value: String, _ path: ReferenceWritableKeyPath<ChatSheetsModel, SideText>) {
        var t = self.sheets[keyPath: path]
        guard t.text != value else { return }
        if value != self.reported[name] { t.revision += 1 }
        t.text = value
        put(self.sheets, path, t)
    }

    private func fill(_ chats: ChatsModel, _ doc: ChatDocument?) {
        let s = self.sheets
        self.doc = doc
        put(s, \.chat, doc?.id.uuidString ?? "")
        // Create Pull Request
        if let doc, let pr = doc.prSheet {
            let modelName = doc.modelKey.flatMap { chats.llm.model($0)?.name } ?? doc.transcript.modelID ?? "the model"
            self.text("pr.title", pr.title, \.prTitle)
            self.text("pr.body", pr.body, \.prBody)
            self.text("pr.base", pr.base, \.prBase)
            put(s, \.prDraft, pr.draft)
            put(s, \.prDrafting, pr.drafting ? "Drafting with \(modelName)…" : "")
            put(s, \.prError, doc.gitError ?? "")
            put(s, \.prCanCreate, !pr.title.trimmingCharacters(in: .whitespaces).isEmpty && !pr.drafting)
            put(s, \.prShown, true)
        } else {
            put(s, \.prShown, false)
        }
        // Memory
        if let doc, doc.memoryPaneOpen, let store = chats.memoryStore(for: doc) {
            if self.memoryOpenFor != doc.id {
                self.memoryOpenFor = doc.id
                self.reloadMemory(store, select: nil)
            }
            put(s, \.memoryScope, store.scope.prefix(1).uppercased() + store.scope.dropFirst() + ".")
            put(s, \.memoryShown, true)
        } else {
            self.memoryOpenFor = nil
            put(s, \.memoryConfirm, false)
            put(s, \.memoryShown, false)
        }
        // Scheduled prompts
        if let doc, doc.schedulePaneOpen {
            if self.scheduleOpenFor != doc.id {
                self.scheduleOpenFor = doc.id
                self.schedulePrompt = ""
                self.reported["schedule.prompt"] = ""
                var t = s.schedulePrompt
                t.text = ""
                t.revision += 1
                put(s, \.schedulePrompt, t)
            }
            put(s, \.scheduleTitle, doc.transcript.title.isEmpty ? "New Chat" : doc.transcript.title)
            put(s, \.schedules, chats.schedules.filter { $0.chatID == doc.id }.map { self.row(chats, $0) })
            put(s, \.scheduleShown, true)
        } else {
            self.scheduleOpenFor = nil
            put(s, \.scheduleShown, false)
        }
    }

    private func row(_ chats: ChatsModel, _ schedule: ChatSchedule) -> ChatScheduleRow {
        var r = ChatScheduleRow()
        r.id = schedule.id.uuidString
        r.prompt = schedule.prompt.replacingOccurrences(of: "\n", with: " ")
        r.enabled = schedule.enabled
        r.orphaned = chats.scheduleChatTitle(schedule.chatID) == nil
        r.line = schedule.repeatText + (r.orphaned ? " · chat deleted" : schedule.enabled ? " · " + Self.next(schedule.nextRun) : " · off")
        return r
    }

    /// "next 09:30", or with its date when not today.
    static func next(_ date: Date) -> String {
        let f = DateFormatter()
        f.doesRelativeDateFormatting = true
        f.dateStyle = Calendar.current.isDateInToday(date) ? .none : .short
        f.timeStyle = .short
        return "next \(f.string(from: date))"
    }

    private func reloadMemory(_ store: MemoryStore, select: String?) {
        let s = self.sheets
        self.memoryEntries = store.list()
        let current = select ?? s.memorySelected
        let selected = self.memoryEntries.contains { $0.name == current } ? current : self.memoryEntries.first?.name ?? ""
        put(s, \.memoryEntries, self.memoryEntries.map { ChatMemoryEntry(name: $0.name, type: $0.type.rawValue, description: $0.description) })
        put(s, \.memorySelected, selected)
        self.loadMemory()
    }

    private func loadMemory() {
        let s = self.sheets
        let e = self.memoryEntries.first { $0.name == s.memorySelected }
        self.memoryDescription = e?.description ?? ""
        self.memoryBody = e?.body ?? ""
        self.reported["memory.description"] = nil
        self.reported["memory.body"] = nil
        self.text("memory.description", self.memoryDescription, \.memoryDescription)
        self.text("memory.body", self.memoryBody, \.memoryBody)
        // A new entry's text is taken even when it reads as the old one's.
        var d = s.memoryDescription
        d.revision += 1
        put(s, \.memoryDescription, d)
        var b = s.memoryBody
        b.revision += 1
        put(s, \.memoryBody, b)
        self.updateDirty()
    }

    private func updateDirty() {
        let e = self.memoryEntries.first { $0.name == self.sheets.memorySelected }
        let dirty = e.map { $0.description != self.memoryDescription || $0.body != self.memoryBody.trimmingCharacters(in: .whitespacesAndNewlines) } ?? false
        put(self.sheets, \.memoryDirty, dirty)
    }

    // MARK: From the tree

    /// A sheet was closed in the tree (Escape, Cancel, Done): its chat's flag goes too.
    private func treeChanged() {
        guard !self.writing, let doc = self.doc else { return }
        let s = self.sheets
        if !s.prShown, doc.prSheet != nil { doc.prSheet = nil }
        if !s.memoryShown, doc.memoryPaneOpen { doc.memoryPaneOpen = false }
        if !s.scheduleShown, doc.schedulePaneOpen { doc.schedulePaneOpen = false }
    }

    func field(_ name: String, _ text: String) -> Bool {
        guard let doc = self.doc else { return false }
        self.reported[name] = text
        switch name {
        case "pr.title": doc.prSheet?.title = text
        case "pr.body": doc.prSheet?.body = text
        case "pr.base": doc.prSheet?.base = text
        case "pr.draft": doc.prSheet?.draft = text == "1"
        case "memory.description":
            self.memoryDescription = text
            self.updateDirty()
        case "memory.body":
            self.memoryBody = text
            self.updateDirty()
        case "schedule.prompt":
            self.schedulePrompt = text
            var t = self.sheets.schedulePrompt
            t.text = text
            put(self.sheets, \.schedulePrompt, t)
        case "schedule.minutes":
            guard let m = Int(text) else { return false }
            put(self.sheets, \.scheduleMinutes, min(max(m, 5), 1440))
        case "schedule.time":
            guard let t = Double(text) else { return false }
            put(self.sheets, \.scheduleTime, Date(timeIntervalSince1970: t))
        default: return false
        }
        return true
    }

    /// A "sheet/…" action of the chat `doc`.
    func invoke(_ name: String, _ doc: ChatDocument) -> Bool {
        guard let chats, doc === self.doc else { return false }
        let a = String(name.dropFirst(6))
        let s = self.sheets
        switch a {
        case "pr:cancel": doc.prSheet = nil
        case "pr:create":
            guard let pr = doc.prSheet, !pr.drafting, !pr.title.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
            Task { _ = await chats.createPullRequest(doc) }
        case "memory:finder":
            guard let store = chats.memoryStore(for: doc), !ServerConnection.isAutomatedRun else { return false }
            ChatsModel.showMemoryFolder(store)
        case "memory:done": doc.memoryPaneOpen = false
        case "memory:save":
            guard let store = chats.memoryStore(for: doc), let e = self.memoryEntries.first(where: { $0.name == s.memorySelected }) else { return false }
            do {
                _ = try store.write(name: e.name, description: self.memoryDescription, type: e.type, body: self.memoryBody)
            } catch {
                NSSound.beep()
                return false
            }
            self.reloadMemory(store, select: e.name)
        case "memory:delete":
            guard !s.memorySelected.isEmpty else { return false }
            put(s, \.memoryConfirm, true)
        case "memory:deleteCancel": put(s, \.memoryConfirm, false)
        case "memory:deleteConfirm":
            guard let store = chats.memoryStore(for: doc), !s.memorySelected.isEmpty else { return false }
            try? store.delete(s.memorySelected)
            put(s, \.memoryConfirm, false)
            put(s, \.memorySelected, "")
            self.reloadMemory(store, select: nil)
        case "schedule:done": doc.schedulePaneOpen = false
        case "schedule:daily": put(s, \.scheduleDaily, true)
        case "schedule:every": put(s, \.scheduleDaily, false)
        case "schedule:add":
            let text = self.schedulePrompt.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return false }
            let repeats: ChatSchedule.Repeat
            if s.scheduleDaily {
                let c = Calendar.current.dateComponents([.hour, .minute], from: s.scheduleTime)
                repeats = .daily(hour: c.hour ?? 9, minute: c.minute ?? 0)
            } else {
                repeats = .every(minutes: max(5, s.scheduleMinutes))
            }
            chats.addSchedule(ChatSchedule(chatID: doc.id, prompt: text, repeats: repeats, nextRun: ChatSchedule.next(after: Date(), repeats)))
            self.schedulePrompt = ""
            self.reported["schedule.prompt"] = nil
            var t = s.schedulePrompt
            t.text = ""
            t.revision += 1
            put(s, \.schedulePrompt, t)
        default:
            if a.hasPrefix("memory:select:") {
                put(s, \.memorySelected, String(a.dropFirst(14)))
                put(s, \.memoryConfirm, false)
                self.loadMemory()
            } else if a.hasPrefix("schedule:on:") || a.hasPrefix("schedule:off:") {
                let on = a.hasPrefix("schedule:on:")
                let id = String(a.dropFirst(on ? 12 : 13))
                guard var sc = chats.schedules.first(where: { $0.id.uuidString == id }) else { return false }
                sc.enabled = on
                if on, sc.nextRun < Date() { sc.nextRun = ChatSchedule.next(after: Date(), sc.repeats) }
                chats.updateSchedule(sc)
            } else if a.hasPrefix("schedule:delete:"), let id = UUID(uuidString: String(a.dropFirst(16))) {
                chats.removeSchedule(id)
            } else {
                return false
            }
        }
        self.scheduleMirror()
        return true
    }
}
