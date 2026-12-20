import AIStudioLibrary
import Foundation

/// One line of the sessions list: a saved chat, or a loaded one that isn't saved yet, with its live state.
package struct SessionItem: Identifiable, Equatable {
    package var id: UUID
    package var title: String
    package var modelID: String
    package var date: Date?
    package var status: SessionStatus
    package var pinned: Bool
    package var archived: Bool
    package var parentID: UUID?
    package var branch: String?
    package var projectName: String?
    package var projectPath: String?
    package var coding: Bool
    package var helper: Bool
    package var studio = false
    package var character = false
    package var prompt = false
    package var open: Bool
    package var snippet: String?
    package var depth = 0
    package var todoDone: Int?
    package var todoTotal: Int?

    /// The SF Symbol of its kind, shown while it is idle.
    package var kindIcon: String {
        studio ? "sparkles" : prompt ? "wand.and.stars" : character ? "heart" : helper ? "wand.and.sparkles"
            : coding ? "chevron.left.forwardslash.chevron.right" : "bubble.left"
    }

    /// The tooltip: the title, the model, the branch, the to-dos and the date.
    package var details: String {
        var parts: [String] = [title]
        if !modelID.isEmpty { parts.append(modelID) }
        if let b = branch { parts.append("Branch \(b)") }
        if let n = todoDone, let t = todoTotal, t > 0 { parts.append("\(n) of \(t) tasks done") }
        if let d = date { parts.append(d.formatted(date: .abbreviated, time: .shortened)) }
        return parts.joined(separator: " · ")
    }

    /// "now", "5m", "3h", "4d", then the date ("Nov 3").
    package static func ago(_ date: Date, now: Date = Date()) -> String {
        let s = max(0, now.timeIntervalSince(date))
        if s < 60 { return "now" }
        if s < 3600 { return "\(Int(s / 60))m" }
        if s < 86_400 { return "\(Int(s / 3600))h" }
        if s < 7 * 86_400 { return "\(Int(s / 86_400))d" }
        return date.formatted(.dateTime.month(.abbreviated).day())
    }
}

/// A group of the sessions list: pinned, a project, characters, prompt chats, chats, workflow helpers, archived.
package struct SessionGroup: Equatable {
    /// "pinned", "project:/path", "characters", "prompts", "chats", "helpers" or "archived".
    package var key: String
    package var title: String
    package var icon: String
    package var items: [SessionItem]
    /// A project's folder: its + starts a session there.
    package var project: URL?
}

extension ChatsModel {
    /// Every saved session plus loaded ones that aren't saved yet, newest first; loaded ones show their live title and
    /// status. 3D objects' chats are the 3D objects panel's.
    package func sessionItems() -> [SessionItem] {
        let docs = chats + host.helperChats + (host.studio.chat.map { [$0] } ?? [])
        let summaries = chatSummaries.filter { !$0.object3D }
        var items: [SessionItem] = summaries.map { s in
            if let d = docs.first(where: { $0.id == s.id }) {
                return sessionItem(of: d, date: s.updated)
            }
            return SessionItem(id: s.id, title: s.title, modelID: s.modelID ?? "", date: s.updated, status: s.status,
                               pinned: s.pinned, archived: s.archived, parentID: s.parentID, branch: s.branch,
                               projectName: s.projectName, projectPath: s.projectPath, coding: s.coding, helper: s.helper,
                               studio: s.studio, character: s.character, prompt: s.prompt, open: false,
                               todoDone: s.todoDone, todoTotal: s.todoTotal)
        }
        let saved = Set(chatSummaries.map(\.id))
        for d in chats where !saved.contains(d.id) && !d.isObject3D { items.append(sessionItem(of: d, date: nil)) }
        return items.sorted { ($0.date ?? .distantFuture) > ($1.date ?? .distantFuture) }
    }

    private func sessionItem(of d: ChatDocument, date: Date?) -> SessionItem {
        let t = d.transcript
        let progress = d.isStreaming && d.liveTodos != nil
            ? d.liveTodos.map { l in (l.filter { $0.status == "completed" }.count, l.count) } : t.todoProgress
        return SessionItem(id: d.id, title: d.title, modelID: t.modelID ?? "", date: date, status: status(of: d),
                           pinned: t.pinned == true, archived: t.archived == true, parentID: t.parentID,
                           branch: t.worktree?.branch,
                           projectName: (t.worktree?.repo ?? t.projectPath).map { ($0 as NSString).lastPathComponent },
                           projectPath: t.worktree?.repo ?? t.projectPath,
                           coding: d.isCoding, helper: d.isGraphHelper, studio: d.isStudio, character: d.isCharacter,
                           prompt: d.isPrompt, open: d.isRecent,
                           todoDone: progress?.0, todoTotal: progress?.1)
    }

    /// The items of a group with each child right under its parent (when the parent is in the same group).
    package static func nested(_ items: [SessionItem]) -> [SessionItem] {
        let ids = Set(items.map(\.id))
        var out: [SessionItem] = []
        var seen = Set<UUID>()
        func add(_ i: SessionItem, depth: Int) {
            guard seen.insert(i.id).inserted else { return }
            var x = i
            x.depth = depth
            out.append(x)
            for c in items where c.parentID == i.id { add(c, depth: depth + 1) }
        }
        for i in items where i.parentID == nil || !ids.contains(i.parentID!) { add(i, depth: 0) }
        for i in items { add(i, depth: 0) }   // a cycle left over
        return out
    }

    /// The list's groups, in order, empty ones left out.
    package static func sessionGroups(_ items: [SessionItem]) -> [SessionGroup] {
        let live = items.filter { !$0.archived }
        let pinned = live.filter(\.pinned)
        let rest = live.filter { !$0.pinned }
        let coding = rest.filter { $0.coding && !$0.helper }
        let projects = Dictionary(grouping: coding) { $0.projectPath ?? $0.projectName ?? "" }
            .sorted { ($0.value.first?.date ?? .distantFuture) > ($1.value.first?.date ?? .distantFuture) }
        var out = [SessionGroup(key: "pinned", title: "Pinned", icon: "pin", items: pinned)]
        for p in projects {
            out.append(SessionGroup(key: "project:" + p.key, title: p.value.first?.projectName ?? "Project", icon: "folder",
                                    items: p.value, project: p.value.first?.projectPath.map { URL(fileURLWithPath: $0) }))
        }
        out.append(SessionGroup(key: "characters", title: "Characters", icon: "heart", items: rest.filter(\.character)))
        out.append(SessionGroup(key: "prompts", title: "Prompt chats", icon: "wand.and.stars", items: rest.filter(\.prompt)))
        out.append(SessionGroup(key: "chats", title: "Chats", icon: "bubble.left",
                                items: rest.filter { !$0.coding && !$0.helper && !$0.character && !$0.prompt }))
        out.append(SessionGroup(key: "helpers", title: "Workflow helpers", icon: "wand.and.sparkles", items: rest.filter(\.helper)))
        out.append(SessionGroup(key: "archived", title: "Archived", icon: "archivebox", items: items.filter(\.archived)))
        return out.filter { !$0.items.isEmpty }
    }

    /// Where "New session" starts one: the project of the chat in front, else of the latest coding session.
    package func defaultSessionProject(_ items: [SessionItem]) -> URL? {
        if let p = activeChat?.transcript.worktree?.repo ?? activeChat?.transcript.projectPath {
            return URL(fileURLWithPath: p)
        }
        return items.first { $0.coding && !$0.helper && $0.projectPath != nil }.map { URL(fileURLWithPath: $0.projectPath!) }
    }

    /// The last six projects coding sessions ran in, newest first (New session's menu).
    package static func recentSessionProjects(_ items: [SessionItem]) -> [String] {
        Array(NSOrderedSet(array: items.compactMap { $0.coding && !$0.helper ? $0.projectPath : nil })
            .compactMap { $0 as? String }.prefix(6))
    }

    /// The session's document, opening it first.
    package func withSession(_ id: UUID, _ body: (ChatDocument) -> Void) {
        openChat(id)
        if let d = chats.first(where: { $0.id == id }) { body(d) }
    }

    /// A new session from the last turn of this one.
    package func forkSession(_ id: UUID) {
        let wasLoaded = chats.contains { $0.id == id }
        guard let doc = loadSession(id), let last = doc.transcript.turns.last else { return }
        fork(doc, at: last.id)
        if !wasLoaded { unloadIfHidden(doc) }
    }

    /// The worktree of a session (loaded or saved), for Show in Finder.
    package func sessionWorktree(_ id: UUID) -> URL? {
        guard let w = chats.first(where: { $0.id == id })?.transcript.worktree ?? chatStore.load(id)?.worktree else { return nil }
        return URL(fileURLWithPath: w.path)
    }

    /// Asks before moving the session to the Trash.
    package func confirmDeleteSession(_ id: UUID, title: String) {
        host.alerts.alert("Delete “\(title)”?", message: "The session moves to the Trash.", actions: [
            .destructive("Delete") { [weak self] in self?.deleteChat(id) },
            .cancel(),
        ])
    }
}
