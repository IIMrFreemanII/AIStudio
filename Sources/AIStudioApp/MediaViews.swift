import MLXDiffusionCore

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
