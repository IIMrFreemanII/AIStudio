import AVFoundation
import CoreGraphics
import Foundation
import ImageIO

/// Pictures of a file for the model: an image, or frames of a clip.
package enum MediaFrames {
    package static func isVideo(_ url: URL) -> Bool { ["mp4", "mov", "m4v"].contains(url.pathExtension.lowercased()) }

    package static func image(_ url: URL) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }

    /// Where a clip is sampled for a model to judge: the first frame, two in the middle and the last one, so a motion
    /// that happens early (a head turn in the first few frames) shows as a change instead of four alike frames.
    package static let judgeFractions: [Double] = [0, 0.33, 0.67, 0.98]
    package static let judgeFractionsText = "the first frame, 33 %, 67 % and the end"

    package static func video(_ url: URL, at fractions: [Double]) async -> [CGImage] {
        let asset = AVURLAsset(url: url)
        guard let duration = try? await asset.load(.duration), duration.seconds > 0 else { return [] }
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 1024, height: 1024)
        var out: [CGImage] = []
        for f in fractions {
            let t = CMTime(seconds: duration.seconds * f, preferredTimescale: 600)
            if let img = try? await gen.image(at: t).image { out.append(img) }
        }
        return out
    }
}
