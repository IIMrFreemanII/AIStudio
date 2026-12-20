import AppKit
import AVFoundation
import AVKit
import Foundation
import MetalGraphicsLib
import MovieCore

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// The edit page's preview (docs/metalgraphics-migration-plan.md, phase 5.7): the composed film (`MovieComposer`) in an
/// `AVPlayer`, shown by AVKit's `AVPlayerView` in a `NativeViewHost` the page's tree shows, with the line spoken at the
/// playhead over the picture. It is the page's `MediaPlayback`: play, pause and seeks go through it, on main.
///
/// While it plays, a timer on main (30 Hz, only while playing) tells `onTick`, which writes the playhead, the clock
/// and the subtitle into the page; paused, nothing runs. Also what the page keeps between mirrors: the timeline, the
/// codec, the zoom and the selected clip (the SwiftUI page's `@State`).
final class MovieEditPlayback: MediaPlayback, @unchecked Sendable {
    nonisolated(unsafe) static let shared = MovieEditPlayback()

    let player = AVPlayer()
    /// The timeline the composition was built from (nil until the first build).
    var timeline: MovieTimeline?
    /// The movie it was built for.
    var movieID: UUID?
    /// The page's state between mirrors.
    var codec: MovieComposer.Codec = .h264
    var zoom: Double = 90
    var selected: UUID?
    var buildError: String?
    var building: Task<Void, Never>?
    /// The playhead, as the page shows it (kept across rebuilds).
    var position: Double = 0
    /// Told on main as the film plays, and once when it stops.
    var onTick: (() -> Void)?

    private var timer: Timer?
    nonisolated(unsafe) private var hostView: AVPlayerView?
    nonisolated(unsafe) private var subtitleField: NSTextField?
    private var shownSubtitle = ""

    /// The view the page's tree shows, made once on main.
    @MainActor lazy var host: NativeViewHost = {
        let view = AVPlayerView()
        view.player = self.player
        view.controlsStyle = .none
        view.videoGravity = .resizeAspect
        let field = NSTextField(labelWithString: "")
        field.font = NSFont.systemFont(ofSize: 15, weight: .semibold)
        field.textColor = .white // design: subtitles over the film, as players draw them
        field.alignment = .center
        field.maximumNumberOfLines = 2
        field.lineBreakMode = .byWordWrapping
        let shadow = NSShadow()
        shadow.shadowColor = .black // design: subtitles over the film, as players draw them
        shadow.shadowBlurRadius = 3
        field.shadow = shadow
        field.translatesAutoresizingMaskIntoConstraints = false
        if let overlay = view.contentOverlayView {
            overlay.addSubview(field)
            NSLayoutConstraint.activate([
                field.centerXAnchor.constraint(equalTo: overlay.centerXAnchor),
                field.bottomAnchor.constraint(equalTo: overlay.bottomAnchor, constant: -18),
                field.leadingAnchor.constraint(greaterThanOrEqualTo: overlay.leadingAnchor, constant: 24),
                field.trailingAnchor.constraint(lessThanOrEqualTo: overlay.trailingAnchor, constant: -24),
            ])
        }
        self.hostView = view
        self.subtitleField = field
        return NativeViewHost(view, label: "Edit preview", scrolling: .ui, idealSize: CGSize(width: 640, height: 360))
    }()

    /// The film is built and can play.
    var hasItem: Bool { self.player.currentItem != nil }

    // MARK: MediaPlayback

    var duration: Double {
        if let t = self.timeline { return t.duration }
        let d = self.player.currentItem?.duration.seconds ?? 0
        return d.isFinite ? d : 0
    }

    var currentTime: Double {
        get {
            let t = self.player.currentTime().seconds
            return t.isFinite ? t : self.position
        }
        set { self.seek(newValue) }
    }

    var isPlaying: Bool { self.player.timeControlStatus == .playing || self.player.rate != 0 }

    var volume: Float {
        get { self.player.volume }
        set { self.player.volume = newValue }
    }

    func play() {
        guard self.hasItem, !self.isPlaying else { return }
        // At the end: from the start again.
        if self.position >= self.duration - 0.05 { self.seek(0) }
        self.player.play()
        self.startClock()
        self.onTick?()
    }

    func pause() {
        guard self.hasItem else { return }
        self.player.pause()
        self.stopClock()
        self.onTick?()
    }

    func toggle() { if self.isPlaying { self.pause() } else { self.play() } }

    /// Moves the playhead to `seconds`, exactly.
    func seek(_ seconds: Double) {
        let t = min(max(seconds, 0), max(self.duration, 0))
        self.position = t
        if self.hasItem {
            self.player.seek(to: CMTime(seconds: t, preferredTimescale: 9600), toleranceBefore: .zero, toleranceAfter: .zero)
        }
        self.onTick?()
    }

    // MARK: Building

    /// Plays `item` (nil: nothing), at the playhead as it was.
    @MainActor func install(_ item: AVPlayerItem?) {
        self.player.pause()
        self.stopClock()
        self.player.replaceCurrentItem(with: item)
        if item != nil {
            let at = min(self.position, max(0, self.duration - 0.05))
            self.position = at
            self.player.seek(to: CMTime(seconds: at, preferredTimescale: 9600), toleranceBefore: .zero, toleranceAfter: .zero)
        }
        self.onTick?()
    }

    /// Stops and forgets the film (another movie in front, the page gone for good).
    @MainActor func reset() {
        self.building?.cancel()
        self.building = nil
        self.install(nil)
        self.timeline = nil
        self.movieID = nil
        self.selected = nil
        self.buildError = nil
        self.position = 0
        self.setSubtitle(nil)
    }

    // MARK: The clock

    private func startClock() {
        self.stopClock()
        let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            guard let self else { return }
            let t = self.player.currentTime().seconds
            if t.isFinite { self.position = t }
            if !self.isPlaying { self.stopClock() }
            self.onTick?()
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func stopClock() {
        self.timer?.invalidate()
        self.timer = nil
    }

    /// The line spoken at the playhead (the subtitles are in order: binary search), or nil.
    func subtitle(at position: Double) -> String? {
        guard let subs = self.timeline?.subtitles, !subs.isEmpty else { return nil }
        var lo = 0, hi = subs.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if subs[mid].start <= position { lo = mid + 1 } else { hi = mid }
        }
        var i = lo - 1
        while i >= 0, i >= lo - 3 {
            if position < subs[i].end { return subs[i].shown }
            i -= 1
        }
        return nil
    }

    /// Shows `text` over the picture (only when it changes).
    func setSubtitle(_ text: String?) {
        let text = text ?? ""
        guard text != self.shownSubtitle else { return }
        self.shownSubtitle = text
        self.subtitleField?.stringValue = text
    }

    /// "1:05.2", "1:02:05.2".
    static func clock(_ s: Double) -> String {
        let s = max(s.isFinite ? s : 0, 0)
        let sec = s.truncatingRemainder(dividingBy: 60)
        if s >= 3600 { return String(format: "%d:%02d:%04.1f", Int(s) / 3600, Int(s) / 60 % 60, sec) }
        return String(format: "%d:%04.1f", Int(s) / 60, sec)
    }
}
