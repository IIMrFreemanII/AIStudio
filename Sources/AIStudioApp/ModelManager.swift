import AIStudioLibrary
import AppKit
import Foundation
import MGDesign
import MLXDiffusionCore
import Observation
import Security
import SwiftUI
import NodesRemote

/// Installed models: catalog downloads in the models folder, plus folders the user added.
@MainActor @Observable
package final class ModelStore {
    enum Status: Equatable {
        case notInstalled
        case checking
        case downloading(ModelDownloader.Progress)
        case installed(URL)
        case failed(String)

        static func == (a: Status, b: Status) -> Bool {
            switch (a, b) {
            case (.notInstalled, .notInstalled), (.checking, .checking): return true
            case (.downloading(let x), .downloading(let y)): return x.done == y.done && x.file == y.file
            case (.installed(let x), .installed(let y)): return x == y
            case (.failed(let x), .failed(let y)): return x == y
            default: return false
            }
        }
    }

    /// A folder added by hand, with what it was recognized as.
    struct ManualFolder: Codable, Hashable, Identifiable {
        var path: String
        var className: String?
        var id: String { path }
        var url: URL { URL(fileURLWithPath: path) }
    }

    package var modelsDirectory: URL {
        didSet {
            AppDefaults.shared.set(modelsDirectory.path, forKey: "modelsDirectory")
            ModelPaths.directory = modelsDirectory
            refresh()
            library.reload()
        }
    }
    /// LoRAs (and models) added from links and files: `<models>/library.json`.
    package let library: LinkLibrary
    var manualFolders: [ManualFolder] {
        didSet { if let d = try? JSONEncoder().encode(manualFolders) { AppDefaults.shared.set(d, forKey: "modelFolders") } }
    }
    private(set) var status: [String: Status] = [:]
    /// File lists fetched for a pending download, keyed by catalog id.
    /// Files to fetch per part of an entry (aligned with `entry.parts`), once its file lists are known.
    private(set) var plans: [String: [[RemoteFile]]] = [:]
    @ObservationIgnored private var tasks: [String: Task<Void, Never>] = [:]

    package init() {
        let d = AppDefaults.shared
        let dir = d.string(forKey: "modelsDirectory").map { URL(fileURLWithPath: $0) } ?? ModelPaths.defaultDirectory
        ModelPaths.directory = dir
        library = LinkLibrary(models: { ModelPaths.directory })
        modelsDirectory = dir
        manualFolders = d.data(forKey: "modelFolders").flatMap { try? JSONDecoder().decode([ManualFolder].self, from: $0) } ?? []
        refresh()
    }

    func folder(for entry: CatalogEntry) -> URL { modelsDirectory.appendingPathComponent(entry.folder) }

    /// A folder counts as installed when it has weights and no unfinished `.part` files.
    package static func isComplete(_ url: URL) -> Bool {
        guard ModelRegistry.weightBytes(at: url) > 0,
              let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil) else { return false }
        for case let f as URL in e where f.pathExtension == "part" { return false }
        return true
    }

    /// Folders found outside the models directory (the app's current image model), checked by class name.
    @ObservationIgnored var knownFolders: [URL] = []

    /// Remembers a folder in use elsewhere so a matching catalog entry shows as installed.
    func adopt(_ path: String) {
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL
        if !knownFolders.contains(url) { knownFolders.append(url) }
        refresh()
    }

    func refresh() {
        let elsewhere = knownFolders + manualFolders.map(\.url)
        for entry in ModelCatalog.entries {
            if case .downloading? = status[entry.id] { continue }
            let url = folder(for: entry)
            if Self.isComplete(url) {
                status[entry.id] = .installed(url)
            } else if let cls = entry.className,
                      let found = elsewhere.first(where: { ModelRegistry.className(at: $0) == cls && Self.isComplete($0) }) {
                status[entry.id] = .installed(found)
            } else {
                status[entry.id] = .notInstalled
            }
        }
    }

    /// The installed folder for a kind (catalog download, or a matching manual folder), if any.
    func installed(_ kind: CatalogEntry.Kind) -> URL? {
        for entry in ModelCatalog.entries where entry.kind == kind && entry.supported {
            if case .installed(let url)? = status[entry.id] { return url }
        }
        return nil
    }

    /// The installed folder of one catalog entry.
    func installedURL(_ id: String) -> URL? {
        if case .installed(let u)? = status[id] { return u }
        return nil
    }

    /// The image models the Image panel can switch between.
    var imageChoices: (qwen: URL?, flux: URL?) { (installedURL("qwen-image-2.1-turbo"), installedURL("flux-1-dev")) }

    /// The video models the Video panel can switch between.
    var videoChoices: (ltx: URL?, wanT2V: URL?, wanI2V: URL?) {
        (installedURL("ltx-2.3"), installedURL("wan-2.2-t2v"), installedURL("wan-2.2-i2v"))
    }

    /// The video model a new Video graph starts with: the family last chosen in the Video panel, if installed.
    func preferredVideoPath() -> String? {
        let c = videoChoices
        if AppDefaults.shared.string(forKey: "videoFamily") == VideoFamily.wan.rawValue, let u = c.wanT2V ?? c.wanI2V {
            return u.path
        }
        return (c.ltx ?? c.wanT2V ?? c.wanI2V ?? installed(.video))?.path
    }

    // MARK: downloads

    /// Fetches the file list so the user sees the real size before agreeing to download.
    func prepare(_ entry: CatalogEntry) async {
        status[entry.id] = .checking
        do {
            var lists: [[RemoteFile]] = []
            for part in entry.parts {
                let source = HTTPByteSource(repo: part.repo, revision: part.revision, token: part.gated ? HFToken.read() : nil)
                lists.append(HFAPI.select(try await source.list(), include: part.include, exclude: part.exclude))
            }
            plans[entry.id] = lists
            status[entry.id] = .notInstalled
        } catch {
            status[entry.id] = .failed(String(describing: error))
        }
    }

    /// Unfinished `.part` files from an earlier, interrupted download.
    func hasPartialDownload(_ entry: CatalogEntry) -> Bool {
        guard let e = FileManager.default.enumerator(at: folder(for: entry), includingPropertiesForKeys: nil) else { return false }
        for case let f as URL in e where f.pathExtension == "part" { return true }
        return false
    }

    func remainingBytes(_ entry: CatalogEntry) -> Int64? {
        plans[entry.id].map { lists in
            zip(entry.parts, lists).reduce(Int64(0)) { sum, pl in
                sum + ModelDownloader.remainingBytes(pl.1, in: partFolder(entry, pl.0))
            }
        }
    }

    func partFolder(_ entry: CatalogEntry, _ part: CatalogPart) -> URL {
        part.subfolder.isEmpty ? folder(for: entry) : folder(for: entry).appendingPathComponent(part.subfolder)
    }

    func start(_ entry: CatalogEntry) {
        guard let lists = plans[entry.id], tasks[entry.id] == nil else { return }
        let dest = folder(for: entry)
        let total = lists.joined().reduce(Int64(0)) { $0 + $1.size }
        status[entry.id] = .downloading(.init(done: 0, total: total, file: ""))
        tasks[entry.id] = Task {
            var lastUpdate = Date.distantPast
            do {
                var before: Int64 = 0  // bytes of the parts already fetched, so progress spans the whole entry
                for (part, planned) in zip(entry.parts, lists) {
                    let source = HTTPByteSource(repo: part.repo, revision: part.revision,
                                                token: part.gated ? HFToken.read() : nil)
                    // A gated repo listed before access was granted hides its checksums; list it again now.
                    let files = part.gated
                        ? HFAPI.select(try await source.list(), include: part.include, exclude: part.exclude) : planned
                    let offset = before
                    try await ModelDownloader.download(files, to: partFolder(entry, part), from: source) { p in
                        // Progress arrives per chunk; publish a few times a second.
                        guard Date().timeIntervalSince(lastUpdate) > 0.2 || p.done == p.total else { return }
                        lastUpdate = Date()
                        let q = ModelDownloader.Progress(done: offset + p.done, total: total, file: p.file)
                        Task { @MainActor in if case .downloading? = self.status[entry.id] { self.status[entry.id] = .downloading(q) } }
                    }
                    before += files.reduce(0) { $0 + $1.size }
                }
                if let manifest = entry.manifest, ModelRegistry.className(at: dest) == nil,
                   let data = try? JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys]) {
                    try? data.write(to: dest.appendingPathComponent("aistudio.json"))
                }
                status[entry.id] = .installed(dest)
            } catch is CancellationError {
                status[entry.id] = .notInstalled
            } catch {
                status[entry.id] = .failed(String(describing: error))
            }
            tasks[entry.id] = nil
        }
    }

    /// Stops a download; the partial files stay so it resumes next time.
    func cancel(_ entry: CatalogEntry) {
        tasks[entry.id]?.cancel()
    }

    /// Moves the installed copy (wherever it is) to the Trash; the view confirms first.
    func moveToTrash(_ entry: CatalogEntry) {
        let url: URL = { if case .installed(let u)? = status[entry.id] { return u }; return folder(for: entry) }()
        try? FileManager.default.trashItem(at: url, resultingItemURL: nil)
        knownFolders.removeAll { $0 == url }
        plans[entry.id] = nil
        refresh()
    }

    // MARK: manual folders

    func addFolder(_ url: URL) {
        let folder = ManualFolder(path: url.standardizedFileURL.path, className: ModelRegistry.className(at: url))
        manualFolders.removeAll { $0.path == folder.path }
        manualFolders.append(folder)
        refresh()
    }

    func removeFolder(_ folder: ManualFolder) { manualFolders.removeAll { $0 == folder } }
}
