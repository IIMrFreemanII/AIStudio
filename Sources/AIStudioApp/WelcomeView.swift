import AIStudioLibrary
import Foundation
import GraphRuntime
import LLMClient
import MGDesign
import MLXDiffusionCore
import MovieCore
import NodesStandard
import StudioUI
import SwiftUI
import Viewer3D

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
                section("Recent generations") { madeStrip }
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
        "\(model.history.count)-\(model.movies.count)-\(model.objects.count)-\(model.chats.count)-\(model.chatSummaries.count)-\(model.workflowTree.allWorkflows.count)"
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
            Button { model.moviesModel.newMovie() } label: {
                WelcomeCard(icon: "film", title: "Movie", detail: "From an idea to a short film, one approved step at a time.")
            }
            .buttonStyle(.plain)
            .mgTestAnchor("welcome-start:movie")
            Button { model.objects3D.newObject3D() } label: {
                WelcomeCard(icon: "cube", title: "3D Object",
                            detail: "One object from a picture or a GLB: versions, pins and game-ready exports.")
            }
            .buttonStyle(.plain)
            .mgTestAnchor("welcome-start:object3d")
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
            column("3D Objects", panel: .objects, items: recents?.objects, empty: "Objects you model show here.")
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

    // MARK: recent generations

    private var madeStrip: some View {
        Group {
            if let made = recents?.made {
                if made.isEmpty {
                    Text("Pictures and videos you make in workflows, chats and movies show here.")
                        .font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
                } else {
                    ScrollView(.horizontal) {
                        LazyHStack(spacing: MGSpace.sm) {
                            ForEach(Array(made.enumerated()), id: \.element.id) { i, m in
                                Button { model.openWelcomeMade(made, at: i) } label: { WelcomeMadeTile(made: m) }
                                    .buttonStyle(.plain)
                                    .mgTestAnchor("welcome-made:\(m.generation.url.lastPathComponent)")
                            }
                        }
                        .padding(.bottom, MGSpace.xs)
                    }
                    .mgScrollIndicators()
                    .frame(height: WelcomeMadeTile.size + MGSpace.xs)
                }
            }
        }
        .mgTestAnchor("welcome-made")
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
                Text("\(item.kind) · \(Text(item.date, format: .relative(presentation: .named)))")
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

/// A picture or video in the strip: its picture (a video's poster or first frame, with a play badge), its source
/// and age under the pointer.
private struct WelcomeMadeTile: View {
    static let size: CGFloat = 104
    let made: WelcomeRecents.Made
    @State private var poster: CGImage?
    @State private var hover = false

    var body: some View {
        let g = made.generation
        let shape = RoundedRectangle(cornerRadius: MGRadius.md, style: .continuous)
        ZStack {
            if g.isModel3D {
                Model3DThumb(url: g.url)
            } else if !g.isVideo || g.poster != nil {
                MGFileThumb(url: g.poster ?? g.url)
            } else if let poster {
                Image(decorative: poster, scale: 1).resizable().aspectRatio(contentMode: .fill)
            } else {
                Image(systemName: "film").foregroundStyle(MG.tertiaryLabel)
            }
        }
        .frame(width: Self.size, height: Self.size)
        .background(MG.fill)
        .clipShape(shape)
        .overlay(alignment: .bottomLeading) {
            if g.isVideo || g.isModel3D {
                Image(systemName: g.isModel3D ? "cube" : "play.fill").font(.system(size: 9, weight: .bold)).foregroundStyle(.white)
                    .frame(width: 20, height: 20).background(Circle().fill(.black.opacity(0.5))).padding(6)
            }
        }
        .mgHairline(shape, color: MG.separator)
        .opacity(hover ? 0.85 : 1)
        .contentShape(shape)
        .onHover { hover = $0 }
        .mgHelp(g.title)
        .accessibilityLabel(g.title)
        .task(id: g.url) {
            guard g.isVideo, g.poster == nil else { return }
            poster = await VideoPoster.load(g.url).image
        }
    }
}

// MARK: - the recents

/// What the welcome page lists, newest first, about four of each.
package struct WelcomeRecents: Equatable {
    package enum Open: Equatable {
        case chat(UUID)
        case movie(UUID)
        case object3d(UUID)
        case workflowFile(URL)
        /// A workflow that only has outputs: its graph comes from the newest one, in a tab named after it.
        case workflowOutput(URL, name: String)
    }

    package struct Item: Identifiable, Equatable {
        package var id: String
        package var title: String
        package var kind: String
        var date: Date
        package var picture: URL?
        var icon: String
        package var open: Open
    }

    /// A picture or video made anywhere, and where "Go to Source" takes it.
    package struct Made: Identifiable, Equatable {
        package var generation: RecentWork.Generation
        package var open: Open
        package var id: URL { generation.url }
    }

    package var chats: [Item] = []
    package var movies: [Item] = []
    var objects: [Item] = []
    package var workflows: [Item] = []
    /// Everything made lately, newest first (the strip).
    package var made: [Made] = []

    static let limit = 4
    static let madeLimit = 40
}

extension AppModel {
    /// Reads the recents off the main thread (chat transcripts, movie folders, output folders).
    package func loadWelcomeRecents() async -> WelcomeRecents {
        let chatStore = chatStore, movieStore = movieStore, objectStore = objectStore
        var portraits: [UUID: URL] = [:]
        for c in characters { if let u = charactersModel.portraitURL(c) { portraits[c.id] = u } }
        let saved = workflowTree.allWorkflows
        let outputs = history.map {
            RecentWork.Output(url: $0.url, date: $0.date, folder: $0.workflow, isImage: $0.kind == .image)
        }
        // Loaded chats not saved yet still count (a new prompt chat).
        let unsaved: [WelcomeRecents.Item] = chats.filter { $0.isRecent && !chatStore.exists($0.id) && !$0.isGraphHelper && !$0.isStudio && !$0.isObject3D }
            .map { d in
                let kind = Self.chatKind(character: d.isCharacter, prompt: d.isPrompt, coding: d.isCoding)
                return WelcomeRecents.Item(id: "chat:\(d.id)", title: d.title, kind: kind.0, date: Date(),
                                           picture: d.transcript.characterIDs?.first.flatMap { portraits[$0] },
                                           icon: kind.1, open: .chat(d.id))
            }
        return await Task.detached(priority: .userInitiated) { () -> WelcomeRecents in
            var r = WelcomeRecents()
            let all = chatStore.list(made: true)
            let summaries = all.filter { !$0.helper && !$0.studio && !$0.archived && !$0.object3D }
            r.chats = unsaved + summaries.prefix(WelcomeRecents.limit).map { s in
                let kind = Self.chatKind(character: s.character, prompt: s.prompt, coding: s.coding)
                let picture = s.characterID.flatMap { portraits[$0] }
                    ?? RecentWork.newestPicture(in: [chatStore.filesFolder(s.id)])
                return WelcomeRecents.Item(id: "chat:\(s.id)", title: s.title, kind: kind.0, date: s.updated,
                                           picture: picture, icon: kind.1, open: .chat(s.id))
            }
            r.chats = Array(r.chats.prefix(WelcomeRecents.limit))
            let movieList = movieStore.list()
            r.movies = movieList.sorted { $0.modified > $1.modified }.prefix(WelcomeRecents.limit).map { m in
                let folder = movieStore.folder(m.id)
                let picture = RecentWork.newestPicture(in: ["keyframes", "cast", "shots"].map { folder.appendingPathComponent($0) })
                return WelcomeRecents.Item(id: "movie:\(m.id)", title: m.title, kind: m.stage.title, date: m.modified,
                                           picture: picture, icon: "film", open: .movie(m.id))
            }
            r.objects = objectStore.list().prefix(WelcomeRecents.limit).map { o in
                WelcomeRecents.Item(id: "object3d:\(o.id)", title: o.name,
                                    kind: o.versions == 0 ? "No model yet" : "\(o.versions) version\(o.versions == 1 ? "" : "s")",
                                    date: o.modified, picture: o.picture, icon: "cube", open: .object3d(o.id))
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
            r.made = Self.welcomeMade(chats: all, movies: movieList, chatStore: chatStore, movieStore: movieStore,
                                      saved: saved, outputs: outputs, objectStore: objectStore)
            return r
        }.value
    }

    /// Everything made lately: workflow outputs, chat photos, videos and prompt drafts, movie takes.
    nonisolated static func welcomeMade(chats: [ChatSummary], movies: [MovieSummary], chatStore: ChatStore,
                                        movieStore: MovieStore, saved: [WorkflowEntry],
                                        outputs: [RecentWork.Output], objectStore: Object3DStore) -> [WelcomeRecents.Made] {
        typealias G = RecentWork.Generation
        var items: [G] = []
        for o in outputs {
            let ext = o.url.pathExtension.lowercased()
            guard o.isImage || AssetKind.videoExtensions.contains(ext) || ext == "glb" else { continue }
            items.append(G(url: o.url, date: o.date, isVideo: !o.isImage && ext != "glb", title: o.folder ?? "Output", source: .workflow(o.folder)))
        }
        for s in objectStore.list() {
            guard let p = try? objectStore.load(s.id) else { continue }
            for v in p.versions where v.origin != .imported {
                items.append(G(url: objectStore.url(p.id, relative: v.glb), date: v.made, isVideo: false,
                               title: "\(p.name) · v\(v.number)", source: .object3d(p.id)))
            }
        }
        for c in chats {
            let folder = chatStore.filesFolder(c.id)
            for f in c.made {
                let url = folder.appendingPathComponent(f.name)
                let poster = url.appendingPathExtension("jpg")
                items.append(G(url: url, date: f.date, isVideo: f.isVideo,
                               poster: f.isVideo && FileManager.default.fileExists(atPath: poster.path) ? poster : nil,
                               title: c.title, source: .chat(c.id)))
            }
        }
        for m in movies {
            guard let project = try? movieStore.load(m.id) else { continue }
            for made in project.made {
                items.append(G(url: movieStore.url(m.id, relative: made.take.file), date: made.take.date, isVideo: made.isVideo,
                               poster: made.take.poster.map { movieStore.url(m.id, relative: $0) },
                               title: "\(project.title) · \(made.title)", source: .movie(m.id)))
            }
        }
        let files = Dictionary(saved.map { ($0.name, $0.url) }, uniquingKeysWith: { a, _ in a })
        return RecentWork.generations(items, limit: WelcomeRecents.madeLimit).map { g in
            let open: WelcomeRecents.Open
            switch g.source {
            case .chat(let id): open = .chat(id)
            case .movie(let id): open = .movie(id)
            case .object3d(let id): open = .object3d(id)
            case .workflow(let name):
                if let name, let file = files[name] { open = .workflowFile(file) }
                else { open = .workflowOutput(g.url, name: name ?? g.url.deletingPathExtension().lastPathComponent) }
            }
            return WelcomeRecents.Made(generation: g, open: open)
        }
    }

    /// A chat's kind as shown under its title, and the icon when it has no picture.
    nonisolated static func chatKind(character: Bool, prompt: Bool, coding: Bool) -> (String, String) {
        if character { return ("Character chat", "person.crop.circle") }
        if prompt { return ("Prompt chat", "wand.and.stars") }
        if coding { return ("Coding", "chevron.left.forwardslash.chevron.right") }
        return ("Chat", "bubble.left")
    }

    package func openRecent(_ open: WelcomeRecents.Open) {
        switch open {
        case .chat(let id): openChat(id)
        case .movie(let id): moviesModel.openMovie(id)
        case .object3d(let id): objects3D.openObject3D(id)
        case .workflowFile(let url): _ = self.open(url)
        case .workflowOutput(let url, let name): openWorkflowOutput(url, name: name)
        }
    }

    /// Opens the graph saved in an output (a PNG's text chunk or a video's metadata) in a tab named `name`, or goes to
    /// an open tab of that name that already holds the same graph.
    func openWorkflowOutput(_ url: URL, name: String) {
        func show(_ g: Graph) {
            let g = Self.restorable(g)
            if let tab = tabs.first(where: { ($0.name == name || $0.name.hasPrefix(name + " ")) && Self.sameNodes($0.graph, g) }) {
                activate(tab.id)
            } else {
                openTab(g, name: name)
            }
        }
        if ["png", "glb"].contains(url.pathExtension.lowercased()) {
            guard let g = Self.embeddedGraph(in: url) else { _ = self.open(url); return }
            show(g)
            return
        }
        Task {
            guard let json = StandardNodes.embeddedGraph(await MediaIO.readMetadata(url)),
                  let g = try? JSONDecoder().decode(Graph.self, from: Data(json.utf8)) else {
                lastError = "\(url.lastPathComponent) has no embedded graph"
                return
            }
            show(g)
        }
    }

    /// The same nodes with the same inputs (where they sit on the canvas doesn't count).
    nonisolated static func sameNodes(_ a: Graph, _ b: Graph) -> Bool {
        a.nodes.count == b.nodes.count
            && zip(a.nodes, b.nodes).allSatisfy { $0.id == $1.id && $0.type == $1.type && $0.inputs == $1.inputs }
    }

    /// The strip's pictures and videos in the full-window viewer at `index`, ← → through them, with "Go to Source".
    package func openWelcomeMade(_ made: [WelcomeRecents.Made], at index: Int) {
        chatViewer = ChatViewerItem(urls: made.map(\.generation.url), index: index,
                                    titles: made.map(\.generation.title), sources: made.map(\.open))
    }

    /// The welcome page's idea box: the Studio Agent's panel opens and the idea is sent as its next message.
    package func askStudioAgent(_ text: String) {
        studio.open(chatID: nil)
        guard let chat = studio.chat else { return }
        chat.draft = text
        send(chat)
    }
}
