import AppKit
import AVFoundation
import AVKit
import MGDesign
import SwiftUI
import StudioUI

/// Files shown full-window from a chat (a message's attachments, an image in a reply), and the one in front.
package struct ChatViewerItem: Equatable {
    package var urls: [URL]
    package var index: Int
    /// The names shown, by index (nil: the files' own).
    package var titles: [String]? = nil
    /// Where the video at `index` starts, in seconds (an inline video opened full-window goes on from there).
    var startSeconds: Double? = nil
    /// Where each was made (the welcome page's recent generations): "Go to Source" opens it.
    var sources: [WelcomeRecents.Open]? = nil

    package init(urls: [URL], index: Int, titles: [String]? = nil, startSeconds: Double? = nil,
                 sources: [WelcomeRecents.Open]? = nil) {
        self.urls = urls; self.index = index; self.titles = titles; self.startSeconds = startSeconds; self.sources = sources
    }

    package var source: WelcomeRecents.Open? { sources.flatMap { $0.indices.contains(index) ? $0[index] : nil } }
}

/// A chat's attachments and media over the window: the file's preview, ← → between a message's files, Space plays
/// and pauses a video, Esc closes.
package struct ChatMediaViewer: View {
    @Environment(ChatsModel.self) private var model
    @FocusState private var focused: Bool
    @State private var playback = ViewerPlayback()
    package init() {}

    package var body: some View {
        if let item = model.chatViewer, item.urls.indices.contains(item.index) {
            let url = item.urls[item.index]
            ZStack {
                Color.black.opacity(0.55).ignoresSafeArea()
                    .onTapGesture { close() }
                HStack(spacing: 12) {
                    nav("chevron.left", enabled: item.index > 0) { step(-1) }
                    VStack(spacing: 0) {
                        FilePreview(url: url, title: item.titles.flatMap { $0.indices.contains(item.index) ? $0[item.index] : nil },
                                    onClose: { close() }, autoplay: true, videoStart: item.startSeconds)
                            .environment(\.viewerPlayback, playback)
                        if item.source != nil || item.urls.count > 1 || action(for: url, item) != nil
                            || model.host.canUpscale(url) || model.host.upscaling[url] != nil {
                            MGDivider()
                            footer(item, url: url)
                        }
                    }
                    .background(MG.windowBackground)
                    .clipShape(RoundedRectangle(cornerRadius: MGRadius.lg, style: .continuous))
                    .mgHairline(RoundedRectangle(cornerRadius: MGRadius.lg, style: .continuous), color: MG.border)
                    .shadow(color: .black.opacity(0.3), radius: 24, y: 8)
                    nav("chevron.right", enabled: item.index < item.urls.count - 1) { step(1) }
                }
                .padding(28)
            }
            .focusable()
            .focusEffectDisabled()
            .focused($focused)
            .onAppear { focused = true }
            .onKeyPress(.escape) { close(); return .handled }
            .onKeyPress(.leftArrow) { step(-1); return .handled }
            .onKeyPress(.rightArrow) { step(1); return .handled }
            .onKeyPress(.space) { playback.toggle() ? .handled : .ignored }
        }
    }

    enum ViewerAction { case make3D, openAsObject }

    /// The button a file gets: Make 3D on a picture, Open as 3D Object on a GLB (not one that came from a 3D object).
    func action(for url: URL, _ item: ChatViewerItem) -> ViewerAction? {
        if PreviewKind.of(url) == .image { return .make3D }
        if url.pathExtension.lowercased() == "glb", !isObjectSource(item.source) { return .openAsObject }
        return nil
    }

    func isObjectSource(_ s: WelcomeRecents.Open?) -> Bool {
        if case .object3d = s { return true }
        return false
    }

    /// "N of M", the file's action and the button that goes to where the file was made.
    func footer(_ item: ChatViewerItem, url: URL) -> some View {
        let title = item.titles.flatMap { $0.indices.contains(item.index) ? $0[item.index] : nil }
        return HStack {
            if item.urls.count > 1 {
                Text("\(item.index + 1) of \(item.urls.count)").font(.mgFootnote.monospacedDigit())
                    .foregroundStyle(MG.secondaryLabel)
            }
            Spacer()
            switch action(for: url, item) {
            case .make3D:
                Button {
                    close()
                    model.host.makeObject3D(fromPicture: url, title: title)
                } label: {
                    Label("Make 3D", systemImage: "cube")
                }
                .buttonStyle(.mg(.borderless)).controlSize(.small)
                .mgHelp("Make a 3D model of this picture: a new 3D object with it as the concept (a cost sheet asks first when it's over your Ask-over line)")
                .mgTestAnchor("viewer-make-3d")
            case .openAsObject:
                Button {
                    close()
                    model.host.openModelAsObject3D(url, title: title)
                } label: {
                    Label("Open as 3D Object", systemImage: "cube.transparent")
                }
                .buttonStyle(.mg(.borderless)).controlSize(.small)
                .mgHelp("Open this model as a new 3D object, to adjust it, pin problems or ask its agent")
                .mgTestAnchor("viewer-open-3d-object")
            case nil:
                EmptyView()
            }
            upscaleControl(url, item)
            if let source = item.source {
                Button {
                    close()
                    model.host.openRecent(source)
                } label: {
                    Label("Go to Source", systemImage: "arrow.up.forward.square")
                }
                .buttonStyle(.mg(.borderless)).controlSize(.small)
                .mgHelp(Self.sourceHelp(source))
                .mgTestAnchor("viewer-go-to-source")
            }
        }
        .padding(.horizontal, MGSpace.md)
        .frame(height: 32)
    }

    /// Upscale to 4K (SeedVR2 on the cloud GPU) for a picture or clip 4K would make bigger: Fast or Quality, or the
    /// job's status line while it runs.
    @ViewBuilder
    func upscaleControl(_ url: URL, _ item: ChatViewerItem) -> some View {
        if let status = model.host.upscaling[url] {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(status).font(.mgFootnote).foregroundStyle(MG.secondaryLabel).lineLimit(1)
            }
            .mgTestAnchor("viewer-upscale-progress")
        } else if model.host.canUpscale(url) {
            Menu {
                Button("Fast (SeedVR2 3B)") { model.host.upscale(url, fast: true, source: item.source) }
                Button("Quality (SeedVR2 7B)") { model.host.upscale(url, fast: false, source: item.source) }
            } label: {
                Label("Upscale to 4K", systemImage: "arrow.up.left.and.arrow.down.right")
            }
            .menuStyle(.borderlessButton).fixedSize().controlSize(.small)
            .mgHelp("Upscale this to 4K with SeedVR2 on the cloud GPU; a cost sheet asks first, and the result is saved in the outputs (upscaled folder)")
            .mgTestAnchor("viewer-upscale")
        }
    }

    static func sourceHelp(_ source: WelcomeRecents.Open) -> String {
        switch source {
        case .chat: "Open the chat it was made in"
        case .movie: "Open the movie it was made for"
        case .object3d: "Open the 3D object it was made for"
        case .workflowFile, .workflowOutput: "Open the workflow that made it"
        }
    }

    func nav(_ symbol: String, enabled: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 18, weight: .semibold)).frame(width: 36, height: 36)
        }
        .buttonStyle(.mg(.icon))
        .opacity(enabled ? 1 : 0)
        .disabled(!enabled)
    }

    func step(_ d: Int) {
        guard var item = model.chatViewer else { return }
        let i = item.index + d
        guard item.urls.indices.contains(i) else { return }
        item.index = i
        item.startSeconds = nil
        model.chatViewer = item
    }

    func close() { model.chatViewer = nil }
}

/// An image or video in a reply (`![alt](src)` on a line of its own): shown inline; click an image for the viewer.
struct ChatMediaBlock: View {
    @Environment(ChatsModel.self) private var model
    let alt: String
    let url: URL?
    let src: String

    var isVideo: Bool { url.map { PreviewKind.videoExtensions.contains($0.pathExtension.lowercased()) } ?? false }
    var isAudio: Bool { url.map { $0.isFileURL && PreviewKind.of($0) == .audio } ?? false }

    var body: some View {
        if let url, !url.isFileURL || FileManager.default.fileExists(atPath: url.path) {
            VStack(alignment: .leading, spacing: 4) {
                if url.isFileURL, ["glb", "usdz"].contains(url.pathExtension.lowercased()) {
                    ChatModel3DCard(url: url, title: alt.isEmpty ? nil : alt)
                } else if isVideo {
                    ChatVideoCard(url: url, title: alt.isEmpty ? nil : alt)
                } else if isAudio {
                    ChatAudioPlayer(url: url)
                } else if url.isFileURL {
                    LocalImage(url: url)
                        .onTapGesture { model.chatViewer = ChatViewerItem(urls: [url], index: 0) }
                        .mgHelp(alt.isEmpty ? url.lastPathComponent : alt)
                } else {
                    AsyncImage(url: url) { phase in
                        switch phase {
                        case .success(let image): image.resizable().aspectRatio(contentMode: .fit)
                        case .failure: missing("Couldn't load the image: \(src)")
                        default: MGSpinner().frame(width: 80, height: 60)
                        }
                    }
                    .frame(maxWidth: 560, maxHeight: 360, alignment: .leading)
                    .onTapGesture { NSWorkspace.shared.open(url) }
                    .mgHelp(alt.isEmpty ? src : alt)
                }
                if !alt.isEmpty {
                    Text(alt).font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
                }
            }
        } else {
            missing("Image not found: \(src)")
        }
    }

    func missing(_ text: String) -> some View {
        Label(text, systemImage: "photo.badge.exclamationmark").font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
    }
}

/// A local image, at most 560 × 360 (not blown up), loaded off the main thread.
private struct LocalImage: View {
    let url: URL
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
                    .frame(maxWidth: min(560, image.size.width), maxHeight: min(360, image.size.height), alignment: .leading)
                    .clipShape(RoundedRectangle(cornerRadius: MGRadius.md, style: .continuous))
            } else {
                RoundedRectangle(cornerRadius: MGRadius.md, style: .continuous).fill(MG.fill).frame(width: 120, height: 80)
            }
        }
        .task(id: url) {
            image = await Task.detached { [url] in NSImage(contentsOf: url) }.value
        }
    }
}

/// A video made in a chat (a character's video, a clip draft, a video in a reply): its first frame with a play
/// button and its length, at the clip's own shape. A click plays it here; ⤢ opens it full-window, playing on
/// from the same moment, with ← → to the other `siblings`.
struct ChatVideoCard: View {
    @Environment(ChatsModel.self) private var model
    let url: URL
    /// The name in the full-window viewer (nil: "Video").
    var title: String? = nil
    /// The videos the full-window viewer steps through (just this one when nil), and their names.
    var siblings: [URL]? = nil
    var siblingTitles: [String]? = nil
    /// The tallest it gets (tool cards); without one, at most 560 wide (300 for a portrait clip).
    var height: CGFloat? = nil

    @State private var poster: VideoPoster.Info?
    @State private var player: AVPlayer?
    @State private var hovering = false

    var body: some View {
        let aspect = poster?.aspect ?? 16 / 9
        ZStack {
            if let player {
                VideoPlayer(player: player)
            } else {
                still
                    .contentShape(Rectangle())
                    .onTapGesture { play() }
                    .mgHelp("\(title ?? "Video") (click to play)")
            }
        }
        .aspectRatio(aspect, contentMode: .fit)
        // A width cap (the height follows the shape): a scroll view proposes no height to cap.
        .frame(maxWidth: height.map { $0 * aspect } ?? (aspect < 1 ? 300 : 560))
        .clipShape(RoundedRectangle(cornerRadius: MGRadius.md, style: .continuous))
        .overlay(alignment: .topTrailing) {
            Button { expand() } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right").font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white).frame(width: 26, height: 26)
                    .background(Circle().fill(.black.opacity(0.45)))
            }
            .buttonStyle(.plain)
            .padding(6)
            // Always there on the picture; over the playing video only while the pointer is on it (0.001 keeps it
            // in the accessibility tree).
            .opacity(player == nil || hovering ? 1 : 0.001)
            .accessibilityLabel("Open Full Window")
            .mgHelp("Open full-window")
            .mgTestAnchor("video-expand:\(url.lastPathComponent)")
        }
        .onHover { hovering = $0 }
        .task(id: url) { poster = await VideoPoster.load(url) }
        .onDisappear { player?.pause() }
        .mgTestAnchor("video-card:\(url.lastPathComponent)")
    }

    var still: some View {
        ZStack {
            if let image = poster?.image {
                Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: .fill)
            } else {
                Rectangle().fill(MG.fill)
            }
            Image(systemName: "play.circle.fill").font(.system(size: 44)).symbolRenderingMode(.palette)
                .foregroundStyle(.white, .black.opacity(0.45)).shadow(color: .black.opacity(0.3), radius: 4)
        }
        .overlay(alignment: .bottomTrailing) {
            if let s = poster?.seconds {
                Text(VideoPoster.clock(s)).font(.mgFootnote.monospacedDigit()).foregroundStyle(.white)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Capsule().fill(.black.opacity(0.55)))
                    .padding(6)
            }
        }
    }

    func play() {
        let p = AVPlayer(url: url)
        p.actionAtItemEnd = .pause
        player = p
        p.play()
    }

    func expand() {
        let at = player.map { $0.currentTime().seconds }.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        player?.pause()
        let urls = siblings ?? [url]
        let titles = siblingTitles ?? urls.indices.map { _ in title ?? "Video" }
        model.chatViewer = ChatViewerItem(urls: urls, index: urls.firstIndex(of: url) ?? 0, titles: titles, startSeconds: at)
    }
}

/// A video's first frame, shape and length, read once per file and kept for the next card of it.
package enum VideoPoster {
    package struct Info {
        package var image: CGImage?
        /// Width / height as shown (its rotation applied).
        package var aspect: CGFloat?
        package var seconds: Double?
    }

    private final class Box { let info: Info; init(_ i: Info) { info = i } }
    private static let cache = NSCache<NSString, Box>()

    @MainActor
    package static func load(_ url: URL) async -> Info {
        let key = url.absoluteString as NSString
        if let hit = cache.object(forKey: key) { return hit.info }
        let asset = AVURLAsset(url: url)
        var info = Info()
        if let track = try? await asset.loadTracks(withMediaType: .video).first,
           let (size, transform) = try? await track.load(.naturalSize, .preferredTransform) {
            let r = CGRect(origin: .zero, size: size).applying(transform)
            if r.height > 0 { info.aspect = abs(r.width) / abs(r.height) }
        }
        if let d = try? await asset.load(.duration), d.seconds.isFinite, d.seconds > 0 { info.seconds = d.seconds }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 1120, height: 1120)
        info.image = try? await generator.image(at: .zero).image
        if info.image != nil || info.aspect != nil { cache.setObject(Box(info), forKey: key) }
        return info
    }

    /// "0:05", "1:02:03".
    static func clock(_ seconds: Double) -> String {
        let s = Int(seconds.rounded())
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }
}

/// The video playing in the chat's full-window viewer, so Space can play and pause it (the player registers itself).
package final class ViewerPlayback {
    package weak var player: AVPlayer?

    package init() {}

    /// Plays a paused video (from the start when it had ended) or pauses a playing one; false when there's none.
    @discardableResult
    package func toggle() -> Bool {
        guard let p = player, p.currentItem != nil else { return false }
        if p.rate != 0 {
            p.pause()
        } else {
            // An ended clip starts over; play only once the seek has landed (straight after it, it stays at the end).
            if let d = p.currentItem?.duration, d.isNumeric, p.currentTime().seconds >= d.seconds - 0.05 {
                p.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { [weak p] _ in
                    Task { @MainActor in p?.play() }
                }
            } else {
                p.play()
            }
        }
        return true
    }
}

private struct ViewerPlaybackKey: EnvironmentKey {
    static let defaultValue: ViewerPlayback? = nil
}

extension EnvironmentValues {
    /// Set inside the chat's full-window viewer: its video player registers there for Space.
    var viewerPlayback: ViewerPlayback? {
        get { self[ViewerPlaybackKey.self] }
        set { self[ViewerPlaybackKey.self] = newValue }
    }
}
