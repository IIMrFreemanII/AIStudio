import Foundation
import AIStudioLibrary
import ChatKit
import MLXDiffusionCore
import MovieCore
import NodesStandard

extension AppModel {
    /// Everything made so far, unsorted and unfiltered: workflow outputs, 3D object versions, chat files and movie
    /// takes. The Welcome page and the Studio agent's `find_generations` both start from this.
    nonisolated static func collectGenerations(chats: [ChatSummary], movies: [MovieSummary], chatStore: ChatStore,
                                               movieStore: MovieStore, outputs: [RecentWork.Output],
                                               objectStore: Object3DStore) -> [RecentWork.Generation] {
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
        return items
    }

    /// The newest `limit` generations, one per file, leaving out files that are gone (reads the stores on the
    /// calling thread: from the main actor use `searchGenerations`, which reads them off it).
    package func recentGenerations(limit: Int) -> [RecentWork.Generation] {
        let items = Self.collectGenerations(chats: chatsModel.chatStore.list(made: true), movies: movieStore.list(),
                                            chatStore: chatsModel.chatStore, movieStore: movieStore,
                                            outputs: generationOutputs, objectStore: objectStore)
        return RecentWork.generations(items, limit: limit)
    }

    var generationOutputs: [RecentWork.Output] {
        history.map { RecentWork.Output(url: $0.url, date: $0.date, folder: $0.workflow, isImage: $0.kind == .image) }
    }

    /// Past generations matching the words, kind and age, newest first, each with its prompt when a workflow's
    /// embedded graph has one. Files are read off the main actor, eight at a time.
    package func searchGenerations(query: String?, kind: GenerationKind?, days: Int?, limit: Int) async -> [GenerationMatch] {
        let chatStore = chatsModel.chatStore, movieStore = movieStore, objectStore = objectStore
        let outputs = generationOutputs
        let fields = Self.promptFields
        let since = days.map { Date().addingTimeInterval(-Double($0) * 86400) }
        return await Task.detached(priority: .userInitiated) { () -> [GenerationMatch] in
            let items = AppModel.collectGenerations(chats: chatStore.list(made: true), movies: movieStore.list(), chatStore: chatStore,
                                           movieStore: movieStore, outputs: outputs, objectStore: objectStore)
            let recent = RecentWork.generations(items, limit: 400)
            var prompts: [URL: String] = [:]
            await withTaskGroup(of: (URL, String?).self) { group in
                var running = 0
                for g in recent {
                    guard case .workflow = g.source, !g.isModel3D else { continue }
                    if running >= 8, let (url, p) = await group.next() { running -= 1; if let p { prompts[url] = p } }
                    group.addTask {
                        let json = StandardNodes.embeddedGraph(await MediaIO.readMetadata(g.url))
                        return (g.url, json.flatMap { GenerationSearch.prompt(fromGraphJSON: $0, fields: fields) })
                    }
                    running += 1
                }
                for await (url, p) in group { if let p { prompts[url] = p } }
            }
            let matches = recent.map { GenerationMatch(generation: $0, prompt: prompts[$0.url]) }
            return GenerationSearch.filter(matches, query: query, kind: kind, since: since, limit: limit)
        }.value
    }
}
