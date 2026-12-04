import AVFoundation
import AVKit
import MGDesign
import MLXDiffusionCore
import NodesStandard
import SwiftUI
import UniformTypeIdentifiers
import Viewer3D
import StudioUI

/// Plays a video or audio result in the canvas.
struct MediaCanvas: View {
    let url: URL
    let kind: MediaKind

    var body: some View {
        switch kind {
        case .video: VideoResultView(url: url)
        case .audio: AudioResultView(url: url)
        case .model3d: Model3DView(url: url)
        case .image: EmptyView()
        }
    }
}

struct VideoResultView: View {
    let url: URL
    @State private var player: AVPlayer?

    var body: some View {
        VideoPlayer(player: player)
            .clipShape(RoundedRectangle(cornerRadius: 4))
            .shadow(color: .black.opacity(0.25), radius: 12, y: 4)
            .padding(24)
            .task(id: url) {
                let p = AVPlayer(url: url)
                p.actionAtItemEnd = .none
                player = p
            }
            .onDisappear { player?.pause() }
    }
}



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
