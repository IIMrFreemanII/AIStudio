import AppKit
import Foundation
import MetalGraphicsLib
import MGSurfaces

/// The Changes pane: uncommitted changes or those against the base branch, the selected file's diff (the library's
/// `DiffView`), the commit box (the files ticked go in; Draft writes the message with the chat's model), and the pull
/// request: its pill, or Create Pull Request… (a sheet over the window).
final class SideChangesPane: SideView {
    private let header = ChatSlot()
    private let error = ChatSlot()
    private let content = ChatSlot()
    private let commitBox = ChatSlot()
    private let footer = ChatSlot()
    private let rows: LazyVStack<SideChangeRow>
    private let diffSlot = ChatSlot()
    private lazy var commitText = SideTextArea(label: "Commit message", prompt: "Commit message", height: 64) { [weak self] text in
        self?.report("changes.commit", text)
    }
    private let commitButtons = ChatSlot()
    private var shown: SideChangesData?
    private var shownRows: [SideChangeRow] = []
    private var shownDiff: SideDiffData?
    private var diffView: DiffView?
    private let listFrame: Frame
    private lazy var list: UIElement = VStack(spacing: 0) {
        self.listFrame
        Divider()
        self.diffSlot.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    override init(chat: ChatSurfaceChat, store: ChatSurfaceStore) {
        var make: ((SideChangeRow) -> UIElement)?
        let rows = LazyVStack(alignment: .leading, spacing: 0, items: [SideChangeRow]()) { row in make?(row) ?? EmptyElement() }
        self.rows = rows
        self.listFrame = Frame(height: 70) {
            ScrollView { rows.padding(Inset(vertical: 4, horizontal: 0)).frame(maxWidth: .infinity, alignment: .leading) }
        }
        super.init(chat: chat, store: store)
        make = { [weak self] row in self?.row(row) ?? EmptyElement() }
        self.child = VStack(spacing: 0) {
            self.header
            self.error
            self.content.frame(maxWidth: .infinity, maxHeight: .infinity)
            self.commitBox
            self.footer
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    override var watched: [String] { ["changes", "changeRows", "diff", "commit"] }

    override func refresh(_ context: UIContext) {
        let data = self.side.changes
        let old = self.shown
        self.shown = data
        if old?.scopes != data.scopes || old?.scope != data.scope || old?.refreshing != data.refreshing || old == nil {
            self.header.set([self.makeHeader(data)], context)
        }
        if old?.error != data.error || old == nil {
            self.error.set(data.error.isEmpty ? [] : [self.makeError(data.error)], context)
        }
        if old?.repo != data.repo || old?.empty != data.empty || old?.emptyMessage != data.emptyMessage
            || (old?.refreshing != data.refreshing && !data.repo) || old == nil {
            if !data.repo {
                self.content.set([data.refreshing
                    ? VStack { Spacer(); SideUI.spinner(14); Spacer() }.frame(maxWidth: .infinity, maxHeight: .infinity)
                    : SideUI.empty("arrow.triangle.branch", "Not a git repository", message: "Run git init in the project folder to see changes here.")], context)
            } else if !data.empty.isEmpty {
                self.content.set([SideUI.empty("checkmark.circle", data.empty, message: data.emptyMessage)], context)
            } else {
                self.content.set([self.list], context)
            }
        }
        let rows = self.side.changeRows
        if rows != self.shownRows {
            // As tall as its rows, six at most.
            if rows.count != self.shownRows.count {
                self.listFrame.height = Float(min(max(rows.count, 2), 6)) * 26 + 8
                context.invalidateLayout(of: self.listFrame)
            }
            self.shownRows = rows
            self.rows.setItems(rows, context)
        }
        let diff = self.side.diff
        if diff != self.shownDiff {
            self.updateDiff(diff, context)
            self.shownDiff = diff
        }
        if old?.commitShown != data.commitShown || old == nil {
            self.commitBox.set(data.commitShown ? [VStack(spacing: 0) {
                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    self.commitText
                    self.commitButtons
                }
                .padding(12)
            }] : [], context)
        }
        self.commitText.take(self.side.commit, context)
        if data.commitShown, old.map({ !Self.sameCommit($0, data) }) ?? true { self.commitButtons.set([self.makeCommitButtons(data)], context) }
        if old?.footer != data.footer || old?.pr != data.pr || old == nil {
            self.footer.set(self.makeFooter(data), context)
        }
    }

    private static func sameCommit(_ a: SideChangesData, _ b: SideChangesData) -> Bool {
        a.commitTitle == b.commitTitle && a.commitEnabled == b.commitEnabled && a.commitHelp == b.commitHelp && a.pushEnabled == b.pushEnabled
            && a.drafting == b.drafting && a.draftEnabled == b.draftEnabled && a.draftHelp == b.draftHelp && a.coAuthor == b.coAuthor
            && a.commitShown == b.commitShown
    }

    private func makeHeader(_ data: SideChangesData) -> UIElement {
        var parts: [UIElement] = []
        if data.repo, !data.scopes.isEmpty {
            let picker = Picker("", selection: data.scope, onSelectionChange: { [weak self] tag in
                if let scope = tag.base as? String { self?.ask("side/changes:scope:" + scope) }
            }) { () -> [UIElement] in
                data.scopes.map { Text($0.title).tag($0.id) }
            }
            .pickerStyle(.segmented)
            .accessibilityLabel("Changes")
            parts.append(picker.fixedSize())
        }
        parts.append(Spacer(minLength: 0))
        parts.append(data.refreshing
            ? SideUI.spinner().frame(width: 22, height: 22)
            : self.icon("arrow.clockwise", "Refresh", help: "Refresh", action: "side/changes:refresh"))
        return VStack(spacing: 0) {
            HStack(spacing: 8) { () -> [UIElement] in parts }
                .padding(Inset(vertical: 0, horizontal: 12))
                .frame(maxWidth: .infinity, minHeight: CodingSideMetrics.headerHeight, maxHeight: CodingSideMetrics.headerHeight)
            Divider()
        }
    }

    private func makeError(_ text: String) -> UIElement {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 6) {
                Text(text).font(ChatUI.footnote).foregroundColor(.destructive).lineLimit(4).textSelection(.enabled)
                Spacer(minLength: 0)
                self.icon("xmark", "Dismiss Error", help: "Dismiss", action: "side/changes:dismissError")
            }
            .padding(Inset(vertical: 6, horizontal: 12))
            .background(.destructive.withAlpha(0.10))
            Divider()
        }
    }

    private func row(_ row: SideChangeRow) -> UIElement {
        let path = row.path
        var parts: [UIElement] = []
        if let included = row.included {
            parts.append(Button(action: { [weak self] in self?.ask("side/changes:include:" + path) }) {
                ChatUI.symbol(included ? "checkmark.square.fill" : "square", size: 12, color: included ? .accent : .secondaryLabel)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Include \(row.name) in the commit")
            .help("Include it in the next commit"))
        }
        parts.append(Text(row.letter).font(ChatUI.semibold(ChatUI.mono)).foregroundColor(SideUI.tone(row.tone)).frame(width: 16))
        parts.append(Text(row.name).font(ChatUI.medium(ChatUI.callout)).lineLimit(1))
        if !row.folder.isEmpty {
            parts.append(Text(row.folder).font(ChatUI.footnote).foregroundColor(.secondaryLabel).lineLimit(1).truncationMode(.middle))
        }
        parts.append(Spacer(minLength: 4))
        if !row.added.isEmpty { parts.append(Text(row.added).font(ChatUI.footnote).foregroundColor(.success).monospacedDigit()) }
        if !row.removed.isEmpty { parts.append(Text(row.removed).font(ChatUI.footnote).foregroundColor(.destructive).monospacedDigit()) }
        let item = ListRow(selected: row.selected, height: 26, spacing: 6, action: { [weak self] in self?.ask("side/changes:select:" + path) }) {
            HStack(spacing: 6) { () -> [UIElement] in parts }
        }
        let element = ChatUI.contextMenu(item.help(row.path), row.menu, chat: self.id, store: self.store)
        return self.anchored("change-row:" + path, element)
    }

    private func updateDiff(_ diff: SideDiffData, _ context: UIContext) {
        let old = self.shownDiff
        switch diff.state {
        case "lines":
            if let view = self.diffView, old?.state == "lines", old?.path == diff.path {
                if old?.lines != diff.lines { view.setLines(diff.lines, context) }
            } else {
                let view = DiffView(title: diff.path, lines: diff.lines, maxVisibleLines: max(diff.lines.count, 1))
                self.diffView = view
                var parts: [UIElement] = [view]
                if diff.more > 0 {
                    parts.append(Text("\(diff.more) more lines: open the file to see them all")
                        .font(ChatUI.footnote).foregroundColor(.secondaryLabel).padding(Inset(vertical: 6, horizontal: 4)))
                }
                self.diffSlot.set([ScrollView {
                    VStack(alignment: .leading, spacing: 0) { () -> [UIElement] in parts }.padding(8)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)], context)
            }
        case "binary":
            self.diffView = nil
            self.diffSlot.set([self.titled(diff.path, Text("No textual diff (binary file)").font(ChatUI.callout).foregroundColor(.secondaryLabel)
                .frame(maxWidth: .infinity, maxHeight: .infinity))], context)
        case "loading":
            self.diffView = nil
            self.diffSlot.set([self.titled(diff.path, VStack { Spacer(); SideUI.spinner(12); Spacer() }.frame(maxWidth: .infinity, maxHeight: .infinity))], context)
        default:
            self.diffView = nil
            self.diffSlot.set([], context)
        }
    }

    private func titled(_ path: String, _ element: UIElement) -> UIElement {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text(path).font(ChatUI.medium(ChatUI.footnote)).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
            }
            .padding(Inset(vertical: 0, horizontal: 12))
            .frame(maxWidth: .infinity, minHeight: 26, maxHeight: 26)
            .background(.groupedBackground)
            Divider()
            element
        }
    }

    private func makeCommitButtons(_ data: SideChangesData) -> UIElement {
        let draft: UIElement = data.drafting
            ? HStack(spacing: 5) { SideUI.spinner(); Text("Draft").font(ChatUI.callout).foregroundColor(.secondaryLabel) }.frame(height: 24)
            : self.button(ChatButtonSpec("Draft", action: "side/changes:draft", symbol: "sparkles", help: data.draftHelp, enabled: data.draftEnabled))
        let commit = self.anchored("commit-button", self.button(ChatButtonSpec(data.commitTitle, action: "side/changes:commit", help: data.commitHelp,
                                                                                style: .prominent, enabled: data.commitEnabled)))
        let more = Menu("More", items: { [weak self] in
            self?.menuItems([ChatMenuEntry.item("Commit and Push", "side/changes:commitPush", enabled: data.pushEnabled)]) ?? []
        })
        .help("Commit and Push")
        var parts: [UIElement] = [HStack(spacing: 8) {
            draft
            Spacer(minLength: 0)
            commit
            more
        }]
        if !data.coAuthor.isEmpty {
            parts.append(Text("Adds: " + data.coAuthor).font(ChatUI.footnote).foregroundColor(.secondaryLabel).lineLimit(2).truncationMode(.middle))
        }
        return VStack(alignment: .leading, spacing: 8) { () -> [UIElement] in parts }
    }

    private func makeFooter(_ data: SideChangesData) -> [UIElement] {
        let element: UIElement
        switch data.footer {
        case "pr":
            element = HStack(spacing: 8) {
                SideUI.pullRequestPill(data.pr, chat: self.id, store: self.store)
                Text(data.pr.title).font(ChatUI.footnote).foregroundColor(.secondaryLabel).lineLimit(1)
                Spacer(minLength: 0)
                self.button(ChatButtonSpec("Open", action: "side/pr:open", help: "Open the pull request in your browser"))
            }
            .padding(Inset(vertical: 8, horizontal: 12))
        case "create":
            element = self.anchored("create-pr", Button(action: { [weak self] in self?.ask("side/pr:create") }) {
                Text("Create Pull Request…").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .accessibilityLabel("Create Pull Request…")
            .frame(maxWidth: .infinity)
            .padding(12))
        case "gh":
            element = Text("Pull requests need the GitHub CLI (gh) signed in and an origin remote.")
                .font(ChatUI.footnote).foregroundColor(.secondaryLabel).lineLimit(nil)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
        default:
            return []
        }
        return [VStack(spacing: 0) {
            Divider()
            element
        }]
    }
}

extension SideUI {
    /// A pull request's number and state (checks, merged, closed…); a click opens it.
    static func pullRequestPill(_ pr: SidePullRequest, chat: String, store: ChatSurfaceStore) -> UIElement {
        Button(action: { [weak store] in store?.request(.invoke(chat, "side/pr:open")) }) {
            HStack(spacing: 4) { () -> [UIElement] in
                var parts: [UIElement] = [Text("#\(pr.number)").font(ChatUI.medium(ChatUI.footnote))]
                if pr.running { parts.append(SideUI.spinner(9)) }
                parts.append(Text(pr.state).font(ChatUI.footnote).foregroundColor(SideUI.tone(pr.tone)))
                return parts
            }
        }
        .buttonStyle(.bordered)
        .accessibilityLabel("Pull Request #\(pr.number)")
        .help(pr.help)
    }
}

// MARK: Plans

/// The Plans pane: the agent's plans in this chat, newest first, and the selected one rendered (with Approve and Keep
/// Planning while it waits).
final class SidePlansPane: SideView {
    private let header = ChatSlot()
    private let content = ChatSlot()
    private let rows: LazyVStack<SidePlanRow>
    private let detailHeader = ChatSlot()
    private let answer = ChatSlot()
    private let markdown = MarkdownText("")
    private let note: SideField
    private var shown: SidePlansData?
    private var shownRows: [SidePlanRow] = []
    private var listShown: Bool?
    private let listFrame: Frame
    private lazy var list: UIElement = VStack(spacing: 0) {
        self.listFrame
        Divider()
        self.detailHeader
        ScrollView { self.markdown.padding(14).frame(maxWidth: .infinity, alignment: .leading) }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        self.answer
    }

    override init(chat: ChatSurfaceChat, store: ChatSurfaceStore) {
        var make: ((SidePlanRow) -> UIElement)?
        let rows = LazyVStack(alignment: .leading, spacing: 0, items: [SidePlanRow]()) { row in make?(row) ?? EmptyElement() }
        self.rows = rows
        self.listFrame = Frame(height: 48) {
            ScrollView { rows.padding(Inset(vertical: 4, horizontal: 0)).frame(maxWidth: .infinity, alignment: .leading) }
        }
        self.note = SideField("Note", prompt: "What to change (optional)") { _ in }
        super.init(chat: chat, store: store)
        make = { [weak self] row in self?.row(row) ?? EmptyElement() }
        self.child = VStack(spacing: 0) {
            self.header
            self.content.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    override var watched: [String] { ["planRows", "plans"] }

    override func refresh(_ context: UIContext) {
        let data = self.side.plans
        let old = self.shown
        self.shown = data
        if old?.count != data.count || old == nil { self.header.set([SideUI.header("Plans", count: data.count, [])], context) }
        let rows = self.side.planRows
        if rows != self.shownRows {
            // As tall as its rows, five at most.
            if rows.count != self.shownRows.count {
                self.listFrame.height = Float(min(max(rows.count, 1), 5)) * 38 + 8
                context.invalidateLayout(of: self.listFrame)
            }
            self.shownRows = rows
            self.rows.setItems(rows, context)
        }
        let listed = data.count > 0
        if listed != self.listShown || (!listed && old?.planMode != data.planMode) {
            self.listShown = listed
            if listed {
                self.content.set([self.list], context)
            } else {
                let button = data.planMode.map { self.anchored("plans-empty-plan-mode", self.button($0)) }
                self.content.set([SideUI.empty("list.bullet.clipboard", "No plans yet",
                                               message: "In Plan mode the agent explores the project and proposes a plan; it shows here and is saved with the chat.",
                                               button: button)], context)
            }
        }
        guard listed else { return }
        if old?.callID != data.callID || old?.status != data.status || old?.statusLine != data.statusLine || old?.menu != data.menu || old == nil {
            self.detailHeader.set([self.makeDetailHeader(data)], context)
        }
        if old?.markdown != data.markdown || old == nil { self.markdown.setMarkdown(data.markdown, context) }
        if old?.waiting != data.waiting || old == nil {
            self.answer.set(data.waiting ? [self.makeAnswer()] : [], context)
        }
    }

    static func glyph(_ status: String) -> UIElement {
        switch status {
        case "waiting": ChatUI.symbol("hand.raised.fill", size: 12, color: .warning).help("Waiting for your answer")
        case "running": SideUI.spinner()
        case "approved": ChatUI.symbol("checkmark.circle.fill", size: 12, color: .success)
        default: ChatUI.symbol("arrow.uturn.backward.circle", size: 12, color: .secondaryLabel)
        }
    }

    private func row(_ row: SidePlanRow) -> UIElement {
        let call = row.callID
        let item = ListRow(selected: row.selected, height: 38, spacing: 8, action: { [weak self] in self?.ask("side/plans:select:" + call) }) {
            Self.glyph(row.status).frame(width: 14)
            VStack(alignment: .leading, spacing: 1) {
                Text(row.title).font(ChatUI.medium(ChatUI.callout)).lineLimit(1)
                Text(row.line).font(ChatUI.footnote).foregroundColor(.secondaryLabel).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        return self.anchored("side-plan:" + call, ChatUI.contextMenu(item, row.menu, chat: self.id, store: self.store))
    }

    private func makeDetailHeader(_ data: SidePlansData) -> UIElement {
        let menu = data.menu
        return VStack(spacing: 0) {
            HStack(spacing: 6) {
                Self.glyph(data.status)
                Text(data.statusLine).font(ChatUI.footnote).foregroundColor(.secondaryLabel).lineLimit(1)
                Spacer(minLength: 4)
                self.icon("doc.on.doc", "Copy Plan", help: "Copy the plan", action: "side/plans:copy")
                Menu("More", items: { [weak self] in self?.menuItems(menu) ?? [] }).help("More")
            }
            .padding(Inset(vertical: 0, horizontal: 10))
            .frame(maxWidth: .infinity, minHeight: 34, maxHeight: 34)
            .background(.controlBackground)
            Divider()
        }
    }

    private func makeAnswer() -> UIElement {
        VStack(spacing: 0) {
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    self.button(ChatButtonSpec("Approve", action: "plan:acceptEdits", help: "Approve the plan; edits go ahead without asking",
                                               style: .prominent))
                    self.button(ChatButtonSpec("Approve, Ask Each Time", action: "plan:ask", help: "Approve the plan; ask before each edit"))
                    Spacer(minLength: 0)
                }
                HStack(spacing: 8) {
                    self.note.field.frame(maxWidth: .infinity)
                    Button("Keep Planning") { [weak self] in
                        guard let self else { return }
                        self.store.request(.keepPlanning(self.id, self.note.field.text))
                    }
                    .buttonStyle(.bordered)
                    .accessibilityLabel("Keep Planning")
                    .help("Ask the agent to change the plan (with the note, if any)")
                }
            }
            .padding(12)
        }
    }
}

// MARK: The flow run

/// A flow run's pane while it is open: every agent by phase, live; a click on an agent shows its steps and what it
/// ended with.
final class SideFlowPane: SideView {
    private let slot = ChatSlot()
    private var shown: SideFlowData?

    override init(chat: ChatSurfaceChat, store: ChatSurfaceStore) {
        super.init(chat: chat, store: store)
        self.child = self.slot.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    override var watched: [String] { ["flow"] }

    override func refresh(_ context: UIContext) {
        let data = self.side.flow
        guard data != self.shown else { return }
        let old = self.shown
        self.shown = data
        // Only the header's clock moved: the header alone is made again.
        if var o = old {
            o.clock = data.clock
            o.cost = data.cost
            if o == data, let header = self.headerSlot {
                header.set([self.makeHeader(data)], context)
                return
            }
        }
        let header = ChatSlot()
        header.set([self.makeHeader(data)], nil)
        self.headerSlot = header
        var parts: [UIElement] = []
        if !data.empty.isEmpty {
            parts.append(Text(data.empty).font(ChatUI.footnote).foregroundColor(.secondaryLabel).padding(14))
        }
        for group in data.groups {
            parts.append(Text(group.title).font(ChatUI.semibold(ChatUI.footnote)).foregroundColor(.secondaryLabel)
                .padding(Inset(left: 12, top: 12, right: 12, bottom: 4)))
            for agent in group.agents {
                parts.append(self.agent(agent))
                parts.append(Divider())
            }
        }
        var column: [UIElement] = [
            header,
            ScrollView {
                VStack(alignment: .leading, spacing: 0) { () -> [UIElement] in parts }.frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity),
        ]
        if !data.logs.isEmpty || !data.error.isEmpty || !data.result.isEmpty {
            var foot: [UIElement] = []
            if !data.logs.isEmpty {
                foot.append(VStack(alignment: .leading, spacing: 2) { () -> [UIElement] in
                    data.logs.map { Text($0).font(ChatUI.mono).foregroundColor(.secondaryLabel).lineLimit(1) }
                })
            }
            if !data.error.isEmpty { foot.append(Text(data.error).font(ChatUI.footnote).foregroundColor(.destructive).lineLimit(4).textSelection(.enabled)) }
            if !data.result.isEmpty {
                foot.append(VStack(alignment: .leading, spacing: 4) {
                    Text("Result").font(ChatUI.semibold(ChatUI.footnote)).foregroundColor(.secondaryLabel)
                    ScrollView {
                        Text(data.result).font(ChatUI.mono).textSelection(.enabled).lineLimit(nil).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 160)
                })
            }
            column.append(Divider())
            column.append(VStack(alignment: .leading, spacing: 6) { () -> [UIElement] in foot }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading))
        }
        self.slot.set([VStack(spacing: 0) { () -> [UIElement] in column }.frame(maxWidth: .infinity, maxHeight: .infinity)], context)
    }

    private var headerSlot: ChatSlot?

    private func makeHeader(_ data: SideFlowData) -> UIElement {
        var parts: [UIElement] = [
            SideUI.flowGlyph(data.status),
            Text(data.name).font(Theme.current.typography.headline).lineLimit(1),
            Text(data.statusTitle).font(ChatUI.footnote).foregroundColor(SideUI.tone(data.statusTone)).lineLimit(1),
            Text(data.clock).font(ChatUI.footnote).foregroundColor(.secondaryLabel).monospacedDigit().lineLimit(1),
        ]
        if !data.cost.isEmpty {
            parts.append(Text(data.cost).font(ChatUI.footnote).foregroundColor(.secondaryLabel).lineLimit(1)
                .help("Estimate: run time × the GPU's price. Parallel agents share the GPU."))
        }
        parts.append(Spacer(minLength: 0))
        if data.canStop { parts.append(self.button(ChatButtonSpec("Stop", action: "side/flow:stop", help: "Stop the run"))) }
        parts.append(self.icon("xmark", "Close Run", help: "Close Run: take it off the side panel (it goes on running)",
                               action: "side/flow:close", anchor: "flow-close"))
        return VStack(spacing: 0) {
            HStack(spacing: 8) { () -> [UIElement] in parts }
                .padding(Inset(vertical: 0, horizontal: 12))
                .frame(maxWidth: .infinity, minHeight: CodingSideMetrics.headerHeight, maxHeight: CodingSideMetrics.headerHeight)
            Divider()
        }
    }

    private func agent(_ a: SideFlowAgent) -> UIElement {
        let id = a.id
        var summary: [UIElement] = [HStack(spacing: 8) { () -> [UIElement] in
            var row: [UIElement] = [SideUI.flowGlyph(a.status).frame(width: 14),
                                    Text(a.label).font(ChatUI.callout).lineLimit(1).truncationMode(.middle)]
            if a.edit {
                row.append(Text("edit").font(ChatUI.medium(ChatUI.footnote)).foregroundColor(.accent)
                    .padding(Inset(vertical: 0, horizontal: 6)).frame(height: 18).background(.accent.withAlpha(0.14), in: .capsule))
            }
            row.append(Spacer(minLength: 4))
            if !a.tokens.isEmpty { row.append(Text(a.tokens).font(ChatUI.footnote).foregroundColor(.secondaryLabel).monospacedDigit().help(a.tokensHelp)) }
            row.append(Text(a.duration).font(ChatUI.footnote).foregroundColor(.secondaryLabel).monospacedDigit())
            return row
        }]
        if !a.last.isEmpty {
            summary.append(Text(a.last).font(ChatUI.footnote).foregroundColor(a.lastFailed ? .destructive : .secondaryLabel).lineLimit(1)
                .padding(Inset(left: 22, top: 0, right: 0, bottom: 0)))
        }
        if !a.branch.isEmpty {
            summary.append(HStack(spacing: 4) {
                ChatUI.symbol("arrow.triangle.branch", size: 9)
                Text(a.branch).font(ChatUI.footnote).foregroundColor(.secondaryLabel).lineLimit(1).truncationMode(.middle)
            }
            .padding(Inset(vertical: 0, horizontal: 6)).frame(height: 18).background(.fill, in: .capsule)
            .padding(Inset(left: 22, top: 0, right: 0, bottom: 0)))
        }
        var parts: [UIElement] = [Button(action: { [weak self] in self?.ask("side/flow:agent:" + id) }) {
            VStack(alignment: .leading, spacing: 3) { () -> [UIElement] in summary }
                .padding(Inset(vertical: 7, horizontal: 12))
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(a.label)
        .help(a.open ? "Hide its steps" : "Show its steps")]
        if a.open {
            var details: [UIElement] = []
            if !a.steps.isEmpty {
                details.append(VStack(alignment: .leading, spacing: 2) { () -> [UIElement] in
                    a.steps.map { Text($0).font(ChatUI.mono).foregroundColor(.secondaryLabel).lineLimit(2) }
                })
            }
            if !a.output.isEmpty {
                details.append(Text(a.output).font(a.outputMono ? ChatUI.mono : ChatUI.footnote).textSelection(.enabled).lineLimit(nil))
            }
            if !a.error.isEmpty { details.append(Text(a.error).font(ChatUI.footnote).foregroundColor(.destructive).textSelection(.enabled).lineLimit(nil)) }
            parts.append(VStack(alignment: .leading, spacing: 8) { () -> [UIElement] in details }
                .padding(Inset(left: 34, top: 0, right: 12, bottom: 10))
                .frame(maxWidth: .infinity, alignment: .leading))
        }
        return self.anchored("flow-agent:" + id, VStack(alignment: .leading, spacing: 0) { () -> [UIElement] in parts })
    }
}
