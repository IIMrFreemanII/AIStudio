import AIStudioLibrary
import AppKit
import Foundation
import ImageIO
import MetalGraphicsLib
import MGSurfaces
import MLXDiffusionCore
import Observation
import Viewer3D

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// Keeps the welcome page (`WelcomeStore`) in step with the app, on main (docs/metalgraphics-migration-plan.md, phase
/// 4.7b): whether the Studio Agent can take an idea, the recents (read again when something new could show in them,
/// while the page is in front), their pictures (read once per file, off main), and what the page's buttons ask.
@MainActor
package final class WelcomeBridge {
    package static var current: WelcomeBridge?

    private weak var model: AppModel?
    private let store: WelcomeStore
    private var page: WelcomeModel { self.store.model }
    private var mirrorPending = false
    /// The recents last read, and the key they were read at.
    package private(set) var recents: WelcomeRecentsList?
    private var loadedKey: String?
    private var loading = false
    /// The language models were asked for once, the first time the page showed.
    private var askedModels = false
    /// Pictures by path, read once; and those being read.
    private var pictures: [String: NSImage] = [:]
    private var reading: Set<String> = []
    private var anchorNames: Set<String> = []
    private static let ages: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.dateTimeStyle = .named
        return f
    }()

    package init(model: AppModel, store: WelcomeStore = .shared) {
        self.model = model
        self.store = store
        store.setActions(perform: { [weak self] action in self?.perform(action) })
        self.mirror()
    }

    private func scheduleMirror() {
        guard !self.mirrorPending else { return }
        self.mirrorPending = true
        DispatchQueue.main.async {
            self.mirrorPending = false
            self.mirror()
        }
    }

    /// What the page shows, again on any change to it.
    package func mirror() {
        guard let model else { return }
        struct State { var shown = false, ready = false, checking = false, key = "" }
        let s = withObservationTracking { () -> State in
            State(shown: model.welcomeInFront, ready: model.welcomeAgentReady, checking: model.welcomeCheckingModels,
                  key: model.welcomeReloadKey)
        } onChange: { [weak self] in
            Task { @MainActor in self?.scheduleMirror() }
        }
        put(self.page, \.agentReady, s.ready)
        put(self.page, \.needsServer, !s.ready && !s.checking)
        put(self.page, \.note, s.ready
            ? "The Studio Agent takes it from there: it opens what's needed and asks before anything costs money."
            : s.checking ? "Looking for a language model on your GPU servers…"
            : "Add a language model in Servers to ask the Studio Agent.")
        guard s.shown else { return }
        if !self.askedModels {
            self.askedModels = true
            Task { await model.refreshAllLLMs() }
        }
        if self.loadedKey != s.key { self.reload(key: s.key) }
        self.updateAnchors()
    }

    /// Reads the recents again (one read at a time; a change meanwhile reads once more after).
    package func reload(key: String? = nil) {
        guard let model, !self.loading else { return }
        self.loading = true
        let key = key ?? model.welcomeReloadKey
        Task { @MainActor [weak self] in
            let r = await model.loadWelcomeRecents()
            guard let self else { return }
            self.loading = false
            self.loadedKey = key
            self.recents = r
            self.apply(r)
            if model.welcomeReloadKey != key { self.scheduleMirror() }
        }
    }

    private func apply(_ r: WelcomeRecentsList) {
        let now = Date()
        func row(_ i: WelcomeRecentsList.Item) -> WelcomeItem {
            let item = self.store.item(i.id) ?? WelcomeItem(id: i.id)
            put(item, \.title, i.title)
            put(item, \.detail, i.kind + " · " + Self.ages.localizedString(for: i.date, relativeTo: now))
            if item.icon.size == .zero { item.icon = WelcomeIcons.symbol(i.icon, size: 14) }
            self.show(i.picture, kind: "image", on: item)
            return item
        }
        var columns: [String: [WelcomeItem]] = [:]
        columns["chats"] = r.chats.map(row)
        columns["movies"] = r.movies.map(row)
        columns["objects"] = r.objects.map(row)
        columns["workflows"] = r.workflows.map(row)
        let made = r.made.map { m -> WelcomeItem in
            let g = m.generation
            let item = self.store.item(Self.madeID(g.url)) ?? WelcomeItem(id: Self.madeID(g.url))
            put(item, \.title, g.title)
            put(item, \.badge, g.isModel3D ? "model3d" : g.isVideo ? "video" : "")
            if g.isModel3D { self.show(g.url, kind: "model3d", on: item) }
            else if g.isVideo && g.poster == nil { self.show(g.url, kind: "video", on: item) }
            else { self.show(g.poster ?? g.url, kind: "image", on: item) }
            return item
        }
        self.store.setRecents(columns: columns, made: made)
        self.updateAnchors()
    }

    package static func madeID(_ url: URL) -> String { "made:" + url.path }

    /// `url`'s picture on `item`: at once when read before, else read off main and set when it is.
    private func show(_ url: URL?, kind: String, on item: WelcomeItem) {
        guard let url else {
            put(item, \.hasPicture, false)
            return
        }
        let key = kind + ":" + url.path
        if let image = self.pictures[key] {
            if item.picture !== image { item.picture = image }
            put(item, \.hasPicture, true)
            return
        }
        guard !self.reading.contains(key) else { return }
        self.reading.insert(key)
        Task { @MainActor [weak self, weak item] in
            var image: CGImage?
            switch kind {
            case "video": image = await MediaIO.posterFrame(url, maxSize: 240)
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
            self.reading.remove(key)
            guard let image else { return }
            let ns = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
            self.pictures[key] = ns
            if let item {
                item.picture = ns
                item.hasPicture = true
            }
        }
    }

    // MARK: The Studio agent's anchors

    /// `welcome-page`, `welcome-ask`, `welcome-start:<kind>`, `welcome-recent:<id>` and `welcome-made:<file>`, as the
    /// SwiftUI page's were: read when asked, from the tree's frames, while the page is in front.
    private func updateAnchors() {
        var names: Set<String> = []
        func add(_ name: String, _ frame: @escaping @MainActor () -> SIMD4<Float>?) {
            names.insert(name)
            self.anchor(name, frame)
        }
        add("welcome-page") { [weak self] in self?.page.pageFrame }
        add("welcome-ask") { [weak self] in self?.page.askFrame }
        for kind in WelcomeStore.startIDs {
            let item = self.store.item("start:" + kind)
            add("welcome-start:" + kind) { [weak item] in item?.frame }
        }
        if let r = self.recents {
            for i in r.chats + r.movies + r.objects + r.workflows {
                let item = self.store.item(i.id)
                add("welcome-recent:" + i.id) { [weak item] in item?.frame }
            }
            for m in r.made {
                let item = self.store.item(Self.madeID(m.generation.url))
                add("welcome-made:" + m.generation.url.lastPathComponent) { [weak item] in item?.frame }
            }
        }
        for gone in self.anchorNames.subtracting(names) { EditorAnchors.remove(gone) }
        self.anchorNames = names
    }

    private func anchor(_ name: String, _ frame: @escaping @MainActor () -> SIMD4<Float>?) {
        EditorAnchors.set(name, frame: { [weak self] in
            MainActor.assumeIsolated {
                guard self?.model?.welcomeInFront == true, let f = frame(), f.z > 0, f.w > 0,
                      let view = EditorBridge.canvasView, let window = view.window else { return nil }
                let y = view.isFlipped ? CGFloat(f.y) : view.bounds.height - CGFloat(f.y + f.w)
                return window.convertToScreen(view.convert(CGRect(x: CGFloat(f.x), y: y, width: CGFloat(f.z), height: CGFloat(f.w)), to: nil))
            }
        }, window: { MainActor.assumeIsolated { EditorBridge.canvasView?.window } })
    }

    // MARK: Actions

    package func perform(_ action: WelcomeAction) {
        guard let model else { return }
        switch action {
        case .ask(let text):
            guard model.welcomeAgentReady else { return }
            model.askStudioAgent(text)
            self.page.idea = ""
        case .start(let kind): model.welcomeStart(kind)
        case .blankWorkflow: model.showBlankWorkflow()
        case .presetGallery: model.showPresetGallery = true
        case .openWorkflow: AIStudioMenuBar.openPanel(model: model)
        case .showAll(let panel):
            let d = AppDefaults.shared
            d.set(panel, forKey: "sidebarPanel")
            d.set(true, forKey: "sidebarOpen")
        case .recent(let id):
            guard let r = self.recents, let i = (r.chats + r.movies + r.objects + r.workflows).first(where: { $0.id == id })
            else { return }
            model.openRecent(i.open)
        case .made(let id):
            guard let r = self.recents, let index = r.made.firstIndex(where: { Self.madeID($0.generation.url) == id })
            else { return }
            model.openWelcomeMade(r.made, at: index)
        case .openServers: model.showServersPanel = true
        }
    }
}
