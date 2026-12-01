import Foundation

/// A picture or video made in a chat: a file name in its files folder.
public struct ChatMadeFile: Sendable, Equatable, Hashable {
    public var name: String
    public var date: Date
    public var isVideo: Bool

    public init(name: String, date: Date, isVideo: Bool) {
        self.name = name
        self.date = date
        self.isVideo = isVideo
    }
}

extension ChatTranscript {
    static let madeVideoExtensions: Set<String> = ["mp4", "mov", "m4v", "webm"]
    static let madeAudioExtensions: Set<String> = ["wav", "mp3", "m4a", "aac", "flac", "ogg"]

    /// The pictures and videos made in it, on every branch, oldest first: a character chat's photos and videos (not
    /// voice notes), and a prompt chat's drafts (a video draft's clip, not the frames the model looked at). Never the
    /// user's attachments or a tool's screenshots. The welcome page's recent generations come from these.
    public var madeFiles: [ChatMadeFile] {
        var out: [ChatMadeFile] = []
        var seen = Set<String>()
        func add(_ name: String, _ date: Date) {
            let ext = (name as NSString).pathExtension.lowercased()
            guard !name.isEmpty, !Self.madeAudioExtensions.contains(ext), seen.insert(name).inserted else { return }
            out.append(ChatMadeFile(name: name, date: date, isVideo: Self.madeVideoExtensions.contains(ext)))
        }
        for t in nodes {
            for m in t.media ?? [] where m.status == .done && m.kind != "voice" {
                if let f = m.file { add(f, t.date) }
            }
            if promptChat == true, t.role == .tool {
                let clips = t.toolFiles ?? []
                for f in clips.isEmpty ? t.images : clips { add(f, t.date) }
            }
        }
        return out
    }
}
