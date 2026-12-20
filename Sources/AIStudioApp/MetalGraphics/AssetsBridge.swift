import AIStudioLibrary
import AppKit
import Foundation
import ImageIO
import MetalGraphicsLib
import MGSurfaces
import MLXDiffusionCore
import NodesRemote
import Observation
import UniformTypeIdentifiers
import Viewer3D

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// Keeps the sidebar's Assets panel (`AssetsModel` and both tabs' files) in step with `AppModel`'s input assets and
/// history, on main, filters them by the panel's searches, loads each thumbnail once as its cell comes into view, and
/// does what the panel asks (the pattern `ServersBridge` follows). The tab, favorites and grid settings live in
/// `AppDefaults`, as the SwiftUI panel kept them.
@MainActor
package final class AssetsBridge {
    /// The bridge of the window's model, made when the window hands its model over.
    package static var current: AssetsBridge?

    private weak var model: AppModel?
    private let store: AssetsStore
    private var assets: AssetsModel { self.store.model }
    private var mirrorPending = false
    /// Set while the bridge writes the model, so those writes are not taken for the tree's.
    private var mirroring = false
    private var watcher: ModelWatcher?
    /// What was last mirrored: the filters run over it.
    private var inputFiles: [AssetItem] = []
    private var results: [HistoryItem] = []
    /// Thumbnails by path, read once; and those being read.
    private var thumbnails: [String: NSImage] = [:]
    private var peaks: [String: [Float]] = [:]
    private var loading = Set<String>()
    /// Every file's item, by path: made once, kept while the file is listed.
    private var cells: [String: AssetCell] = [:]
    /// The input file the rename sheet renames.
    private var renaming: URL?

    package init(model: AppModel, store: AssetsStore = .shared) {
        self.model = model
        self.store = store
        let d = AppDefaults.shared
        let m = store.model
        m.tab = d.string(forKey: "assetsTab") == "output" ? "output" : "input"
        m.favoritesOnly = d.bool(forKey: "historyFavoritesOnly")
        m.gridLayout = d.bool(forKey: "historyGrid")
        store.setActions(perform: { [weak self] action in _ = self?.perform(action) })
        let watcher = ModelWatcher { [weak self] in self?.treeChanged() }
        store.model.__observers(named: "*").add(watcher, token: 0)
        self.watcher = watcher
        self.mirror()
    }

    /// The panel came on screen: the input folder is read again, as the SwiftUI panel did.
    package func appeared() {
        self.model?.reloadAssets()
    }

    // MARK: Into the model

    private struct Snapshot {
        var assets: [AssetItem]
        var history: [HistoryItem]
        var displayed: URL?
        var compared: URL?
        var hasImage: Bool
        var canReference: Bool
        var canFirstFrame: Bool
    }

    /// What the panel shows, again on the next change to any of it.
    package func mirror() {
        guard let model else { return }
        let s = withObservationTracking {
            Snapshot(assets: model.assets, history: model.history, displayed: model.displayedURL,
                     compared: model.compareURL, hasImage: model.displayedImage != nil,
                     canReference: model.canAdd(.reference), canFirstFrame: model.canAdd(.firstFrame))
        } onChange: { [weak self] in
            Task { @MainActor in self?.scheduleMirror() }
        }
        self.write { self.apply(s, model) }
    }

    /// A run reports each step: one mirror per main-queue turn.
    private func scheduleMirror() {
        guard !self.mirrorPending else { return }
        self.mirrorPending = true
        DispatchQueue.main.async {
            self.mirrorPending = false
            self.mirror()
        }
    }

    private static let age: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.dateTimeStyle = .named
        return f
    }()

    private func apply(_ s: Snapshot, _ model: AppModel) {
        self.inputFiles = s.assets
        self.results = s.history
        let listed = Set(s.assets.map(\.url.path)).union(s.history.map(\.url.path))
        self.cells = self.cells.filter { listed.contains($0.key) }
        put(self.assets, \.inputFolder, model.library.input.path)
        put(self.assets, \.inputEmpty, s.assets.isEmpty)
        put(self.assets, \.outputEmpty, s.history.isEmpty)
        let names = Set(s.history.compactMap(\.workflow)).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        self.store.setWorkflows(names)
        if !self.assets.workflow.isEmpty, !names.contains(self.assets.workflow) { self.assets.workflow = "" }

        for a in s.assets {
            let item = self.cell(a.url)
            put(item, \.kind, a.kind.rawValue)
            put(item, \.title, a.relativePath)
            put(item, \.selected, s.displayed == a.url)
            put(item, \.compared, false)
            put(item, \.loadTitle, "Add to Workflow as " + a.kind.loadNodeType.replacingOccurrences(of: "Load", with: "Load "))
            put(item, \.canReference, a.kind == .image && s.canReference)
            put(item, \.canFirstFrame, a.kind == .image && s.canFirstFrame)
        }
        let now = Date()
        for h in s.history {
            let item = self.cell(h.url)
            put(item, \.kind, h.kind.rawValue)
            put(item, \.title, h.prompt.flatMap { $0.isEmpty ? nil : $0 } ?? h.url.deletingPathExtension().lastPathComponent)
            put(item, \.detail, [h.workflow, Self.age.localizedString(for: h.date, relativeTo: now)]
                .compactMap { $0 }.joined(separator: " · "))
            put(item, \.favorite, h.isFavorite)
            put(item, \.selected, s.displayed == h.url)
            put(item, \.compared, s.compared == h.url)
            put(item, \.canCompare, s.hasImage && s.displayed != h.url)
        }
        self.filter()
    }

    /// The item for a file: the store's, with what was read for it already.
    private func cell(_ url: URL) -> AssetCell {
        let id = url.path
        let item = self.cells[id] ?? AssetCell(id: id)
        self.cells[id] = item
        if let image = self.thumbnails[id], item.thumbnail !== image {
            item.thumbnail = image
            put(item, \.hasThumbnail, true)
        }
        if let peaks = self.peaks[id] { put(item, \.peaks, peaks) }
        return item
    }

    /// Both tabs' files as the searches and filters leave them.
    private func filter() {
        let m = self.assets
        let q = m.inputQuery.trimmingCharacters(in: .whitespaces).lowercased()
        let inputAll = self.inputFiles.map { self.cell($0.url) }
        let inputShown = self.inputFiles.filter {
            (m.inputFilter == "all" || $0.kind.rawValue == m.inputFilter) && (q.isEmpty || $0.relativePath.lowercased().contains(q))
        }
        self.store.setCells(.input, all: inputAll, shown: inputShown.map(\.url.path))

        let p = m.outputQuery.trimmingCharacters(in: .whitespaces).lowercased()
        let outputAll = self.results.map { self.cell($0.url) }
        let outputShown = self.results.filter { h in
            (!m.favoritesOnly || h.isFavorite) && (m.workflow.isEmpty || h.workflow == m.workflow)
                && (p.isEmpty || (h.prompt ?? "").lowercased().contains(p) || h.url.lastPathComponent.lowercased().contains(p)
                    || (h.workflow ?? "").lowercased().contains(p))
        }
        self.store.setCells(.output, all: outputAll, shown: outputShown.map(\.url.path))
        put(m, \.outputNoMatch, !self.results.isEmpty && outputShown.isEmpty)
    }

    private func write(_ body: () -> Void) {
        self.mirroring = true
        body()
        self.mirroring = false
    }

    /// The tree wrote: a tab, a search, a filter, or the rename sheet closed itself.
    private func treeChanged() {
        guard !self.mirroring else { return }
        self.write {
            let m = self.assets
            let d = AppDefaults.shared
            if d.string(forKey: "assetsTab") != m.tab { d.set(m.tab, forKey: "assetsTab") }
            if d.bool(forKey: "historyFavoritesOnly") != m.favoritesOnly { d.set(m.favoritesOnly, forKey: "historyFavoritesOnly") }
            if d.bool(forKey: "historyGrid") != m.gridLayout { d.set(m.gridLayout, forKey: "historyGrid") }
            if !m.renameShown { self.renaming = nil }
            self.filter()
        }
    }

    /// Sets the tab, a search or a filter as the panel's controls do, and filters at once (automation's path).
    package func set(_ body: (AssetsModel) -> Void) {
        body(self.assets)
        self.treeChanged()
    }

    // MARK: Thumbnails

    /// A cell came into view: its thumbnail, read off the main thread once.
    private func loadThumbnail(_ id: String) {
        guard self.thumbnails[id] == nil, self.peaks[id] == nil, !self.loading.contains(id),
              let kind = self.cells[id]?.kind else { return }
        self.loading.insert(id)
        let url = URL(fileURLWithPath: id)
        Task { @MainActor [weak self] in
            var image: CGImage?
            var peaks: [Float]?
            switch kind {
            case "video": image = await MediaIO.posterFrame(url, maxSize: 240)
            case "audio": peaks = await MediaIO.waveform(url, buckets: 24)
            case "model3d": image = await Model3DPoster.image(for: url)
            default:
                image = await Task.detached(priority: .utility) { () -> CGImage? in
                    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
                    return CGImageSourceCreateThumbnailAtIndex(src, 0, [
                        kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 240,
                    ] as CFDictionary)
                }.value
            }
            guard let self else { return }
            self.loading.remove(id)
            if let image {
                let ns = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
                self.thumbnails[id] = ns
                if let item = self.cells[id] {
                    item.thumbnail = ns
                    item.hasThumbnail = true
                }
            }
            if let peaks {
                self.peaks[id] = peaks
                self.cells[id]?.peaks = peaks
            }
        }
    }

    // MARK: Out of the model: what the panel asks

    private func asset(_ id: String) -> AssetItem? { self.inputFiles.first { $0.url.path == id } }
    private func result(_ id: String) -> HistoryItem? { self.results.first { $0.url.path == id } }

    /// Does what a button, a click, a drop or a menu asked. False when it can't now (an unknown file, a rename with
    /// no name, a reference image the workflow doesn't take).
    @discardableResult package func perform(_ action: AssetsAction) -> Bool {
        guard let model else { return false }
        switch action {
        case .importFiles:
            guard !ServerConnection.isAutomatedRun else { return false }
            let panel = NSOpenPanel()
            panel.allowsMultipleSelection = true
            panel.allowedContentTypes = [.image, .movie, .audio] + [UTType(filenameExtension: "glb")].compactMap { $0 }
            panel.message = "Choose images, videos, sounds or 3D models to copy into the input folder."
            if panel.runModal() == .OK { _ = model.importAssets(panel.urls) }
        case .importURLs(let urls):
            guard !urls.isEmpty else { return false }
            _ = model.importAssets(urls)
        case .openInputFolder:
            if !ServerConnection.isAutomatedRun { NSWorkspace.shared.open(model.library.input) }
        case .refreshInput:
            model.reloadAssets()
        case .openOutputFolder:
            let url = URL(fileURLWithPath: (model.outputDirectory as NSString).expandingTildeInPath)
            if !ServerConnection.isAutomatedRun { NSWorkspace.shared.open(url) }
        case .refreshOutput:
            model.reloadHistory()
        case .showInput(let id, let viewer):
            guard let a = self.asset(id) else { return false }
            model.showFile(a.url, kind: a.kind)
            if viewer { model.openViewer() }
        case .addToWorkflow(let id):
            guard let a = self.asset(id) else { return false }
            model.assetAddRequest = a.url
        case .useAsReference(let id):
            guard let a = self.asset(id), a.kind == .image, model.canAdd(.reference) else { return false }
            model.setReferenceImage(a.url, undoManager: model.activeUndoManager)
        case .useAsFirstFrame(let id):
            guard let a = self.asset(id), a.kind == .image, model.canAdd(.firstFrame) else { return false }
            model.setFirstFrame(a.url, undoManager: model.activeUndoManager)
        case .rename(let id):
            guard let a = self.asset(id) else { return false }
            let name = a.url.deletingPathExtension().lastPathComponent
            self.renaming = a.url
            self.write {
                self.assets.renameTitle = "Rename “\(name)”"
                self.assets.renameDraft = name
                self.assets.renameShown = true
            }
        case .confirmRename:
            let name = self.assets.renameDraft.trimmingCharacters(in: .whitespaces)
            guard let url = self.renaming, !name.isEmpty else { return false }
            model.renameAsset(url, to: name)
            self.renaming = nil
            self.write { self.assets.renameShown = false }
        case .revealInput(let id):
            guard let a = self.asset(id) else { return false }
            if !ServerConnection.isAutomatedRun { NSWorkspace.shared.activateFileViewerSelecting([a.url]) }
        case .trashInput(let id):
            guard let a = self.asset(id) else { return false }
            model.trashAsset(a.url)
        case .showOutput(let id, let viewer, let compare):
            guard let h = self.result(id) else { return false }
            if compare {
                guard model.displayedImage != nil, model.displayedURL != h.url else { return false }
                model.compare(with: h.url)
            } else {
                model.endCompare()
                model.show(h)
                if viewer { model.openViewer() }
            }
        case .restoreGraph(let id):
            guard let h = self.result(id) else { return false }
            model.open(h.url)
        case .copyToInput(let id):
            guard let h = self.result(id) else { return false }
            _ = model.importAssets([h.url])
        case .toggleFavorite(let id):
            guard let h = self.result(id) else { return false }
            model.toggleFavorite(h)
        case .revealOutput(let id):
            guard let h = self.result(id) else { return false }
            if !ServerConnection.isAutomatedRun { NSWorkspace.shared.activateFileViewerSelecting([h.url]) }
        case .trashOutput(let id):
            guard let h = self.result(id) else { return false }
            model.trash(h)
        case .setWorkflow(let name):
            guard name.isEmpty || self.store.workflowNames.contains(name) else { return false }
            self.set { $0.workflow = name }
        case .thumbnail(let id):
            self.loadThumbnail(id)
        }
        return true
    }
}
