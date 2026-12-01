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
