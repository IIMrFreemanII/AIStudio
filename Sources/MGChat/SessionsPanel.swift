import AppKit
import Foundation
import MetalGraphicsLib
import MGSurfaces
import ReactiveUI

/// The sidebar's Sessions panel, drawn by MetalGraphics (docs/metalgraphics-migration-plan.md, phase 5.3), as in
/// Claude Code: New session (in the project of the chat in front) and its menu, the search (titles at once, the
/// transcripts after a pause), then one-line sessions with their live status, grouped by project (groups fold away),
/// with pinned and archived groups. A click opens a session, a double click renames it, its menu does the rest. The
/// app's bridge keeps the rows; clicks, buttons and menus ask main through the store.
@Component
public final class SessionsPanel: SingleChildElement {
    @Bindable let model: SessionsModel
    let store: SessionsStore
    @State var list: [ModelsRowID] = [ModelsRowID("sessions")]

    public init(store: SessionsStore = .shared) {
        self.model = store.model
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text("Sessions").font(Theme.current.typography.headline)
                Spacer()
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 36, maxHeight: 36)
            HStack(spacing: 6) {
                Button(action: { self.store.request(.newSession) }) {
                    HStack(spacing: 7) {
                        Image(icon: .plus).foregroundColor(.label)
                        Text("New session").lineLimit(1).fixedSize()
                        Spacer()
                        Text(self.model.newProject).foregroundColor(.secondaryLabel).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .accessibilityLabel("New session")
                .help(self.model.newHelp)
                .frame(maxWidth: .infinity)
                .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.newPlaced)
                Menu("More", items: self.newEntries)
                    .help("More ways to start: another project, or a chat without one (⌥⌘N)")
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 8)
            TextField("", text: $model.query, prompt: "Search sessions")
                .leadingIcon(.magnifier)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 10)
                .padding(.bottom, 8)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if self.model.empty {
                        Text("Sessions with language models on your GPU server. Add models in Servers › Language Models, from any Hugging Face link.")
                            .font(Theme.current.typography.footnote)
                            .foregroundColor(.secondaryLabel)
                            .padding(12)
                    }
                    if !self.model.noMatches.isEmpty {
                        Text(self.model.noMatches)
                            .font(Theme.current.typography.footnote)
                            .foregroundColor(.secondaryLabel)
                            .padding(12)
                    }
                    VList(alignment: .leading, spacing: 1, items: self.list) { _ in
                        SessionsRows(store: self.store)
                    }
                }
                .padding(.bottom, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(isPresented: $model.renameShown) { SessionRenameSheet(store: self.store) }
        .presentationWindow(.attached)
    }

    func newPlaced(_ frame: SIMD4<Float>) { self.model.newFrame = frame }

    /// New session's menu: a recent project, a folder, or a chat without one.
    func newEntries() -> [UIElement] {
        let store = self.store
        var out: [UIElement] = [MenuSectionHeader("New coding session in")]
        for (name, path) in store.recentProjects {
            out.append(MenuItem(name) { store.request(.newSessionIn(path)) })
        }
        out.append(MenuItem("Choose a Folder…") { store.request(.chooseFolder) })
        out.append(MenuSeparator())
        out.append(MenuItem("New Chat") { store.request(.newChat) })
        out.append(MenuItem("New Character Chat…") { store.request(.newCharacterChat) })
        out.append(MenuItem("New Prompt Chat") { store.request(.newPromptChat) })
        return out
    }
}

/// The panel's rows, refreshed from the store by hand (a list over a store's array).
@Component
public final class SessionsRows: SingleChildElement {
    let store: SessionsStore
    @State var rows: [ModelsRowID] = []

    public init(store: SessionsStore) {
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VList(alignment: .leading, spacing: 1, items: self.rows) { row in
            SessionsRows.row(self.store, row.id)
        }
    }

    static func row(_ store: SessionsStore, _ id: String) -> UIElement {
        let item = store.item(id) ?? SessionRowItem(id: id)
        if item.kind == "group" { return SessionGroupRow(store: store, item: item) }
        return SessionRow(store: store, item: item)
    }

    public override func onMount(_ context: UIContext) {
        self.store.changes.add(self, token: 0)
        self.refresh()
    }

    public override func onUnmount(_ context: UIContext) {
        self.store.changes.remove(self)
    }

    public override func __modelDidChange(_ token: Int, _ animated: Bool) { self.refresh() }

    private func refresh() {
        let rows = self.store.rows
        if rows != self.rows { self.rows = rows }
    }
}

/// A group's header: a chevron that folds it, its icon and name, how many sessions (and a spinner) while folded,
/// and for a project a + that starts a session there.
@Component
public final class SessionGroupRow: SingleChildElement {
    @Bindable let item: SessionRowItem
    let store: SessionsStore

    public init(store: SessionsStore, item: SessionRowItem) {
        self.item = item
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        ListRow(height: 26, spacing: 6, action: self.tapped) {
            if self.item.open {
                Image(icon: .chevronDown).foregroundColor(.tertiaryLabel).frame(width: 10, height: 10)
            } else {
                Image(icon: .chevronRight).foregroundColor(.tertiaryLabel).frame(width: 10, height: 10)
            }
            Image(nsImage: ChatIcons.symbol(self.item.icon)).renderingMode(.template).foregroundColor(.secondaryLabel)
                .frame(width: 14, height: 14)
            Text(self.item.title)
                .font(Theme.current.typography.footnote)
                .foregroundColor(.secondaryLabel)
                .lineLimit(1)
            if !self.item.open {
                Text("\(self.item.count)").font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
                if self.item.working {
                    AnimatedIcon(.spinner, trigger: .none, loop: true).foregroundColor(.secondaryLabel).iconSize(10)
                }
            }
            Spacer()
            if self.item.canNew {
                Button(action: self.newHere) { Image(icon: .plus) }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("New Session in Project")
                    .help("New session in \(self.item.title)")
            }
        }
        .padding(.top, 6)
        .help("\(self.item.title), \(self.item.count) sessions")
        .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.placed)
    }

    var key: String { String(self.item.id.dropFirst(6)) }

    func placed(_ frame: SIMD4<Float>) { self.item.frame = frame }

    func tapped() { self.store.request(.toggleGroup(self.key)) }
    func newHere() { self.store.request(.newInGroup(self.key)) }
}

/// One session: its status (or kind), its title, and when it was last active; pin and archive buttons on hover.
@Component
public final class SessionRow: SingleChildElement {
    @Bindable let item: SessionRowItem
    let store: SessionsStore
    @State var hovered: Bool = false

    public init(store: SessionsStore, item: SessionRowItem) {
        self.item = item
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        // Opened on the release (`.onTapGesture`), so a double click (rename) doesn't open the session first.
        ListRow(selected: self.item.active, height: 28, indent: Float(min(self.item.depth, 2)) * 14, spacing: 8, action: {}) {
            // Its status: a spinner while it works, an amber dot while it waits for you, an accent dot for a reply
            // not seen yet, a red mark when it failed, else its kind's icon.
            ZStack {
                if self.item.status == "working" {
                    AnimatedIcon(.spinner, trigger: .none, loop: true).foregroundColor(.secondaryLabel).iconSize(11)
                } else if self.item.status == "waiting" {
                    EmptyElement().frame(width: 7, height: 7).background(.warning, in: .circle).help("Waiting for you")
                } else if self.item.status == "unread" {
                    EmptyElement().frame(width: 7, height: 7).background(.accent, in: .circle).help("New reply")
                } else if self.item.status == "failed" {
                    Image(nsImage: ChatIcons.symbol("exclamationmark.circle.fill")).renderingMode(.template)
                        .foregroundColor(.destructive)
                        .help("Failed")
                } else {
                    Image(nsImage: ChatIcons.symbol(self.item.icon, size: 10.5)).renderingMode(.template)
                        .foregroundColor(self.item.active ? .accent : .tertiaryLabel)
                }
            }
            .frame(width: 14, height: 14)
            VStack(alignment: .leading, spacing: 2) {
                Text(self.item.title).lineLimit(1)
                if !self.item.snippet.isEmpty {
                    Text(self.item.snippet)
                        .font(Theme.current.typography.footnote)
                        .foregroundColor(.secondaryLabel)
                        .lineLimit(2)
                }
            }
            Spacer()
            if self.hovered {
                Button(action: self.togglePin) {
                    Image(nsImage: ChatIcons.symbol(self.item.pinned ? "pin.slash" : "pin")).renderingMode(.template)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(self.item.pinned ? "Unpin" : "Pin")
                .help(self.item.pinned ? "Unpin" : "Pin")
                Button(action: self.toggleArchive) {
                    Image(nsImage: ChatIcons.symbol(self.item.archived ? "tray.and.arrow.up" : "archivebox")).renderingMode(.template)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(self.item.archived ? "Unarchive" : "Archive")
                .help(self.item.archived ? "Unarchive" : "Archive")
            } else {
                if !self.item.todos.isEmpty {
                    Text(self.item.todos).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
                }
                if self.item.branch {
                    Image(nsImage: ChatIcons.symbol("arrow.triangle.branch", size: 9.5)).renderingMode(.template)
                        .foregroundColor(.secondaryLabel)
                }
                Text(self.item.ago).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
            }
        }
        .onHover { hovered, _ in self.hovered = hovered }
        .onTapGesture(count: 2) { self.rename() }
        .onTapGesture { self.tapped() }
        .help(self.item.help)
        .contextMenu(self.menuEntries)
        .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.placed)
    }

    func placed(_ frame: SIMD4<Float>) { self.item.frame = frame }

    var sessionID: UUID? { UUID(uuidString: String(self.item.id.dropFirst(8))) }

    func tapped() { if let id = self.sessionID { self.store.request(.open(id)) } }
    func rename() { if let id = self.sessionID { self.store.request(.rename(id)) } }
    func togglePin() { if let id = self.sessionID { self.store.request(.setPinned(id, !self.item.pinned)) } }
    func toggleArchive() { if let id = self.sessionID { self.store.request(.setArchived(id, !self.item.archived)) } }

    func menuEntries() -> [UIElement] {
        guard let id = self.sessionID else { return [] }
        let store = self.store
        var out: [UIElement] = [
            MenuItem("Open") { store.request(.open(id)) },
            MenuItem("Rename…") { store.request(.rename(id)) },
            MenuItem(self.item.pinned ? "Unpin" : "Pin") { store.request(.setPinned(id, !self.item.pinned)) },
            MenuItem(self.item.archived ? "Unarchive" : "Archive") { store.request(.setArchived(id, !self.item.archived)) },
            MenuItem("Fork") { store.request(.fork(id)) },
        ]
        if self.item.stoppable { out.append(MenuItem("Stop") { store.request(.stop(id)) }) }
        if self.item.branch {
            out.append(MenuSeparator())
            out.append(MenuItem("Show Worktree in Finder") { store.request(.revealWorktree(id)) })
            out.append(MenuItem("Merge Branch…") { store.request(.mergeBranch(id)) })
            out.append(MenuItem("Create Pull Request…") { store.request(.createPullRequest(id)) })
            out.append(MenuItem("Remove Worktree…") { store.request(.removeWorktree(id)) })
        }
        out.append(MenuSeparator())
        out.append(MenuItem("Delete…", role: .destructive) { store.request(.delete(id)) })
        return out
    }
}

/// Renames a session.
@Component
public final class SessionRenameSheet: SingleChildElement {
    @Bindable let model: SessionsModel
    let store: SessionsStore

    public init(store: SessionsStore) {
        self.model = store.model
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 14) {
            Text("Rename Session").font(Theme.current.typography.headline)
            TextField("", text: $model.renameDraft, prompt: "Title")
                .onSubmit { self.store.request(.confirmRename) }
            HStack(spacing: 8) {
                Spacer()
                Button("Cancel") { self.model.renameShown = false }.buttonStyle(.bordered)
                Button("Rename") { self.store.request(.confirmRename) }
                    .buttonStyle(.borderedProminent)
                    .disabled(self.model.renameDraft.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 360)
    }
}
