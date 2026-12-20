import AIStudioLibrary
import Foundation
import GraphRuntime
import MLXDiffusionCore
import MovieCore
import NodesStandard
import ChatKit
import NodesRemote

// The welcome page's app side: its recents, and what its buttons do. The page itself is MetalGraphics
// (`MGSurfaces.WelcomePage`, kept in step by `WelcomeBridge`); this file imports neither SwiftUI nor MetalGraphics.

/// The recents, named here for `WelcomeBridge`, which imports no ChatKit (it would bring SwiftUI's names).
package typealias WelcomeRecentsList = WelcomeRecents

extension AppModel {
    /// The Studio Agent has a language model: the idea box takes ideas.
    package var welcomeAgentReady: Bool { defaultChatModel != nil || studio.chat?.modelKey != nil }

    /// A GPU server's model list is still loading (no answer or error from it yet).
    package var welcomeCheckingModels: Bool {
        !llm.refreshing.isEmpty || llm.servers.contains { llm.listings[$0.id] == nil && llm.errors[$0.id] == nil }
    }

    /// Changes when something new could show in the recents.
    package var welcomeReloadKey: String {
        "\(history.count)-\(movies.count)-\(objects.count)-\(chats.count)-\(chatSummaries.count)-\(workflowTree.allWorkflows.count)"
    }

    /// A start card: `character`, `movie`, `object3d` or `prompt`.
    package func welcomeStart(_ kind: String) {
        switch kind {
        case "character": showCharacterGallery = true
        case "movie": moviesModel.newMovie()
        case "object3d": objects3D.newObject3D()
        case "prompt": newPromptChat()
        default: break
        }
    }

    /// Reads the recents off the main thread (chat transcripts, movie folders, output folders).
    package func loadWelcomeRecents() async -> WelcomeRecents {
        let chatStore = chatsModel.chatStore, movieStore = movieStore, objectStore = objectStore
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
        let items = collectGenerations(chats: chats, movies: movies, chatStore: chatStore, movieStore: movieStore,
                                       outputs: outputs, objectStore: objectStore)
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
        case .chat(let id): chatsModel.openChat(id)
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
        chatsModel.send(chat)
    }
}
