import Foundation

/// A picture or clip made for a movie, named the way the viewer names it.
public struct MovieMade: Sendable, Equatable {
    public var take: Take
    public var title: String
    public var isVideo: Bool
}

extension MovieProject {
    /// Every picture and clip made for it: character sheets, place plates, shot keyframes and clips (not sounds or
    /// exports). The welcome page's recent generations come from these.
    public var made: [MovieMade] {
        var out: [MovieMade] = []
        for c in characters {
            out += c.sheets.map { MovieMade(take: $0, title: "\(c.name) sheet", isVideo: false) }
        }
        for l in locations {
            out += l.plates.map { MovieMade(take: $0, title: "\(l.name) plate", isVideo: false) }
        }
        for (i, s) in shots.enumerated() {
            out += s.keyframes.map { MovieMade(take: $0, title: "Shot \(i + 1) keyframe", isVideo: false) }
            out += s.videos.map { MovieMade(take: $0, title: "Shot \(i + 1)", isVideo: true) }
        }
        return out
    }
}
