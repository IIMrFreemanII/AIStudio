import AIStudioLibrary
import AppKit
import Foundation
import MetalGraphicsLib
import MGSurfaces
import MLXDiffusionCore
import NodesRemote
import NodesStandard
import Observation

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// Keeps the Models window's `ModelsModel` and lists in step with `ModelStore`, its link library and the GPU servers,
/// on main, and does what the window's buttons ask (the migration plan's state bridge, §1; the pattern
/// `SettingsBridge` set). The truth stays where it was. Observable for one thing: `addRequest`, which
/// `LibraryAddBridge` watches to present the Add sheet in the Models window's tree.
@MainActor @Observable
package final class ModelsBridge {
    /// The app model's bridge, made by `Bridges.install` at launch.
    package static var current: ModelsBridge?

    /// The Add from Link or Add File sheet to show (`LibraryAddPanel`, shared with the main window's LoRA picker).
    var addRequest: LibraryAddRequest?

    @ObservationIgnored private weak var model: AppModel?
    @ObservationIgnored package let modelStore: ModelStore
    @ObservationIgnored private let store: ModelsStore
    @ObservationIgnored private var models: ModelsModel { self.store.model }
    @ObservationIgnored private var mirrorPending = false

    package init(model: AppModel, modelStore: ModelStore, store: ModelsStore = .shared) {
        self.model = model
        self.modelStore = modelStore
        self.store = store
        store.setActions(
            perform: { [weak self] action in _ = self?.perform(action) },
            library: { [weak self] id, action in _ = self?.libraryAction(id, action) }
        )
        self.mirror()
    }

    /// The window opened: what it shows from elsewhere is checked again (the folder in use, the GPU servers' copies).
    package func windowOpened() {
        guard let model else { return }
        self.modelStore.adopt(model.modelPath)
        self.modelStore.library.checkServers(model.connections.gpuServers.map(\.id))
    }

    // MARK: Into the model

    /// What the window shows, again on the next change to any of it.
    package func mirror() {
        guard let model else { return }
        let ms = self.modelStore
        let lib = ms.library
        let snapshot = withObservationTracking {
            Snapshot(
                directory: ms.modelsDirectory, status: ms.status, folders: ms.manualFolders,
                items: lib.items, servers: model.connections.gpuServers.map { ($0.id, $0.name) },
                mac: Dictionary(lib.items.map { ($0.id, lib.macState($0)) }) { a, _ in a },
                remote: Dictionary(lib.items.map { item in
                    (item.id, model.connections.gpuServers.map { lib.serverState(item, $0.id) })
                }) { a, _ in a },
                planned: Set(ms.plans.keys)
            )
        } onChange: { [weak self] in
            Task { @MainActor in self?.scheduleMirror() }
        }
        self.apply(snapshot)
    }

    /// Progress arrives several times a second: one mirror per main-queue turn.
    private func scheduleMirror() {
        guard !self.mirrorPending else { return }
        self.mirrorPending = true
        DispatchQueue.main.async {
            self.mirrorPending = false
            self.mirror()
        }
    }

    private struct Snapshot {
        var directory: URL
        var status: [String: ModelStore.Status]
        var folders: [ModelStore.ManualFolder]
        var items: [LibraryEntry]
        var servers: [(id: String, name: String)]
        var mac: [String: LinkLibrary.State]
        var remote: [String: [LinkLibrary.State]]
        var planned: Set<String>
    }

    private func apply(_ s: Snapshot) {
        let m = self.models
        put(m, \.modelsDirectory, s.directory.path)
        put(m, \.loraFolder, LoRADownloads.folder(models: s.directory).path)
        put(m, \.hfTokenSaved, HFToken.isSaved)
        put(m, \.civitaiSaved, SavedToken.civitai.isSaved)

        // The catalog: one item per entry, kept, so a row follows its download.
        let catalog = ModelCatalog.entries.map { entry -> ModelsCatalogItem in
            let item = self.store.catalogItem(entry.id) ?? ModelsCatalogItem(id: entry.id)
            Self.fill(item, entry, s.status[entry.id] ?? .notInstalled, store: self.modelStore)
            return item
        }
        self.store.setCatalog(catalog)

        // The library, newest first, a list per kind.
        let sorted = s.items.sorted { $0.added > $1.added }
        for (list, kind) in [(ModelsList.linkModels, LoRARemote.Kind.model), (.loras, .lora)] {
            let items = sorted.filter { $0.kind == kind }.map { entry -> ModelsLibraryItem in
                let item = self.store.libraryItem(entry.id) ?? ModelsLibraryItem(id: entry.id)
                self.fillLibrary(item, entry, mac: s.mac[entry.id] ?? .unknown, remote: s.remote[entry.id] ?? [],
                          servers: s.servers)
                return item
            }
            self.store.setLibrary(list, items)
        }

        self.store.setFolders(s.folders.map { folder in
            let item = self.store.folderItem(folder.path) ?? ModelsFolderItem(path: folder.path)
            put(item, \.name, folder.url.lastPathComponent)
            let usable = folder.className.map { ModelRegistry.shared.isRegistered($0) } ?? false
            put(item, \.usable, usable)
            put(item, \.detail, folder.className.map { usable ? $0 : "\($0) (not supported)" }
                ?? "Not recognized: no model_index.json")
            return item
        })

        if m.downloadShown { self.refreshDownload() }
    }

    private static func fill(_ item: ModelsCatalogItem, _ entry: CatalogEntry, _ status: ModelStore.Status, store: ModelStore) {
        put(item, \.name, entry.name)
        put(item, \.notes, entry.notes)
        put(item, \.kind, entry.kind.rawValue)
        put(item, \.gated, entry.gated)
        put(item, \.supported, entry.supported)
        put(item, \.isImage, entry.kind == .image)
        put(item, \.license, entry.license)
        let size = String(format: "about %.1f GB ·", entry.approxGB)
        switch status {
        case .notInstalled:
            put(item, \.state, "notInstalled")
            put(item, \.resumable, store.hasPartialDownload(entry))
        case .checking: put(item, \.state, "checking")
        case .downloading(let p):
            put(item, \.state, "downloading")
            put(item, \.progress, p.fraction)
            put(item, \.progressText, String(format: "%.1f of %.1f GB · %@", Double(p.done) / 1e9, Double(p.total) / 1e9,
                                           (p.file as NSString).lastPathComponent))
        case .installed: put(item, \.state, "installed")
        case .failed(let message):
            put(item, \.state, "failed")
            put(item, \.failure, message)
            put(item, \.resumable, store.hasPartialDownload(entry))
        }
        if case .installed = status { put(item, \.details, "Installed · " + size) } else { put(item, \.details, size) }
    }

    private func fillLibrary(_ item: ModelsLibraryItem, _ entry: LibraryEntry, mac: LinkLibrary.State, remote: [LinkLibrary.State],
                      servers: [(id: String, name: String)]) {
        let lib = self.modelStore.library
        put(item, \.title, entry.title)
        put(item, \.family, LoRASources.familyName(entry.family))
        put(item, \.size, entry.bytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "")
        let places = [Self.place("Mac", mac)] + zip(servers, remote).map { Self.place($0.0.name, $0.1) }
        put(item, \.places, places.joined(separator: "  ·  "))
        put(item, \.triggerWords, entry.triggerWords.joined(separator: ", "))
        put(item, \.thumbnail, lib.thumbnail(entry)?.path ?? "")
        put(item, \.menu, Self.menu(entry, mac: mac, remote: remote, servers: servers, models: self.modelStore.modelsDirectory))
    }

    /// "Mac ✓", "Studio · Downloading 41 %", "Mac —": where an item is.
    static func place(_ title: String, _ state: LinkLibrary.State) -> String {
        switch state {
        case .installed: "\(title) ✓"
        case .working(let line): "\(title) · \(line)"
        case .failed: "\(title) · failed"
        case .checking: "\(title) …"
        case .absent, .unknown: "\(title) —"
        }
    }

    /// The row's menu, as `LibraryRow`'s SwiftUI menu had it.
    static func menu(_ item: LibraryEntry, mac: LinkLibrary.State, remote: [LinkLibrary.State],
                     servers: [(id: String, name: String)], models: URL) -> [LibraryMenuEntry] {
        var out: [LibraryMenuEntry] = [LibraryMenuEntry("Rename…", "rename")]
        for f in [nil] + LoRASources.families.map({ Optional($0) }) {
            out.append(LibraryMenuEntry(LoRASources.familyName(f), "family:" + (f ?? ""), checked: item.family == f,
                                        kind: .family))
        }
        out.append(.separator)
        if mac == .installed, item.kind == .model, Library.localURL(item, models: models) != nil {
            out.append(LibraryMenuEntry("Use in This Workflow", "useInWorkflow"))
        }
        if mac == .installed {
            out.append(LibraryMenuEntry("Show in Finder", "showInFinder"))
            out.append(LibraryMenuEntry("Remove from This Mac", "removeFromMac", enabled: item.source != nil))
        } else if item.kind == .model, let why = LinkLibrary.macModelRefusal(item.family) {
            out.append(LibraryMenuEntry("Install on This Mac (\(why))", "", enabled: false))
        } else {
            out.append(LibraryMenuEntry("Install on This Mac", "installOnMac", enabled: item.source != nil))
        }
        for (server, state) in zip(servers, remote) {
            if case .working(let line) = state {
                out.append(LibraryMenuEntry("\(server.name): \(line)…", "", enabled: false))  // one job at a time per server
            } else if state == .installed {
                out.append(LibraryMenuEntry("Remove from \(server.name)", "removeFrom:" + server.id))
            } else if item.kind == .model, let why = LinkLibrary.serverModelRefusal(item.family) {
                out.append(LibraryMenuEntry("Install on \(server.name) (\(why))", "", enabled: false))
            } else {
                out.append(LibraryMenuEntry("Install on \(server.name)", "installOn:" + server.id))
            }
        }
        out.append(.separator)
        if let link = item.link {
            out.append(LibraryMenuEntry("Copy Link", "copyLink"))
            if URL(string: link) != nil { out.append(LibraryMenuEntry("Open Link", "openLink")) }
        }
        if !item.triggerWords.isEmpty { out.append(LibraryMenuEntry("Copy Trigger Words", "copyTriggerWords")) }
        out.append(.separator)
        out.append(LibraryMenuEntry("Remove from Library", "remove", destructive: true))
        return out
    }

    /// The download sheet's file list, size, free space and licenses, once the file list is known.
    private func refreshDownload() {
        let m = self.models
        guard let entry = ModelCatalog.entries.first(where: { $0.id == m.downloadID }) else { return }
        if case .failed(let message)? = self.modelStore.status[entry.id] {
            put(m, \.downloadState, "failed")
            put(m, \.downloadError, message)
            return
        }
        guard let lists = self.modelStore.plans[entry.id], let remaining = self.modelStore.remainingBytes(entry) else {
            put(m, \.downloadState, "checking")
            return
        }
        let free = ModelDownloader.freeSpace(at: self.modelStore.modelsDirectory)
        put(m, \.downloadFiles, zip(entry.parts, lists).map { part, files in
            "\(part.subfolder.isEmpty ? "Files" : "Plus"): \(files.count) from huggingface.co/\(part.repo)"
        }.joined(separator: "\n"))
        put(m, \.downloadSize, String(format: "%.2f GB", Double(remaining) / 1e9))
        put(m, \.downloadFree, String(format: "%.1f GB", Double(free) / 1e9))
        put(m, \.downloadFits, remaining <= free)
        put(m, \.downloadLicenses, Array(Set(entry.parts.map(\.license))).sorted().joined(separator: ", "))
        put(m, \.downloadState, "ready")
    }

    // MARK: Actions: the buttons

    /// Does what a button asks. False when it does not apply now (automation reports that).
    @discardableResult package func perform(_ action: ModelsAction) -> Bool {
        guard let model else { return false }
        let ms = self.modelStore
        let m = self.models
        switch action {
        case .openModelsFolder:
            try? FileManager.default.createDirectory(at: ms.modelsDirectory, withIntermediateDirectories: true)
            NSWorkspace.shared.open(ms.modelsDirectory)
        case .download(let id):
            guard let entry = Self.entry(id), entry.supported, !Self.isInstalled(ms.status[id]) else { return false }
            m.downloadID = id
            m.downloadTitle = "Download \(entry.name)?"
            m.downloadAccepted = false
            m.downloadState = "checking"
            m.downloadShown = true
            self.refreshDownload()
            if ms.plans[id] == nil { Task { await ms.prepare(entry); self.refreshDownload() } }
        case .startDownload:
            guard m.downloadShown, m.downloadState == "ready", m.downloadAccepted, m.downloadFits,
                  let entry = Self.entry(m.downloadID) else { return false }
            ms.start(entry)
            m.downloadShown = false
        case .stop(let id):
            guard let entry = Self.entry(id), case .downloading? = ms.status[id] else { return false }
            ms.cancel(entry)
        case .use(let id):
            guard let entry = Self.entry(id), entry.kind == .image, let url = ms.installedURL(id) else { return false }
            model.applyModelPath(url.path, undoManager: nil)
            model.preloadModel()
        case .showInFinder(let id):
            guard let url = ms.installedURL(id) else { return false }
            NSWorkspace.shared.activateFileViewerSelecting([url])
        case .trash(let id):
            guard let entry = Self.entry(id), let url = ms.installedURL(id) else { return false }
            m.trashID = id
            m.trashTitle = "Move \(entry.name) to the Trash?"
            m.trashMessage = String(format: "%@ (%.1f GB) goes to the Trash. You can restore it from there.", url.path,
                                    Double(ModelRegistry.weightBytes(at: url)) / 1e9)
            m.trashShown = true
        case .confirmTrash:
            guard let entry = Self.entry(m.trashID), Self.isInstalled(ms.status[entry.id]) else { return false }
            ms.moveToTrash(entry)
            m.trashShown = false
        case .openLicense(let id):
            guard let entry = Self.entry(id) else { return false }
            let urls = Set(([entry.licenseURL] + entry.parts.map(\.licenseURL)).compactMap(URL.init(string:)))
            for url in urls { NSWorkspace.shared.open(url) }
        case .addFromLink(let kind):
            self.addRequest = LibraryAddRequest(source: .link, input: kind == "lora" ? "lora" : "model")
        case .addFile:
            if let url = chooseLoRAFile() { self.addFile(url) }
        case .addFolder:
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            if panel.runModal() == .OK, let url = panel.url { self.addFolder(url) }
        case .removeFolder(let path):
            guard let folder = ms.manualFolders.first(where: { $0.path == path }) else { return false }
            ms.removeFolder(folder)
            self.mirror()
        case .useFolder(let path):
            guard let folder = ms.manualFolders.first(where: { $0.path == path }),
                  let cls = folder.className, ModelRegistry.shared.isRegistered(cls) else { return false }
            model.applyModelPath(folder.path, undoManager: nil)
            model.preloadModel()
        case .rename:
            let title = m.renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
            guard m.renameShown, !title.isEmpty, ms.library.item(m.renameID) != nil else { return false }
            ms.library.rename(m.renameID, title)
            m.renameShown = false
            ms.library.reload()
            self.mirror()
        case .saveHFToken:
            let token = m.hfTokenDraft.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !token.isEmpty else { return false }
            HFToken.save(token)
            m.hfTokenDraft = ""
            m.hfTokenSaved = HFToken.isSaved
        case .removeHFToken:
            HFToken.delete()
            m.hfTokenSaved = HFToken.isSaved
        case .saveCivitaiKey:
            let key = m.civitaiDraft.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else { return false }
            SavedToken.civitai.save(key)
            m.civitaiDraft = ""
            m.civitaiSaved = SavedToken.civitai.isSaved
        case .removeCivitaiKey:
            SavedToken.civitai.delete()
            m.civitaiSaved = SavedToken.civitai.isSaved
        }
        return true
    }

    /// What Add Model Folder… does with the folder chosen; shown at once, so a command's result has it.
    package func addFolder(_ url: URL) {
        self.modelStore.addFolder(url)
        self.mirror()
    }

    /// What Add LoRA File… does with the file chosen: the Add sheet for it.
    package func addFile(_ url: URL) {
        self.addRequest = LibraryAddRequest(source: .file(url))
    }

    /// Closes the window's sheets and its dialog.
    package func dismissAll() {
        let m = self.models
        m.downloadShown = false
        m.renameShown = false
        m.trashShown = false
        self.addRequest = nil
    }

    /// A library item's menu command (`LibraryMenuEntry.action`). False for an unknown item or command, or one that
    /// is off now.
    @discardableResult package func libraryAction(_ id: String, _ action: String) -> Bool {
        let lib = self.modelStore.library
        guard let model, let item = lib.item(id) else { return false }
        let mac = lib.macState(item)
        let servers = model.connections.gpuServers
        let menu = Self.menu(item, mac: mac, remote: servers.map { lib.serverState(item, $0.id) },
                             servers: servers.map { ($0.id, $0.name) }, models: self.modelStore.modelsDirectory)
        guard menu.contains(where: { $0.action == action && $0.enabled && !action.isEmpty }) else { return false }
        let models = self.modelStore.modelsDirectory
        switch action {
        case "rename":
            let m = self.models
            m.renameID = id
            m.renameDraft = item.title
            m.renameShown = true
        case "useInWorkflow":
            guard let url = Library.localURL(item, models: models) else { return false }
            model.applyModelPath(url.path, undoManager: nil)
            model.preloadModel()
        case "showInFinder":
            guard let url = Library.localURL(item, models: models) else { return false }
            NSWorkspace.shared.activateFileViewerSelecting([url])
        case "removeFromMac": lib.removeFromMac(id)
        case "installOnMac": lib.installOnMac(id)
        case "copyLink": if let link = item.link { copy(link) }
        case "openLink": if let link = item.link, let url = URL(string: link) { NSWorkspace.shared.open(url) }
        case "copyTriggerWords": copy(item.triggerWords.joined(separator: ", "))
        case "remove": lib.remove(id)
        default:
            if action.hasPrefix("family:") {
                let family = String(action.dropFirst("family:".count))
                lib.setFamily(id, family.isEmpty ? nil : family)
            } else if action.hasPrefix("installOn:") {
                lib.installOnServer(id, String(action.dropFirst("installOn:".count)))
            } else if action.hasPrefix("removeFrom:") {
                lib.removeFromServer(id, String(action.dropFirst("removeFrom:".count)))
            } else {
                return false
            }
        }
        // A library write reloads its items on a posted notification: read them now, so a command's result has them.
        lib.reload()
        self.mirror()
        return true
    }

    static func entry(_ id: String) -> CatalogEntry? { ModelCatalog.entries.first { $0.id == id } }

    static func isInstalled(_ status: ModelStore.Status?) -> Bool {
        if case .installed? = status { return true }
        return false
    }
}

/// Writes `value` only when it differs: an equal write still notifies a `@Model`'s readers.
package func put<O: AnyObject, T: Equatable>(_ object: O, _ path: ReferenceWritableKeyPath<O, T>, _ value: T) {
    if object[keyPath: path] != value { object[keyPath: path] = value }
}
