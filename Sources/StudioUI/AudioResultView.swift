import AVFoundation
import AVKit
import MGDesign
import MLXDiffusionCore
import SwiftUI

/// Waveform with a playhead; click or drag on the waveform to seek, the button (or Space) plays or pauses.
package struct AudioResultView: View {
    /// Where preview nodes write (NodesStandard's `previewDirectory`): those play right away.
    static let previewDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("AIStudio-previews")
    let url: URL
    package init(url: URL) { self.url = url }
    @State private var peaks: [Float] = []
    @State private var player: AVAudioPlayer?
    @State private var position: Double = 0
    @State private var playing = false
    @State private var duration: Double = 0
    private let timer = Timer.publish(every: 1.0 / 30, on: .main, in: .common).autoconnect()

    package var body: some View {
        VStack(spacing: 16) {
            Spacer()
            GeometryReader { geo in
                Waveform(peaks: peaks, progress: duration > 0 ? position / duration : 0)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0)
                        .onChanged { v in seek(to: v.location.x / max(geo.size.width, 1)) })
            }
            .frame(height: 160)
            .padding(.horizontal, 32)
            HStack(spacing: 16) {
                Button { toggle() } label: {
                    Image(systemName: playing ? "pause.circle.fill" : "play.circle.fill").font(.system(size: 44))
                        .foregroundStyle(MG.accent)
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.space, modifiers: [])
                Text("\(format(position)) / \(format(duration))").font(.mgTitle3.monospacedDigit()).foregroundStyle(MG.secondaryLabel)
            }
            Text(url.lastPathComponent).font(.mgSubheadline).foregroundStyle(MG.tertiaryLabel)
            Spacer()
        }
        .task(id: url) {
            player?.stop()
            playing = false
            position = 0
            player = try? AVAudioPlayer(contentsOf: url)
            player?.prepareToPlay()
            duration = player?.duration ?? 0
            // Previews (voice samples, PreviewAudio nodes) play right away.
            if url.standardizedFileURL.path.hasPrefix(Self.previewDirectory.standardizedFileURL.path) {
                player?.play()
                playing = player != nil
            }
            peaks = await MediaIO.waveform(url, buckets: 240)
        }
        .onReceive(timer) { _ in
            guard let player else { return }
            position = player.currentTime
            if playing && !player.isPlaying { playing = false }
        }
        .onDisappear { player?.stop() }
    }

    func toggle() {
        guard let player else { return }
        if player.isPlaying { player.pause(); playing = false } else { player.play(); playing = true }
    }

    func seek(to fraction: CGFloat) {
        guard let player else { return }
        player.currentTime = Double(min(max(fraction, 0), 1)) * player.duration
        position = player.currentTime
    }

    func format(_ s: Double) -> String { String(format: "%d:%04.1f", Int(s) / 60, s.truncatingRemainder(dividingBy: 60)) }
}
