import AppKit
import Foundation
import ImageIO
import MetalGraphicsLib
import MGSurfaces
import UniformTypeIdentifiers

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// A folder the in-app picker opens on: the workflow library, Assets › Input or Output.
package struct FilePickerRoot {
    package let title: String
    package let url: URL

    package init(title: String, url: URL) {
        self.title = title
        self.url = url
    }
}

package enum FilePickerMode {
    case open(types: [UTType], multiple: Bool)
    case save(name: String, type: UTType)

    package var isSave: Bool { if case .save = self { return true } else { return false } }
}

/// The in-app file picker's bridge (docs/metalgraphics-migration-plan.md, phase 5.11): one picker at a time, for
/// File ▸ Open…, Save As… and the asset pickers (`AppModel.chooseFile`), drawn by the main window's tree
/// (MGSurfaces' `FilePickerPanel`). Folders are listed off main and handed to the tree as plain values; the types are
/// matched here (UTType). What the panel's buttons ask comes back through `FilePickerStore.request`.
@MainActor
package final class FilePickerBridge {
    package static let shared = FilePickerBridge()

    struct Request {
        var title: String
        var message: String
        var roots: [FilePickerRoot]
        var mode: FilePickerMode
        var finder: () -> [URL]?
        var onChoose: ([URL]) -> Void
    }

    /// A folder or file found by a listing.
    struct Listed: Sendable {
        var url: URL
        var isFolder: Bool
        var modified: Date
    }

    private let store: FilePickerStore
    private var model: FilePickerModel { self.store.model }
    private var request: Request?
    private var rootIndex = 0
    private var path: [String] = []
    private var listed: [Listed] = []
    private var selection: Set<String> = []
    private var generation = 0
    private var listedGeneration = 0
    private var pendingReplace: URL?
    private var thumbing: Set<String> = []
    private var writing = false
    private var watcher: ModelWatcher?

    package init(store: FilePickerStore = .shared) {
        self.store = store
        store.setActions(perform: { action in FilePickerBridge.shared.perform(action) })
        let watcher = ModelWatcher { [weak self] in self?.treeChanged() }
        store.model.__observers(named: "*").add(watcher, token: 0)
        self.watcher = watcher
    }

    // MARK: Presenting

    /// The picker is up.
    package var isShown: Bool { self.request != nil }

    /// Opens the picker on `roots` (the first, or the one `startIn` is inside); `finder` is the system's panel for
    /// anywhere else (its URLs, or nil when cancelled); `onChoose` gets what was chosen. One picker at a time: a
    /// second asked while one is up is dropped, as the SwiftUI presenter's was.
    package func present(title: String, message: String?, roots: [FilePickerRoot], mode: FilePickerMode,
                         startIn: URL?, finder: @escaping () -> [URL]?, onChoose: @escaping ([URL]) -> Void) {
        guard self.request == nil, !roots.isEmpty else { return }
        self.request = Request(title: title, message: message ?? "", roots: roots, mode: mode, finder: finder, onChoose: onChoose)
        self.rootIndex = 0
        self.path = []
        if let start = startIn?.standardizedFileURL.path {
            for (i, r) in roots.enumerated() {
                let base = r.url.standardizedFileURL.path
                guard start == base || start.hasPrefix(base + "/") else { continue }
                self.rootIndex = i
                self.path = start.dropFirst(base.count).split(separator: "/").map(String.init)
                break
            }
        }
        self.selection = []
        self.listed = []
        self.pendingReplace = nil
        self.store.setEntries([])
        self.write {
            put(self.model, \.title, title)
            put(self.model, \.message, message ?? "")
            put(self.model, \.save, mode.isSave)
            put(self.model, \.rootTitles, roots.map(\.title))
            put(self.model, \.root, String(self.rootIndex))
            if case .save(let name, _) = mode { put(self.model, \.name, name) } else { put(self.model, \.name, "") }
            put(self.model, \.newFolderShown, false)
            put(self.model, \.newFolderName, "")
            put(self.model, \.replaceShown, false)
            put(self.model, \.empty, true)
            put(self.model, \.imagesOnly, false)
        }
        self.updateCrumbs()
        self.updateCommit()
        self.list()
        self.write { self.model.shown = true }
    }

    private var types: [UTType] {
        switch self.request?.mode {
        case .open(let t, _): t
        case .save(_, let t): [t]
        case nil: []
        }
    }

    private var multiple: Bool { if case .open(_, true) = self.request?.mode { return true } else { return false } }

    private var root: FilePickerRoot? {
        guard let roots = self.request?.roots, !roots.isEmpty else { return nil }
        return roots[min(self.rootIndex, roots.count - 1)]
    }

    private var folder: URL? {
        self.root.map { r in self.path.reduce(r.url) { $0.appendingPathComponent($1, isDirectory: true) } }
    }

    // MARK: Listing

    /// Lists the folder off main; the newest listing wins.
    private func list() {
        guard let folder = self.folder else { return }
        self.generation += 1
        let gen = self.generation
        let types = self.types
        DispatchQueue.global(qos: .userInitiated).async {
            let found = Self.listing(folder, types: types)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let bridge = FilePickerBridge.shared
                    guard bridge.generation == gen, bridge.request != nil else { return }
                    bridge.apply(found, generation: gen)
                }
            }
        }
    }

    /// A folder's subfolders, then its files of `types`, by name.
    nonisolated static func listing(_ dir: URL, types: [UTType]) -> [Listed] {
        let keys: [URLResourceKey] = [.isDirectoryKey, .contentModificationDateKey, .isPackageKey]
        let urls = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys,
                                                                 options: [.skipsHiddenFiles])) ?? []
        var out: [Listed] = []
        for u in urls {
            let v = try? u.resourceValues(forKeys: Set(keys))
            let folder = v?.isDirectory == true && v?.isPackage != true
            if !folder, !matches(u, types) { continue }
            out.append(Listed(url: u, isFolder: folder, modified: v?.contentModificationDate ?? .distantPast))
        }
        return out.sorted { a, b in
            a.isFolder != b.isFolder ? a.isFolder : a.url.lastPathComponent.localizedStandardCompare(b.url.lastPathComponent) == .orderedAscending
        }
    }

    nonisolated static func matches(_ url: URL, _ types: [UTType]) -> Bool {
        guard !types.isEmpty else { return true }
        guard let t = UTType(filenameExtension: url.pathExtension) else { return false }
        return types.contains { t.conforms(to: $0) }
    }

    private static let dateFormat: DateFormatter = {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("dMMMHHmm")
        return f
    }()

    private func apply(_ found: [Listed], generation: Int) {
        self.listed = found
        self.listedGeneration = generation
        let ids = Set(found.map(\.url.path))
        self.selection = self.selection.filter { ids.contains($0) }
        let types = self.types
        let images = !types.isEmpty && types.allSatisfy { $0.conforms(to: .image) } && found.contains { !$0.isFolder }
        let entries = found.map { l -> FilePickerEntry in
            let id = l.url.path
            let e = self.store.item(id) ?? FilePickerEntry(id: id)
            put(e, \.name, l.isFolder || images ? l.url.lastPathComponent : l.url.deletingPathExtension().lastPathComponent)
            put(e, \.isFolder, l.isFolder)
            put(e, \.symbol, l.isFolder ? "folder" : Self.symbol(l.url))
            put(e, \.detail, l.isFolder ? "" : Self.dateFormat.string(from: l.modified))
            put(e, \.selected, self.selection.contains(id))
            return e
        }
        self.write {
            put(self.model, \.imagesOnly, images)
            put(self.model, \.empty, found.isEmpty)
        }
        self.store.setEntries(entries)
        self.updateCommit()
    }

    private static func symbol(_ url: URL) -> String {
        guard let t = UTType(filenameExtension: url.pathExtension) else { return "doc" }
        if t.conforms(to: .image) { return "photo" }
        if t.conforms(to: .movie) { return "film" }
        if t.conforms(to: .audio) { return "waveform" }
        return "doc"
    }

    private func updateCrumbs() {
        guard let root = self.root else { return }
        self.store.setCrumbs([FilePickerCrumb(depth: 0, title: root.title)]
            + self.path.enumerated().map { FilePickerCrumb(depth: $0.offset + 1, title: $0.element) })
    }

    private func updateSelection() {
        for e in self.store.entries { put(e, \.selected, self.selection.contains(e.id)) }
        self.updateCommit()
    }

    private func updateCommit() {
        let can = self.model.save ? !self.model.name.trimmingCharacters(in: .whitespaces).isEmpty : !self.selection.isEmpty
        self.write { put(self.model, \.canCommit, can) }
    }

    private func go(to path: [String]) {
        self.path = path
        self.selection = []
        self.updateCrumbs()
        self.updateCommit()
        self.list()
    }

    // MARK: What the tree asks

    package func perform(_ action: FilePickerAction) {
        guard let request = self.request else { return }
        switch action {
        case .crumb(let depth):
            self.go(to: Array(self.path.prefix(max(0, depth))))
        case .select(let id, let toggle):
            guard let entry = self.listed.first(where: { $0.url.path == id }) else { return }
            if self.multiple, toggle {
                if self.selection.contains(id) { self.selection.remove(id) } else { self.selection.insert(id) }
            } else {
                self.selection = [id]
            }
            if request.mode.isSave, !entry.isFolder {
                self.write { put(self.model, \.name, entry.url.deletingPathExtension().lastPathComponent) }
            }
            self.updateSelection()
        case .open(let id):
            guard let entry = self.listed.first(where: { $0.url.path == id }) else { return }
            if entry.isFolder { self.go(to: self.path + [entry.url.lastPathComponent]); return }
            self.selection = [id]
            self.updateSelection()
            self.commit()
        case .commit:
            self.commit()
        case .cancel:
            self.close()
        case .replace:
            guard let url = self.pendingReplace else { return }
            self.choose([url])
        case .browse:
            self.close()
            // Once the sheet has gone: the system's panel runs modally.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                if let urls = request.finder(), !urls.isEmpty { request.onChoose(urls) }
            }
        case .newFolder:
            self.write {
                put(self.model, \.newFolderName, "")
                put(self.model, \.newFolderShown, true)
            }
        case .createFolder:
            self.createFolder()
        case .cancelNewFolder:
            self.write { put(self.model, \.newFolderShown, false) }
        case .thumbnail(let id):
            self.thumbnail(id)
        }
    }

    /// Open (files, or into the one folder chosen) or Save (asking first over a file that is there).
    private func commit() {
        guard let request = self.request, let folder = self.folder else { return }
        switch request.mode {
        case .open:
            let picked = self.listed.filter { self.selection.contains($0.url.path) }
            if picked.count == 1, picked[0].isFolder { self.go(to: self.path + [picked[0].url.lastPathComponent]); return }
            let files = picked.filter { !$0.isFolder }.map(\.url)
            guard !files.isEmpty else { return }
            self.choose(files)
        case .save(_, let type):
            var n = self.model.name.trimmingCharacters(in: .whitespaces)
            guard !n.isEmpty, !n.contains("/") else { return }
            if let ext = type.preferredFilenameExtension, (n as NSString).pathExtension.lowercased() != ext { n += ".\(ext)" }
            let url = folder.appendingPathComponent(n)
            if FileManager.default.fileExists(atPath: url.path) {
                self.pendingReplace = url
                self.write {
                    put(self.model, \.replaceTitle, "“\(n)” already exists. Replace it?")
                    put(self.model, \.replaceMessage, "A file with that name is already in “\(self.path.last ?? self.root?.title ?? "")”.")
                    self.model.replaceShown = true
                }
                return
            }
            self.choose([url])
        }
    }

    private func createFolder() {
        guard let folder = self.folder else { return }
        let n = self.model.newFolderName.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty, !n.contains("/") else { return }
        try? FileManager.default.createDirectory(at: folder.appendingPathComponent(n, isDirectory: true),
                                                 withIntermediateDirectories: true)
        self.write { put(self.model, \.newFolderShown, false) }
        self.go(to: self.path + [n])
    }

    private func choose(_ urls: [URL]) {
        guard let request = self.request else { return }
        self.close()
        request.onChoose(urls)
    }

    /// Takes the sheet down and forgets the request.
    private func close() {
        self.request = nil
        self.pendingReplace = nil
        self.generation += 1
        self.write {
            put(self.model, \.replaceShown, false)
            self.model.shown = false
        }
    }

    /// A picture's thumbnail, made off main, once.
    private func thumbnail(_ id: String) {
        guard !self.thumbing.contains(id), let entry = self.store.item(id), !entry.hasThumbnail else { return }
        self.thumbing.insert(id)
        let url = URL(fileURLWithPath: id)
        DispatchQueue.global(qos: .utility).async {
            let cg: CGImage? = {
                guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
                return CGImageSourceCreateThumbnailAtIndex(src, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceThumbnailMaxPixelSize: 192,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                ] as CFDictionary)
            }()
            nonisolated(unsafe) let image = cg
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let bridge = FilePickerBridge.shared
                    bridge.thumbing.remove(id)
                    guard let image, let entry = bridge.store.item(id) else { return }
                    entry.thumbnail = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
                    entry.hasThumbnail = true
                }
            }
        }
    }

    // MARK: The tree's writes

    /// The location picked, a name typed, or the sheet closed itself (Escape).
    private func treeChanged() {
        guard !self.writing, self.request != nil else { return }
        if !self.model.shown {
            self.close()
            return
        }
        if let i = Int(self.model.root), i != self.rootIndex, let roots = self.request?.roots, roots.indices.contains(i) {
            self.rootIndex = i
            self.go(to: [])
            return
        }
        self.updateCommit()
    }

    /// Automation wrote the panel's fields, as its controls do: read them as the tree's writes are.
    package func fieldsChanged() { self.treeChanged() }

    private func write(_ body: () -> Void) {
        self.writing = true
        body()
        self.writing = false
    }

    // MARK: Automation

    /// Open or Save, as its button asks (through the store), for code that can't import MGSurfaces.
    package func pressCommit() { self.store.request(.commit) }

    /// The listing is in: the newest one asked for has come back.
    package var settled: Bool { self.request == nil || self.listedGeneration == self.generation }

    package var state: (folder: URL?, crumbs: [String], selection: [String], multiple: Bool, types: [String],
                        entries: [(name: String, path: String, folder: Bool, selected: Bool)]) {
        (self.folder, [self.root?.title ?? ""] + self.path, self.selection.sorted(), self.multiple,
         self.types.map(\.identifier),
         self.listed.map { ($0.url.lastPathComponent, $0.url.path, $0.isFolder, self.selection.contains($0.url.path)) })
    }
}

extension AppModel {
    /// The in-app file picker over the main window (`FilePickerBridge`): File ▸ Open…, Save As…, the asset pickers.
    package func chooseFile(title: String, message: String? = nil, roots: [FilePickerRoot], mode: FilePickerMode,
                            startIn: URL? = nil, finder: @escaping () -> [URL]?, onChoose: @escaping ([URL]) -> Void) {
        FilePickerBridge.shared.present(title: title, message: message, roots: roots, mode: mode, startIn: startIn,
                                        finder: finder, onChoose: onChoose)
    }
}
