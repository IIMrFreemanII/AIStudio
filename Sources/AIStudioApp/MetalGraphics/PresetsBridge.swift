import AIStudioLibrary
import AppKit
import Foundation
import GraphRuntime
import MetalGraphicsLib
import MGSurfaces
import Observation

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// Keeps the Presets panel, the gallery and the Save as Preset sheet (`PresetsModel` and the presets' items) in step
/// with `AppModel`, on main, and does what they ask (the pattern `ServersBridge` follows). The app's
/// `showPresetGallery` and `showSavePresetSheet` still open them, from the menus, the welcome page and the inspector;
/// the sheets close themselves, and the bridge clears the flags.
@MainActor
package final class PresetsBridge {
    /// The bridge of the window's model, made when the window hands its model over.
    package static var current: PresetsBridge?

    private weak var model: AppModel?
    private let store: PresetsStore
    private var presets: PresetsModel { self.store.model }
    private var mirrorPending = false
    /// Set while the bridge writes the model, so those writes are not taken for the trees'.
    private var mirroring = false
    private var watcher: ModelWatcher?
    /// Thumbnails read once per file.
    private var thumbnails: [String: NSImage] = [:]

    package init(model: AppModel, store: PresetsStore = .shared) {
        self.model = model
        self.store = store
        store.setActions(perform: { [weak self] action in _ = self?.perform(action) })
        let watcher = ModelWatcher { [weak self] in self?.treeChanged() }
        store.model.__observers(named: "*").add(watcher, token: 0)
        self.watcher = watcher
        self.mirror()
    }

    // MARK: Into the model

    private struct Snapshot {
        var presets: [Preset]
        var installed: Set<String>
        var hasGPUServer: Bool
        var galleryAsked: Bool
        var saveAsked: Bool
    }

    /// What the panel and the sheets show, again on the next change to any of it.
    package func mirror() {
        guard let model else { return }
        let s = withObservationTracking {
            Snapshot(presets: model.presets, installed: model.installedModelIDs,
                     hasGPUServer: !model.connections.gpuServers.isEmpty,
                     galleryAsked: model.showPresetGallery, saveAsked: model.showSavePresetSheet)
        } onChange: { [weak self] in
            Task { @MainActor in self?.scheduleMirror() }
        }
        self.write { self.apply(s, model) }
    }

    private func scheduleMirror() {
        guard !self.mirrorPending else { return }
        self.mirrorPending = true
        DispatchQueue.main.async {
            self.mirrorPending = false
            self.mirror()
        }
    }

    private func apply(_ s: Snapshot, _ model: AppModel) {
        let items = s.presets.map { p -> PresetItem in
            let item = self.store.item(p.id) ?? PresetItem(id: p.id)
            put(item, \.name, p.name)
            put(item, \.modelName, p.modelName)
            put(item, \.summary, p.summary)
            put(item, \.category, p.category.rawValue)
            put(item, \.available, model.presetAvailable(p, installed: s.installed))
            let needsServer = p.needsServer == "gpu" && !s.hasGPUServer
            put(item, \.needsServer, needsServer)
            put(item, \.missingLabel, needsServer ? "Add GPU Server…" : "Get Model…")
            put(item, \.isBuiltIn, p.isBuiltIn)
            if let image = self.thumbnail(p) {
                if item.thumbnail !== image { item.thumbnail = image }
                put(item, \.hasThumbnail, true)
            } else {
                put(item, \.hasThumbnail, false)
            }
            return item
        }
        self.store.setPresets(items, categories: Preset.Category.allCases.map(\.rawValue))
        self.filterGallery()

        let m = self.presets
        put(m, \.presetsFolder, model.library.presets.path)
        if s.galleryAsked, !m.galleryShown {
            put(m, \.query, "")
            self.filterGallery()
            m.galleryShown = true
        } else if !s.galleryAsked, m.galleryShown {
            m.galleryShown = false
        }
        if s.saveAsked, !m.saveShown {
            put(m, \.saveName, model.active.name)
            put(m, \.saveCategory, Self.category(of: model.graph).rawValue)
            put(m, \.saveSummary, "")
            m.saveShown = true
        } else if !s.saveAsked, m.saveShown {
            m.saveShown = false
        }
    }

    private func thumbnail(_ p: Preset) -> NSImage? {
        guard let url = PresetCatalog.thumbnailURL(p) else { return nil }
        if let image = self.thumbnails[url.path] { return image }
        guard let image = NSImage(contentsOf: url) else { return nil }
        self.thumbnails[url.path] = image
        return image
    }

    /// The gallery's cards: the presets whose name, model or description has the search in it.
    private func filterGallery() {
        let q = self.presets.query.trimmingCharacters(in: .whitespaces).lowercased()
        let matches = self.store.allItems.filter {
            q.isEmpty || $0.name.lowercased().contains(q) || $0.modelName.lowercased().contains(q)
                || $0.summary.lowercased().contains(q)
        }
        self.store.setGallery(matches.map(\.id), categories: Preset.Category.allCases.map(\.rawValue))
        put(self.presets, \.noMatches, matches.isEmpty)
    }

    private func write(_ body: () -> Void) {
        self.mirroring = true
        body()
        self.mirroring = false
    }

    /// The trees wrote: the search typed, or a sheet closed itself.
    private func treeChanged() {
        guard !self.mirroring, let model else { return }
        self.write {
            self.filterGallery()
            if model.showPresetGallery != self.presets.galleryShown { model.showPresetGallery = self.presets.galleryShown }
            if model.showSavePresetSheet != self.presets.saveShown { model.showSavePresetSheet = self.presets.saveShown }
        }
    }

    /// Types `query` into the gallery's search, as its field does.
    package func search(_ query: String) {
        self.write {
            put(self.presets, \.query, query)
            self.filterGallery()
        }
    }

    /// What the gallery's search shows now, by id (automation's view of it).
    package var galleryMatches: [String] {
        self.store.galleryRows.flatMap { self.store.cards($0.id).map(\.id) }
    }

    // MARK: Out of the model: what the panel and the sheets ask

    /// Closes the gallery.
    package func closeGallery() {
        self.write {
            self.presets.galleryShown = false
            self.model?.showPresetGallery = false
        }
    }

    /// Closes the Save as Preset sheet.
    package func closeSave() {
        self.write {
            self.presets.saveShown = false
            self.model?.showSavePresetSheet = false
        }
    }

    /// Does what a button, a card or a menu asked. False when it can't now (an unknown preset, one that can't run,
    /// a built-in one deleted, a preset with no name).
    @discardableResult package func perform(_ action: PresetsAction) -> Bool {
        guard let model else { return false }
        switch action {
        case .open(let id):
            guard let p = model.preset(id: id) else { return false }
            guard model.presetAvailable(p, installed: model.installedModelIDs) else {
                NSSound.beep()
                return false
            }
            model.openPreset(p)
            self.closeGallery()
        case .getModel(let id):
            guard let p = model.preset(id: id) else { return false }
            if p.needsServer == "gpu", model.connections.gpuServers.isEmpty {
                self.closeGallery()
                model.showServersPanel = true
            } else {
                Self.runMenuItem("Models…")
            }
        case .delete(let id):
            guard let p = model.preset(id: id), !p.isBuiltIn else { return false }
            model.deletePreset(p)
        case .showGallery:
            model.showPresetGallery = true
            self.mirror()  // now, not on the next turn: automation reads it back at once
        case .showSave:
            model.showSavePresetSheet = true
            self.mirror()
        case .blank:
            _ = model.newTab()
            self.closeGallery()
        case .openWorkflow:
            self.closeGallery()
            AppCommands.openPanel(model: model)
        case .save:
            let m = self.presets
            let name = m.saveName.trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { return false }
            model.saveAsPreset(name: name, category: Preset.Category(rawValue: m.saveCategory) ?? .image,
                               summary: m.saveSummary)
            self.closeSave()
        }
        return true
    }

    /// Runs the menu bar's item titled `title`, as the user picks it.
    static func runMenuItem(_ title: String) {
        func find(_ menu: NSMenu) -> (NSMenu, Int)? {
            for (i, item) in menu.items.enumerated() {
                if item.title == title { return (menu, i) }
                if let sub = item.submenu, let found = find(sub) { return found }
            }
            return nil
        }
        guard let (menu, index) = NSApp.mainMenu.flatMap(find) else { return }
        NSApp.activate(ignoringOtherApps: true)
        menu.performActionForItem(at: index)
    }

    /// What a workflow makes, by its nodes: the Save as Preset sheet's first guess at its category.
    static func category(of g: Graph) -> Preset.Category {
        let types = Set(g.nodes.map(\.type))
        func has(_ t: String...) -> Bool { !types.isDisjoint(with: t) }
        if has("RemoteHunyuan3D", "RemoteMeshOps", "SaveModel3D", "PreviewModel3D", "LoadModel3D") { return .model3d }
        if has("VideoSampler", "RemoteWanTextToVideo", "RemoteWanImageToVideo", "RemoteWanSpeechToVideo",
               "RemoteLongCatAvatar", "RemoteWanAnimate", "RemoteH3Video", "RemoteH3References", "RemoteLTX23") { return .video }
        if has("TextToAudio", "RemoteTextToSound") { return .sound }
        if has("TextToMusic", "RemoteTextToMusic") { return .music }
        if has("TextToSpeech", "RemoteTextToSpeech", "RemoteBreezeSpeech") { return .speech }
        return .image
    }
}
