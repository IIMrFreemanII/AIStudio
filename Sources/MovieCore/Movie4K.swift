import Foundation

/// The 4K export: the film rendered at 4K from SeedVR2-upscaled copies of its chosen clips. These are the pure parts
/// (the size, which clips still need upscaling, the movie to lay out); the app runs the upscaling.
public enum Movie4K {
    /// The long edge of a 4K clip: the upscaler's own limit for video (`Upscale.videoMaxLong`, which MovieCore can't
    /// import: a test elsewhere checks both give the same sizes).
    public static let longEdge = 3840

    /// A clip's size at 4K: the long edge 3840, the short edge in proportion, both rounded to even numbers; the clip's
    /// own size when that isn't bigger.
    public static func size(of videoSize: (width: Int, height: Int)) -> (width: Int, height: Int) {
        let (width, height) = videoSize
        guard width > 0, height > 0 else { return videoSize }
        let scale = Double(longEdge) / Double(max(width, height))
        func even(_ v: Double) -> Int { max(2, Int((v / 2).rounded()) * 2) }
        let w = even(Double(width) * scale), h = even(Double(height) * scale)
        guard w * h > width * height, w >= width, h >= height else { return videoSize }
        return (w, h)
    }

    /// Where a take's 4K copy goes: next to it, `<stem>-4k.mp4`.
    public static func file(for take: Take) -> String {
        (take.file as NSString).deletingPathExtension + "-4k.mp4"
    }

    /// Whether a chosen take already has the 4K copy an export in `fast` mode wants: a Quality export wants Quality
    /// copies (a Fast copy won't do); a Fast export takes either. `exists` says whether a file is on disk.
    static func isReady(_ take: Take, fast: Bool, exists: (String) -> Bool) -> Bool {
        guard let up = take.upscaled, exists(up.file) else { return false }
        return fast || !up.fast
    }

    /// The chosen clips of the export's range (the film, or one sequence) that need upscaling: those with no 4K copy,
    /// and for a Quality export those whose copy was made in Fast. In film order.
    public static func pending(_ movie: MovieProject, fast: Bool, sequence: String?,
                               exists: (String) -> Bool = { _ in true }) -> [(shot: UUID, take: UUID)] {
        movie.shots(inSequence: sequence).compactMap { shot in
            guard let take = shot.selectedVideoTake, !isReady(take, fast: fast, exists: exists) else { return nil }
            return (shot.id, take.id)
        }
    }

    /// The movie with each chosen clip's 4K copy in place of the clip (the ones that have one), to lay out and
    /// compose a 4K export; the other clips stay and the composer scales them up.
    public static func substituting(_ movie: MovieProject, exists: (String) -> Bool = { _ in true }) -> MovieProject {
        var m = movie
        for i in m.shots.indices {
            guard let j = m.shots[i].videos.firstIndex(where: { $0.id == m.shots[i].selectedVideo }),
                  let up = m.shots[i].videos[j].upscaled, exists(up.file) else { continue }
            m.shots[i].videos[j].file = up.file
        }
        return m
    }
}
