import AppKit
import Foundation
import ImageIO
import MetalGraphicsLib
import MGSurfaces
import Observation

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// Keeps the MetalGraphics results pane and viewer (`ResultsStore`) in step with the front tab, on main
/// (docs/metalgraphics-migration-plan.md, phase 4.5): the live preview or the shown result (a picture, two compared,
/// a video, a sound, a 3D model), the strip of the tab's results, and the viewer's result with its place among them.
@MainActor
package final class ResultsBridge {
    package static var current: ResultsBridge?

    private weak var model: AppModel?
    private let store: ResultsStore
    private var results: ResultsModel { self.store.model }
    private var viewer: ViewerModel { self.store.viewer }
    private var mirrorPending = false
    /// Pictures as textures, made once per picture.
    private var textures: [ObjectIdentifier: BitmapTexture] = [:]
    private var thumbs: [String: ResultThumbItem] = [:]
    /// The viewer's pictures read from their files, once each.
    private var loaded: [URL: CGImage] = [:]
    private var loading: Set<URL> = []
    private var shownImage: ObjectIdentifier?
    private var viewed: UUID?

    package init(model: AppModel, store: ResultsStore = .shared) {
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

    package func mirror() {
        guard let model else { return }
        withObservationTracking {
            self.mirrorPane(model)
            self.mirrorViewer(model)
        } onChange: { [weak self] in
            Task { @MainActor in self?.scheduleMirror() }
        }
    }

    private func texture(_ image: CGImage?) -> BitmapTexture? {
        guard let image else { return nil }
        let key = ObjectIdentifier(image)
        if let t = self.textures[key] { return t }
        guard let t = ImageManager.shared.texture(for: image) else { return nil }
        if self.textures.count > 64 { self.textures.removeAll() }
        self.textures[key] = t
        return t
    }

    // MARK: The pane

    private func mirrorPane(_ model: AppModel) {
        let doc = model.active
        let has = model.resultsHaveContent(doc)
        put(self.results, \.collapsed, !has)
        var shows: ResultsShows = .empty
        var picture: CGImage?
        if doc.previewImage == nil, let url = doc.displayedMediaURL, doc.displayedMediaKind != .image {
            shows = Self.shows(doc.displayedMediaKind)
            if self.results.media != url { self.results.media = url }
        } else if doc.previewImage == nil, let a = doc.displayedImage, let b = doc.compareImage {
            shows = .compare
            picture = a
            self.results.compare = self.texture(b)
        } else if let image = doc.previewImage ?? doc.displayedImage {
            shows = .image
            picture = image
        } else if model.runningDocID == doc.id {
            shows = .running
        }
        put(self.results, \.shows, shows)
        // A 3D result is drawn by the tree's viewer ("result"), not while the viewer covers the pane.
        Viewer3DBridge.current?.show(shows == .model3d && model.viewerResult == nil ? self.results.media : nil, in: Viewer3DBridge.result)
        let key = picture.map(ObjectIdentifier.init)
        if key != self.shownImage {
            self.shownImage = key
            self.results.image = self.texture(picture)
            // A new picture starts fitted; a live preview's next step keeps the view where it is.
            if doc.previewImage == nil { put(self.results, \.zoom, .fitted) }
        }
        put(self.results, \.title, doc.previewImage == nil ? (doc.displayedURL?.lastPathComponent ?? "") : "")
        put(self.results, \.canReveal, doc.displayedURL != nil)
        put(self.results, \.canOpenViewer, model.displayedResult != nil)
        let outputs = Array(doc.outputs.reversed().prefix(40))
        put(self.results, \.showsStrip, doc.outputs.count > 1)
        var items: [ResultThumbItem] = []
        for r in outputs {
            let id = r.id.uuidString
            let item = self.thumbs[id] ?? ResultThumbItem(id: id)
            if self.thumbs[id] == nil {
                self.thumbs[id] = item
                if let image = r.image { item.image = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height)) }
                item.isVideo = r.kind == .video
            }
            put(item, \.selected, r.url != nil && r.url == doc.displayedURL)
            items.append(item)
        }
        self.store.setThumbs(items)
    }

    static func shows(_ kind: MediaKind) -> ResultsShows {
        switch kind {
        case .video: .video
        case .audio: .audio
        case .model3d: .model3d
        case .image: .image
        }
    }

    // MARK: The viewer

    private func mirrorViewer(_ model: AppModel) {
        put(self.results, \.underViewer, model.viewerResult != nil)
        guard let current = model.viewerResult else {
            Viewer3DBridge.current?.show(nil, in: Viewer3DBridge.viewer)
            put(self.viewer, \.shown, false)
            self.viewed = nil
            return
        }
        let items = model.viewerItems
        let index = items.firstIndex { $0.id == current.id || ($0.url != nil && $0.url == current.url) }
        if !self.viewer.shown, let view = EditorBridge.canvasView {
            // The viewer takes the keyboard when it opens (← →, Escape), from a SwiftUI field or a hosted pane.
            view.window?.makeFirstResponder(view)
        }
        put(self.viewer, \.shown, true)
        put(self.viewer, \.title, current.url?.lastPathComponent ?? "Preview")
        put(self.viewer, \.position, index.map { "\($0 + 1) of \(items.count)" } ?? "")
        put(self.viewer, \.canPrevious, (index ?? 0) > 0)
        put(self.viewer, \.canNext, index.map { $0 < items.count - 1 } ?? false)
        put(self.viewer, \.canReveal, current.url != nil)
        if self.viewed != current.id {
            self.viewed = current.id
            put(self.viewer, \.zoom, .fitted)
        }
        switch current.kind {
        case .video, .audio, .model3d:
            put(self.viewer, \.shows, Self.shows(current.kind))
            if let url = current.url, self.viewer.media != url { self.viewer.media = url }
            Viewer3DBridge.current?.show(current.kind == .model3d ? current.url : nil, in: Viewer3DBridge.viewer)
        case .image:
            Viewer3DBridge.current?.show(nil, in: Viewer3DBridge.viewer)
            let image = current.image ?? current.url.flatMap { self.loaded[$0] }
            if image == nil, let url = current.url { self.load(url) }
            let compares = model.compareImage != nil && current.url != nil && current.url == model.displayedURL
            put(self.viewer, \.shows, compares && image != nil ? .compare : .image)
            let texture = self.texture(image)
            if self.viewer.image !== texture { self.viewer.image = texture }
            if compares { self.viewer.compare = self.texture(model.compareImage) }
            if let image {
                put(self.viewer, \.pixels, SIMD2(Float(image.width), Float(image.height)))
                put(self.viewer, \.size, "\(image.width) × \(image.height)")
            } else {
                put(self.viewer, \.size, "")
            }
        }
    }

    /// Reads a picture from its file off the main thread, then shows it.
    private func load(_ url: URL) {
        guard self.loading.insert(url).inserted else { return }
        Task.detached {
            let image: CGImage? = {
                guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
                return CGImageSourceCreateImageAtIndex(src, 0, nil)
            }()
            await MainActor.run {
                self.loading.remove(url)
                if let image { self.loaded[url] = image }
                if self.loaded.count > 16, let first = self.loaded.keys.first(where: { $0 != url }) { self.loaded[first] = nil }
                self.mirror()
            }
        }
    }

    // MARK: Actions

    package func perform(_ action: ResultsAction) {
        guard let model else { return }
        let doc = model.active
        switch action {
        case .reveal:
            if let url = doc.displayedURL { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        case .openViewer:
            if model.displayedResult != nil { model.openViewer() }
        case .hide:
            model.showResultsPane = false
        case .copyImage:
            guard let image = doc.displayedImage else { return }
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.writeObjects([NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))])
        case .show(let id), .showAndOpen(let id):
            guard let r = doc.outputs.first(where: { $0.id.uuidString == id }) else { return }
            model.show(r, in: doc)
            if case .showAndOpen = action { model.openViewer(r) }
        case .closeViewer:
            model.viewerResult = nil
        case .step(let delta):
            let items = model.viewerItems
            guard let current = model.viewerResult,
                  let index = items.firstIndex(where: { $0.id == current.id || ($0.url != nil && $0.url == current.url) }),
                  items.indices.contains(index + delta) else { return }
            model.viewerResult = items[index + delta]
        case .revealViewed:
            if let url = model.viewerResult?.url { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        }
        self.mirror()
    }
}
