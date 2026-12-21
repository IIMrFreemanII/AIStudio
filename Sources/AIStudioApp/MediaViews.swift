import AVFoundation
import AVKit
import MGDesign
import MLXDiffusionCore
import NodesStandard
import SwiftUI
import UniformTypeIdentifiers
import StudioUI

/// A small waveform thumbnail for history rows.
struct AudioThumb: View {
    let url: URL
    @State private var peaks: [Float] = []

    var body: some View {
        Rectangle().fill(MG.fill)
            .overlay { Waveform(peaks: peaks).padding(6) }
            .task(id: url) { peaks = await MediaIO.waveform(url, buckets: 24) }
    }
}

extension CatalogEntry.Kind {
    var symbol: String {
        switch self {
        case .image: return "photo"
        case .video: return "film"
        case .music: return "music.note"
        case .speech: return "waveform"
        case .sound: return "speaker.wave.2"
        }
    }
}
