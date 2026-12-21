import Foundation
import ChatKit

/// What can be in front of the main area: an open workflow, an open movie, a recent chat or the welcome page.
package enum FrontItem: Hashable {
    case workflow(UUID)
    case movie(UUID)
    case object3d(UUID)
    case chat(UUID)
    case welcome
}

/// Switching between open workflows and recent chats without tabs: ⌃Tab to the last one used, ⇧⌘[ / ⇧⌘] and
/// ⌘1–⌘9 through the Window menu's list. Only the most recent chats stay loaded.
extension AppModel {
    /// How many chats stay loaded after the user leaves them (busy sessions stay loaded until they finish).
    package static let recentChatLimit = 6

    /// Chat views kept built (the one in front and the last ones used), so switching back to one is instant.
    static let keptChatViews = 3

    /// The chats whose views stay built, in a stable order (a reorder would rebuild them).
    var keptChats: [ChatDocument] {
        var ids: [UUID] = activeChatID.map { [$0] } ?? []
        for case .chat(let id) in frontHistory where ids.count < Self.keptChatViews && !ids.contains(id) {
            if chats.contains(where: { $0.id == id && $0.isRecent }) { ids.append(id) }
        }
        return chats.filter { ids.contains($0.id) }
    }

    package var frontItem: FrontItem {
        if welcomeInFront { return .welcome }
        if let m = activeMovieID { return .movie(m) }
        if let o = activeObjectID { return .object3d(o) }
        return activeChatID.map { .chat($0) } ?? .workflow(activeTabID)
    }

    /// The Window menu's list: open workflows in order, open movies, then recent chats in the order they were opened.
    package var openItems: [FrontItem] {
        tabs.map { .workflow($0.id) } + movies.map { .movie($0.id) } + objects.map { .object3d($0.id) } + chats.filter(\.isRecent).map { .chat($0.id) }
    }

    /// The items the Window menu lists, ⌘1–⌘9: the first nine open items.
    package var windowMenuItems: [FrontItem] { Array(openItems.prefix(9)) }

    func isOpen(_ item: FrontItem) -> Bool {
        switch item {
        case .workflow(let id): return tabs.contains { $0.id == id }
        case .movie(let id): return movies.contains { $0.id == id }
        case .object3d(let id): return objects.contains { $0.id == id }
        case .chat(let id): return chats.contains { $0.id == id && $0.isRecent }
        case .welcome: return true
        }
    }

    package func title(of item: FrontItem) -> String {
        switch item {
        case .workflow(let id): return tabs.first { $0.id == id }?.name ?? "Workflow"
        case .movie(let id): return movies.first { $0.id == id }?.movie.title ?? "Movie"
        case .object3d(let id):
            let name = objects.first { $0.id == id }?.project.name
            return name?.isEmpty == false ? name! : "3D Object"
        case .chat(let id): return chats.first { $0.id == id }?.title ?? "Chat"
        case .welcome: return "Welcome"
        }
    }

    package func show(_ item: FrontItem) {
        switch item {
        case .workflow(let id): activate(id)
        case .movie(let id): activeMovieID = id
        case .object3d(let id): activeObjectID = id
        case .chat(let id): chatsModel.activateChat(id)
        case .welcome: welcomeInFront = true
        }
    }

    /// ⌃Tab: back to what was in front before this.
    package func switchToPrevious() {
        let current = frontItem
        if let item = frontHistory.first(where: { $0 != current && isOpen($0) }) { show(item) }
    }

    /// ⇧⌘] / ⇧⌘[: the next or previous item of `openItems`.
    package func selectOpenItem(offset: Int) {
        let items = openItems
        if frontItem == .welcome, let first = offset > 0 ? items.first : items.last { show(first); return }
        guard items.count > 1, let i = items.firstIndex(of: frontItem) else { return }
        show(items[(i + offset + items.count) % items.count])
    }

    /// Records the item now in front, and lets chats that fell out of the recent few unload.
    func noteFront() {
        let item = frontItem
        guard frontHistory.first != item else { return }
        frontHistory.removeAll { $0 == item }
        frontHistory.insert(item, at: 0)
        if frontHistory.count > 40 { frontHistory.removeLast(frontHistory.count - 40) }
        if case .chat = item {
            // After the current change finishes: callers may still be setting the chat up.
            Task { @MainActor [weak self] in self?.trimRecentChats() }
        }
    }

    /// Keeps `recentChatLimit` recent chats (by last use); older ones leave the list and unload unless still busy.
    func trimRecentChats() {
        let order = frontHistory.compactMap { item -> UUID? in
            if case .chat(let id) = item { return id }
            return nil
        }
        let recent = chats.filter(\.isRecent)
        guard recent.count > Self.recentChatLimit else { return }
        let ranked = recent.sorted { (order.firstIndex(of: $0.id) ?? .max) < (order.firstIndex(of: $1.id) ?? .max) }
        for doc in ranked.dropFirst(Self.recentChatLimit) where doc.id != activeChatID {
            doc.isRecent = false
            chatsModel.unloadIfHidden(doc)
        }
    }

    /// Takes `item` out of the front, showing what was used before it (or the active workflow).
    func leaveFront(_ item: FrontItem) {
        if frontItem == item {
            if isSessionEmpty(excluding: item) { welcomeInFront = true }
            else if let before = frontHistory.first(where: { $0 != item && isOpen($0) }) { show(before) }
            else { activeChatID = nil; activeMovieID = nil; activeObjectID = nil }
        }
        frontHistory.removeAll { $0 == item }
    }

    // MARK: the welcome page

    /// Nothing worth showing is open: no movies or recent chats (besides `item`, which is closing), and the only
    /// workflow is a blank one. Then the welcome page shows instead of that blank graph.
    package func isSessionEmpty(excluding item: FrontItem? = nil) -> Bool {
        let otherMovies = movies.filter { item != .movie($0.id) }
        let otherObjects = objects.filter { item != .object3d($0.id) }
        let otherChats = chats.filter { $0.isRecent && item != .chat($0.id) }
        let otherTabs = tabs.filter { item != .workflow($0.id) }
        return otherMovies.isEmpty && otherObjects.isEmpty && otherChats.isEmpty && otherTabs.count <= 1 && otherTabs.allSatisfy(\.isBlank)
    }

    /// At launch, once the last session is restored: the welcome page when nothing came back.
    package func showWelcomeIfNothingOpen() { if isSessionEmpty() { welcomeInFront = true } }

    /// Window › Welcome and the rail's house button.
    package func showWelcome() { welcomeInFront = true }

    /// The welcome page's New Workflow › Blank: the blank workflow behind the page when there is one, else a new tab.
    package func showBlankWorkflow() {
        if isSessionEmpty(), let blank = tabs.first(where: \.isBlank) { activate(blank.id) } else { newTab() }
    }
}

extension WorkflowDocument {
    /// A workflow nobody has used yet: the untitled default graph, never saved, edited or run, not from a preset.
    package var isBlank: Bool {
        fileURL == nil && presetID == nil && !isDirty && outputs.isEmpty && nodeStates.isEmpty && helperChatID == nil
            && name.hasPrefix("Untitled")
    }
}
