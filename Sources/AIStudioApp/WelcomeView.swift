import AIStudioLibrary
import Foundation
import GraphRuntime
import MLXDiffusionCore
import NodesStandard
import SwiftUI

/// The welcome page: in front when nothing else is open (and from Window › Welcome or the rail's house button).
/// An idea box for the Studio Agent, a start button per kind of work, and what was used lately.
struct WelcomeView: View {
    @Environment(AppModel.self) private var model
    @AppStorage("sidebarPanel") private var panelRaw = SidebarPanel.workflows.rawValue
    @AppStorage("sidebarOpen") private var panelOpen = true
    @State private var idea = ""
    @State private var recents: WelcomeRecents?
    @FocusState private var ideaFocused: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: MGSpace.xxxl) {
                header
                askBox
                section("Start") { startCards }
                section("Recent") { recentColumns }
            }
            .frame(maxWidth: 880, alignment: .leading)
            .padding(.horizontal, MGSpace.xxxl)
            .padding(.top, 44)
            .padding(.bottom, MGSpace.xxxl)
            .frame(maxWidth: .infinity)
        }
        .mgScrollIndicators()
        .background(MG.windowBackground)
        .mgTestAnchor("welcome-page")
        .task(id: reloadKey) { recents = await model.loadWelcomeRecents() }
        // The language models on the GPU servers, so the idea box knows whether the Studio Agent has one.
        .task { await model.llm.refreshAll() }
    }

    /// Changes when something new could show in the recents.
    private var reloadKey: String {
        "\(model.history.count)-\(model.movies.count)-\(model.chats.count)-\(model.chatSummaries.count)-\(model.workflowTree.allWorkflows.count)"
    }

    // MARK: header and idea box

    private var header: some View {
        HStack(spacing: MGSpace.md) {
            StudioOrb(actor: .architect, state: model.studio.isWorking ? .working : .idle, size: 34, pace: model.studio.pace)
                .frame(width: 40, height: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text("Welcome to AIStudio").font(.mgLargeTitle).foregroundStyle(MG.label)
                Text("Pictures, videos, films and characters, made on your cloud GPU.")
                    .font(.mgBody).foregroundStyle(MG.secondaryLabel)
            }
        }
    }

    private var agentReady: Bool { model.defaultChatModel != nil || model.studio.chat?.modelKey != nil }
    /// A GPU server's model list is still loading (no answer or error from it yet).
    private var checkingModels: Bool {
        let llm = model.llm
        return !llm.refreshing.isEmpty || llm.servers.contains { llm.listings[$0.id] == nil && llm.errors[$0.id] == nil }
    }
    private var trimmedIdea: String { idea.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var askBox: some View {
        VStack(alignment: .leading, spacing: MGSpace.xs) {
            HStack(spacing: MGSpace.sm) {
                TextField("What do you want to make?", text: $idea)
                    .textFieldStyle(.plain)
                    .font(.mgTitle3)
                    .focused($ideaFocused)
                    .onSubmit(ask)
                    .disabled(!agentReady)
                    .mgTestAnchor("welcome-ask")
                Button(action: ask) {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(MG.accentForeground)
                        .frame(width: 26, height: 26)
                        .background(Circle().fill(MG.accent))
                }
                .buttonStyle(.plain)
                .disabled(trimmedIdea.isEmpty || !agentReady)
                .opacity(trimmedIdea.isEmpty || !agentReady ? 0.4 : 1)
                .mgHelp("Ask the Studio Agent (Return)")
                .accessibilityLabel("Ask the Studio Agent")
            }
            .padding(.leading, MGSpace.md)
            .padding(.trailing, MGSpace.xs)
            .padding(.vertical, MGSpace.xs)
            .background(RoundedRectangle(cornerRadius: MGRadius.lg, style: .continuous).fill(MG.controlBackground))
            .mgHairline(RoundedRectangle(cornerRadius: MGRadius.lg, style: .continuous), color: MG.border)
            .overlay {
                if ideaFocused {
                    RoundedRectangle(cornerRadius: MGRadius.lg + 1.75, style: .continuous)
                        .stroke(MG.focusRing, lineWidth: 3.5).padding(-1.75).allowsHitTesting(false)
                }
            }
            if agentReady {
                Text("The Studio Agent takes it from there: it opens what's needed and asks before anything costs money.")
                    .font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
            } else if checkingModels {
                Text("Looking for a language model on your GPU servers…")
                    .font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
            } else {
                HStack(spacing: MGSpace.xs) {
                    Text("Add a language model in Servers to ask the Studio Agent.")
                        .font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
                    Button("Open Servers") { model.showServersPanel = true }
                        .buttonStyle(.mg(.borderless)).controlSize(.small)
                }
            }
        }
    }

    /// Opens the Studio Agent with the idea and sends it.
    private func ask() {
        let text = trimmedIdea
        guard !text.isEmpty, agentReady else { return }
        model.askStudioAgent(text)
        idea = ""
    }

    // MARK: start

    private var startCards: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 180), spacing: MGSpace.md, alignment: .top)],
                  alignment: .leading, spacing: MGSpace.md) {
            Button { model.showCharacterGallery = true } label: {
                WelcomeCard(icon: "person.2", title: "Character Chat",
                            detail: "Talk with a character you make, with photos and videos.")
            }
            .buttonStyle(.plain)
            .mgTestAnchor("welcome-start:character")
            Button { model.newMovie() } label: {
                WelcomeCard(icon: "film", title: "Movie", detail: "From an idea to a short film, one approved step at a time.")
            }
            .buttonStyle(.plain)
            .mgTestAnchor("welcome-start:movie")
            Button { model.newPromptChat() } label: {
                WelcomeCard(icon: "wand.and.stars", title: "Prompt Chat",
                            detail: "An agent writes, drafts and judges prompts with you.")
            }
            .buttonStyle(.plain)
            .mgTestAnchor("welcome-start:prompt")
            MGMenuButton(kind: .plain, items: {
                MGMenuItem.button("Blank Workflow", icon: "square.dashed") { model.showBlankWorkflow() }
                MGMenuItem.button("From a Preset…", icon: "square.grid.2x2") { model.showPresetGallery = true }
                MGMenuItem.divider
                MGMenuItem.button("Open…", icon: "folder") { AppCommands.openPanel(model: model) }
            }) {
                WelcomeCard(icon: "point.3.connected.trianglepath.dotted", title: "Workflow",
                            detail: "A node graph: blank, from a preset, or one you saved.", menu: true)
            }
            .mgTestAnchor("welcome-start:workflow")
        }
    }

    // MARK: recents

    private var recentColumns: some View {
        HStack(alignment: .top, spacing: MGSpace.xl) {
            column("Chats", panel: .chats, items: recents?.chats,
                   empty: "Character, prompt and coding chats show here.")
            column("Movies", panel: .movies, items: recents?.movies, empty: "Films you start show here.")
            column("Workflows", panel: .workflows, items: recents?.workflows,
                   empty: "Workflows you save or run show here.")
        }
    }

    private func column(_ title: String, panel: SidebarPanel, items: [WelcomeRecents.Item]?, empty: String) -> some View {
        VStack(alignment: .leading, spacing: MGSpace.xxs) {
            HStack {
                Text(title).font(.mgHeadline).foregroundStyle(MG.label)
                Spacer()
                Button("Show All") { panelRaw = panel.rawValue; panelOpen = true }
                    .buttonStyle(.mg(.borderless)).controlSize(.small)
                    .mgTestAnchor("welcome-show-all:\(panel.rawValue)")
            }
            .padding(.bottom, MGSpace.xxs)
            if let items {
                if items.isEmpty {
                    Text(empty).font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.vertical, MGSpace.xs)
                }
                ForEach(items) { item in
                    Button { model.openRecent(item.open) } label: { WelcomeRecentRow(item: item) }
                        .buttonStyle(.plain)
                        .mgTestAnchor("welcome-recent:\(item.id)")
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .mgTestAnchor("welcome-recents:\(panel.rawValue)")
    }

    private func section<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: MGSpace.md) {
            Text(title.uppercased()).font(.mg(size: 11, weight: .semibold)).foregroundStyle(MG.tertiaryLabel)
            content()
        }
    }
}

/// A start button: an icon tile, a title and a line about it, on a card that lights up under the pointer.
private struct WelcomeCard: View {
    let icon: String
    let title: String
    let detail: String
    var menu = false
    @State private var hover = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: MGRadius.lg, style: .continuous)
        VStack(alignment: .leading, spacing: MGSpace.sm) {
            HStack {
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(MG.accent)
                    .frame(width: 32, height: 32)
                    .background(RoundedRectangle(cornerRadius: MGRadius.md, style: .continuous).fill(MG.accent.opacity(0.13)))
                Spacer()
                if menu {
                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .bold)).foregroundStyle(MG.tertiaryLabel)
                }
            }
            Text(title).font(.mgHeadline).foregroundStyle(MG.label)
            Text(detail).font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
                .fixedSize(horizontal: false, vertical: true)
                .multilineTextAlignment(.leading)
        }
        .padding(MGSpace.md)
        .frame(maxWidth: .infinity, minHeight: 118, alignment: .topLeading)
        .background(shape.fill(hover ? MG.hover : MG.card))
        .mgHairline(shape, color: MG.separator)
        .contentShape(shape)
        .onHover { hover = $0 }
    }
}

/// A recent chat, movie or workflow: its picture (or kind icon), title, and kind and age.
private struct WelcomeRecentRow: View {
    let item: WelcomeRecents.Item
    @State private var hover = false

    var body: some View {
        HStack(spacing: MGSpace.sm) {
            Group {
                if let url = item.picture {
                    MGFileThumb(url: url)
                } else {
                    Image(systemName: item.icon).font(.system(size: 14)).foregroundStyle(MG.secondaryLabel)
                }
            }
            .frame(width: 38, height: 38)
            .background(MG.fill)
            .clipShape(RoundedRectangle(cornerRadius: MGRadius.md, style: .continuous))
            VStack(alignment: .leading, spacing: 1) {
                Text(item.title).font(.mgBody).foregroundStyle(MG.label).lineLimit(1).truncationMode(.tail)
                (Text(item.kind + " · ") + Text(item.date, format: .relative(presentation: .named)))
                    .font(.mgFootnote).foregroundStyle(MG.secondaryLabel).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(MGSpace.xxs)
        .background(RoundedRectangle(cornerRadius: MGRadius.md, style: .continuous).fill(hover ? MG.hover : .clear))
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - the recents

/// What the welcome page lists, newest first, about four of each.
struct WelcomeRecents: Equatable {
    enum Open: Equatable {
        case chat(UUID)
        case movie(UUID)
        case workflowFile(URL)
        /// A workflow that only has outputs: its graph comes from the newest one, in a tab named after it.
        case workflowOutput(URL, name: String)
    }

    struct Item: Identifiable, Equatable {
        var id: String
        var title: String
        var kind: String
        var date: Date
        var picture: URL?
        var icon: String
        var open: Open
    }

    var chats: [Item] = []
    var movies: [Item] = []
    var workflows: [Item] = []

    static let limit = 4
}

extension AppModel {
    /// Reads the recents off the main thread (chat transcripts, movie folders, output folders).
    func loadWelcomeRecents() async -> WelcomeRecents {
        let chatStore = chatStore, movieStore = movieStore
        var portraits: [UUID: URL] = [:]
        for c in characters { if let u = portraitURL(c) { portraits[c.id] = u } }
        let saved = workflowTree.allWorkflows
        let outputs = history.map {
            RecentWork.Output(url: $0.url, date: $0.date, folder: $0.workflow, isImage: $0.kind == .image)
        }
        // Loaded chats not saved yet still count (a new prompt chat).
        let unsaved: [WelcomeRecents.Item] = chats.filter { $0.isRecent && !chatStore.exists($0.id) && !$0.isGraphHelper && !$0.isStudio }
            .map { d in
                let kind = Self.chatKind(character: d.isCharacter, prompt: d.isPrompt, coding: d.isCoding)
                return WelcomeRecents.Item(id: "chat:\(d.id)", title: d.title, kind: kind.0, date: Date(),
                                           picture: d.transcript.characterIDs?.first.flatMap { portraits[$0] },
                                           icon: kind.1, open: .chat(d.id))
            }
        return await Task.detached(priority: .userInitiated) { () -> WelcomeRecents in
            var r = WelcomeRecents()
            let summaries = chatStore.list().filter { !$0.helper && !$0.studio && !$0.archived }
            r.chats = unsaved + summaries.prefix(WelcomeRecents.limit).map { s in
                let kind = Self.chatKind(character: s.character, prompt: s.prompt, coding: s.coding)
                let picture = s.characterID.flatMap { portraits[$0] }
                    ?? RecentWork.newestPicture(in: [chatStore.filesFolder(s.id)])
                return WelcomeRecents.Item(id: "chat:\(s.id)", title: s.title, kind: kind.0, date: s.updated,
                                           picture: picture, icon: kind.1, open: .chat(s.id))
            }
            r.chats = Array(r.chats.prefix(WelcomeRecents.limit))
            r.movies = movieStore.list().sorted { $0.modified > $1.modified }.prefix(WelcomeRecents.limit).map { m in
                let folder = movieStore.folder(m.id)
                let picture = RecentWork.newestPicture(in: ["keyframes", "cast", "shots"].map { folder.appendingPathComponent($0) })
                return WelcomeRecents.Item(id: "movie:\(m.id)", title: m.title, kind: m.stage.title, date: m.modified,
                                           picture: picture, icon: "film", open: .movie(m.id))
            }
            r.workflows = RecentWork.workflows(saved: saved, outputs: outputs, limit: WelcomeRecents.limit).compactMap { w in
                let open: WelcomeRecents.Open
                if let f = w.file { open = .workflowFile(f) }
                else if let o = w.output { open = .workflowOutput(o, name: w.name) }
                else { return nil }
                return WelcomeRecents.Item(id: "workflow:\(w.name)", title: w.name,
                                           kind: w.file == nil ? "Last run" : "Saved", date: w.date,
                                           picture: w.picture, icon: "point.3.connected.trianglepath.dotted", open: open)
            }
            return r
        }.value
    }

    /// A chat's kind as shown under its title, and the icon when it has no picture.
    nonisolated static func chatKind(character: Bool, prompt: Bool, coding: Bool) -> (String, String) {
        if character { return ("Character chat", "person.crop.circle") }
        if prompt { return ("Prompt chat", "wand.and.stars") }
        if coding { return ("Coding", "chevron.left.forwardslash.chevron.right") }
        return ("Chat", "bubble.left")
    }

    func openRecent(_ open: WelcomeRecents.Open) {
        switch open {
        case .chat(let id): openChat(id)
        case .movie(let id): openMovie(id)
        case .workflowFile(let url): _ = self.open(url)
        case .workflowOutput(let url, let name): openWorkflowOutput(url, name: name)
        }
    }

    /// Opens the graph saved in an output (a PNG's text chunk or a video's metadata) in a tab named `name`.
    func openWorkflowOutput(_ url: URL, name: String) {
        if url.pathExtension.lowercased() == "png" {
            guard let g = Self.embeddedGraph(in: url) else { _ = self.open(url); return }
            openTab(Self.restorable(g), name: name)
            return
        }
        Task {
            guard let json = StandardNodes.embeddedGraph(await MediaIO.readMetadata(url)),
                  let g = try? JSONDecoder().decode(Graph.self, from: Data(json.utf8)) else {
                lastError = "\(url.lastPathComponent) has no embedded graph"
                return
            }
            openTab(Self.restorable(g), name: name)
        }
    }

    /// The welcome page's idea box: the Studio Agent's panel opens and the idea is sent as its next message.
    func askStudioAgent(_ text: String) {
        openStudioAgent()
        guard let chat = studio.chat else { return }
        chat.draft = text
        send(chat)
    }
}
