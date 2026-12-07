import Foundation

/// The welcome page's recents: workflows (saved files and the output folders of workflows that ran) and the newest
/// picture in a folder (a chat's or a movie's files), worked out from the file system.
public enum RecentWork {
    /// One output file (Assets › Output): `folder` is the workflow's output subfolder (nil: the output folder itself).
    public struct Output: Sendable, Equatable {
        public var url: URL
        public var date: Date
        public var folder: String?
        public var isImage: Bool

        public init(url: URL, date: Date, folder: String?, isImage: Bool) {
            self.url = url
            self.date = date
            self.folder = folder
            self.isImage = isImage
        }
    }

    /// A workflow used lately: a saved file, or only the outputs of a run (its graph is in each output's metadata).
    public struct Workflow: Sendable, Equatable, Identifiable {
        public var name: String
        public var date: Date
        /// The saved workflow file, when there is one with this name.
        public var file: URL?
        /// The newest output of a workflow that ran (opens its graph when there's no file).
        public var output: URL?
        /// The newest picture it made.
        public var picture: URL?
        public var id: String { name }
    }

    /// Saved workflows and output folders as one list, newest first; an output folder named like a saved workflow
    /// is the same workflow (it lends its date and picture).
    public static func workflows(saved: [WorkflowEntry], outputs: [Output], limit: Int = 4) -> [Workflow] {
        var byName: [String: Workflow] = [:]
        for e in saved {
            let w = byName[e.name]
            if w == nil || e.modified > w!.date {
                byName[e.name] = Workflow(name: e.name, date: e.modified, file: e.url)
            }
        }
        for o in outputs.sorted(by: { $0.date > $1.date }) {
            guard let name = o.folder, !name.isEmpty else { continue }
            var w = byName[name] ?? Workflow(name: name, date: o.date)
            if w.output == nil { w.output = o.url }
            if w.picture == nil, o.isImage { w.picture = o.url }
            if o.date > w.date { w.date = o.date }
            byName[name] = w
        }
        return Array(byName.values.sorted { $0.date != $1.date ? $0.date > $1.date : $0.name < $1.name }.prefix(limit))
    }

    /// A picture or video made anywhere in the app, for the welcome page's recent generations.
    public struct Generation: Sendable, Equatable, Identifiable {
        /// Where it was made.
        public enum Source: Sendable, Equatable, Hashable {
            /// A workflow run: its output subfolder's name (nil: the output folder itself).
            case workflow(String?)
            case chat(UUID)
            case movie(UUID)
            /// A 3D object's version.
            case object3d(UUID)
        }

        public var url: URL
        public var date: Date
        public var isVideo: Bool
        /// A still that stands for a video, when one was saved.
        public var poster: URL?
        /// What the viewer calls it ("Fox · Shot 3").
        public var title: String
        public var source: Source
        public var id: URL { url }

        /// A GLB or USDZ model (drawn with the 3D viewer's picture, not as an image).
        public var isModel3D: Bool { ["glb", "usdz"].contains(url.pathExtension.lowercased()) }

        public init(url: URL, date: Date, isVideo: Bool, poster: URL? = nil, title: String, source: Source) {
            self.url = url
            self.date = date
            self.isVideo = isVideo
            self.poster = poster
            self.title = title
            self.source = source
        }
    }

    /// The newest `limit` generations, one per file, leaving out files that are gone.
    public static func generations(_ items: [Generation], limit: Int = 40,
                                   exists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }) -> [Generation] {
        var seen = Set<String>()
        var out: [Generation] = []
        for g in items.sorted(by: { $0.date > $1.date }) {
            guard seen.insert(g.url.standardizedFileURL.path).inserted, exists(g.url) else { continue }
            out.append(g)
            if out.count == limit { break }
        }
        return out
    }

    static let pictureExtensions: Set<String> = ["png", "jpg", "jpeg", "webp", "heic"]

    /// The newest picture in `folders` (searched in order, two levels down); nil when they have none.
    public static func newestPicture(in folders: [URL]) -> URL? {
        for folder in folders {
            if let url = newestPicture(in: folder, depth: 2) { return url }
        }
        return nil
    }

    private static func newestPicture(in folder: URL, depth: Int) -> URL? {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isDirectoryKey]
        guard let items = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])
        else { return nil }
        var best: (URL, Date)?
        for url in items {
            let values = try? url.resourceValues(forKeys: Set(keys))
            if values?.isDirectory == true {
                guard depth > 0, let inner = newestPicture(in: url, depth: depth - 1) else { continue }
                let d = (try? inner.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                if best == nil || d > best!.1 { best = (inner, d) }
            } else if pictureExtensions.contains(url.pathExtension.lowercased()) {
                let d = values?.contentModificationDate ?? .distantPast
                if best == nil || d > best!.1 { best = (url, d) }
            }
        }
        return best?.0
    }
}

// MARK: - searching generations

public enum GenerationKind: String, Sendable, CaseIterable { case image, video, model3d }

extension RecentWork.Generation {
    public var kind: GenerationKind { isModel3D ? .model3d : (isVideo ? .video : .image) }
}

/// A generation and the prompt it was made from, when that is known.
public struct GenerationMatch: Sendable, Equatable {
    public var generation: RecentWork.Generation
    public var prompt: String?

    public init(generation: RecentWork.Generation, prompt: String? = nil) {
        self.generation = generation
        self.prompt = prompt
    }
}

public enum GenerationSearch {
    /// Newest first. `query`: every word (case- and diacritic-insensitive) must appear in the title, the prompt or
    /// the file name; nil/empty matches all. `kind` nil = any. `since`: only items at or after this date.
    public static func filter(_ items: [GenerationMatch], query: String?, kind: GenerationKind?, since: Date?, limit: Int) -> [GenerationMatch] {
        let words = (query ?? "").split(whereSeparator: { $0.isWhitespace }).map { fold(String($0)) }.filter { !$0.isEmpty }
        var out: [GenerationMatch] = []
        for m in items.sorted(by: { $0.generation.date > $1.generation.date }) {
            if let kind, m.generation.kind != kind { continue }
            if let since, m.generation.date < since { continue }
            if !words.isEmpty {
                let hay = fold([m.generation.title, m.prompt ?? "", m.generation.url.lastPathComponent].joined(separator: "\n"))
                if !words.allSatisfy({ hay.contains($0) }) { continue }
            }
            out.append(m)
            if out.count >= limit { break }
        }
        return out
    }

    private static func fold(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    /// Where a node type keeps its prompt when no `fields` are given: the input named "prompt" or "tags".
    static let defaultKeys: Set<String> = ["prompt", "tags"]

    /// The prompt text of a workflow graph's JSON (as embedded in output metadata): the literal strings in the
    /// prompt inputs of its nodes (`fields` maps a node type to its prompt input, as `AppModel.promptFields`; without
    /// it any node's "prompt" or "tags" input counts), joined with " | "; nil when there are none or the JSON is bad.
    public static func prompt(fromGraphJSON json: String, fields: [String: String]? = nil) -> String? {
        guard let data = json.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let nodes = root["nodes"] as? [[String: Any]] else { return nil }
        var texts: [String] = []
        for n in nodes {
            guard let inputs = n["inputs"] as? [String: Any] else { continue }
            let keys: Set<String>
            if let fields { guard let f = (n["type"] as? String).flatMap({ fields[$0] }) else { continue }; keys = [f] }
            else { keys = defaultKeys }
            for key in keys.sorted() {
                if let s = inputs[key] as? String {
                    let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !t.isEmpty { texts.append(t) }
                }
            }
        }
        return texts.isEmpty ? nil : texts.joined(separator: " | ")
    }
}
