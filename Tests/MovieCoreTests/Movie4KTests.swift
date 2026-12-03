import Foundation
@testable import MovieCore
import Testing

// MARK: 4K export

/// A film of two sequences (q1: shots 0–1, q2: shots 2–3), every shot with a chosen clip.
private func film() -> MovieProject {
    var m = MovieProject(targetSeconds: 60)
    m.sequences = [MovieSequence(id: "q1", title: "One"), MovieSequence(id: "q2", title: "Two")]
    m.scenes = [MovieScene(id: "a", heading: "A", sequence: "q1"), MovieScene(id: "b", heading: "B", sequence: "q2")]
    m.shots = [Shot(scene: "a", duration: 4), Shot(scene: "a", duration: 4),
               Shot(scene: "b", duration: 4), Shot(scene: "b", duration: 4)]
    for i in m.shots.indices {
        let take = Take(file: "shots/shot-\(i).mp4")
        m.shots[i].videos = [take]
        m.shots[i].selectedVideo = take.id
    }
    return m
}

private func upscale(_ m: inout MovieProject, shot i: Int, fast: Bool) {
    let take = m.shots[i].videos[0]
    m.shots[i].videos[0].upscaled = Take.Upscaled(file: Movie4K.file(for: take), fast: fast, width: 3840, height: 2216)
}

private func ids(_ pending: [(shot: UUID, take: UUID)], in m: MovieProject) -> [Int] {
    pending.map { p in m.shots.firstIndex { $0.id == p.shot }! }
}

@Test func the4KSizeKeepsTheShapeWithEvenSides() {
    // The upscaler's own rule (Upscale.targetSize, 4k, video): long edge 3840, both sides rounded to even.
    // 832×480: ×4.6154 → 3840 × 2215.4 → 2216 (1107.7 rounds to 1108, doubled).
    let wan = Movie4K.size(of: (832, 480))
    #expect(wan.width == 3840 && wan.height == 2216)
    let h3 = Movie4K.size(of: (1344, 768))
    #expect(h3.width == 3840 && h3.height == 2194)
    let tall = Movie4K.size(of: (480, 832))
    #expect(tall.width == 2216 && tall.height == 3840)
    let square = Movie4K.size(of: (640, 640))
    #expect(square.width == 3840 && square.height == 3840)
}

@Test func the4KSizeFallsBackWhenItIsNotBigger() {
    let already = Movie4K.size(of: (3840, 2160))
    #expect(already.width == 3840 && already.height == 2160)
    let bigger = Movie4K.size(of: (5000, 2000))
    #expect(bigger.width == 5000 && bigger.height == 2000)
    let none = Movie4K.size(of: (0, 0))
    #expect(none.width == 0 && none.height == 0)
}

@Test func the4KCopyIsSavedNextToItsTake() {
    #expect(Movie4K.file(for: Take(file: "shots/shot-ab12-cd34.mp4")) == "shots/shot-ab12-cd34-4k.mp4")
}

@Test func pendingTakesAreTheChosenClipsWithoutACopy() {
    var m = film()
    #expect(ids(Movie4K.pending(m, fast: true, sequence: nil), in: m) == [0, 1, 2, 3])
    upscale(&m, shot: 1, fast: true)
    upscale(&m, shot: 3, fast: false)
    #expect(ids(Movie4K.pending(m, fast: true, sequence: nil), in: m) == [0, 2], "copies already made are skipped")
    // A shot without a chosen clip has nothing to upscale.
    m.shots[0].selectedVideo = nil
    #expect(ids(Movie4K.pending(m, fast: true, sequence: nil), in: m) == [2])
}

@Test func aQualityExportRedoesFastCopies() {
    var m = film()
    upscale(&m, shot: 0, fast: true)
    upscale(&m, shot: 1, fast: false)
    #expect(ids(Movie4K.pending(m, fast: false, sequence: nil), in: m) == [0, 2, 3], "Fast copies are redone in Quality")
    #expect(ids(Movie4K.pending(m, fast: true, sequence: nil), in: m) == [2, 3], "a Fast export takes either")
}

@Test func pendingStaysInTheExportsSequence() {
    var m = film()
    upscale(&m, shot: 2, fast: true)
    #expect(ids(Movie4K.pending(m, fast: true, sequence: "q1"), in: m) == [0, 1])
    #expect(ids(Movie4K.pending(m, fast: true, sequence: "q2"), in: m) == [3])
    #expect(ids(Movie4K.pending(m, fast: false, sequence: "q2"), in: m) == [2, 3])
}

@Test func aCopyMissingOnDiskCountsAsPending() {
    var m = film()
    upscale(&m, shot: 0, fast: true)
    #expect(ids(Movie4K.pending(m, fast: true, sequence: "q1", exists: { _ in false }), in: m) == [0, 1])
    #expect(ids(Movie4K.pending(m, fast: true, sequence: "q1", exists: { _ in true }), in: m) == [1])
}

@Test func the4KMovieLaysOutTheCopiesInPlaceOfTheClips() {
    var m = film()
    upscale(&m, shot: 1, fast: true)
    let four = Movie4K.substituting(m)
    #expect(four.shots[1].selectedVideoFile == "shots/shot-1-4k.mp4")
    #expect(four.shots[0].selectedVideoFile == "shots/shot-0.mp4", "a clip without a copy stays")
    #expect(m.shots[1].selectedVideoFile == "shots/shot-1.mp4", "the movie itself is unchanged")
    let kept = Movie4K.substituting(m, exists: { _ in false })
    #expect(kept.shots[1].selectedVideoFile == "shots/shot-1.mp4", "a copy missing on disk isn't used")
}

@Test func oldTakesDecodeWithoutACopy() throws {
    let old = """
    {"id":"\(UUID().uuidString)","file":"shots/a.mp4","poster":"shots/a.png","seed":3,"date":"2026-11-01T00:00:00Z","fast":true}
    """
    let d = JSONDecoder()
    d.dateDecodingStrategy = .iso8601
    var take = try d.decode(Take.self, from: Data(old.utf8))
    #expect(take.upscaled == nil && take.fast == true)
    take.upscaled = Take.Upscaled(file: "shots/a-4k.mp4", fast: false, width: 3840, height: 2216)
    let e = JSONEncoder()
    e.dateEncodingStrategy = .iso8601
    #expect(try d.decode(Take.self, from: e.encode(take)) == take)
}
