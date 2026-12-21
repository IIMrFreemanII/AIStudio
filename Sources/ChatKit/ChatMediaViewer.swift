import AppKit
import AVFoundation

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
