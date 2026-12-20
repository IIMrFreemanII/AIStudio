import AppKit
import Foundation
import MetalGraphicsLib
import MetalGraphicsTesting
@testable import MGStudios
import MGSurfaces
import XCTest

/// The edit's timeline element, headless: its size, what a click, a drag of a clip and a drag of its edge report (one
/// call each, on release), the ruler's seek, that the playhead redraws and then nothing does; and the Shots and Edit
/// pages as the bridge fills them.
@MainActor
final class MovieTimelineTests: XCTestCase {
    private static let a = "6F1C1D4E-2B0A-4C1E-9E61-1D9A0A9C0201"
    private static let b = "6F1C1D4E-2B0A-4C1E-9E61-1D9A0A9C0202"
    private static let c = "6F1C1D4E-2B0A-4C1E-9E61-1D9A0A9C0203"

    /// Three clips of 3, 4 and 3 s (the second trimmed 0.5 s at its start, from a 5 s file, starting with a crossfade),
    /// a line and two pieces of music that overlap.
    private func content() -> MovieTimelineContent {
        MovieTimelineContent(
            clips: [
                MovieTimelineClip(id: Self.a, number: 1, start: 0, duration: 3, sourceDuration: 3, trimStart: 0, trimEnd: 0,
                                  transition: "cut", poster: ""),
                MovieTimelineClip(id: Self.b, number: 2, start: 3, duration: 4, sourceDuration: 5, trimStart: 0.5, trimEnd: 0.5,
                                  transition: "crossfade", poster: ""),
                MovieTimelineClip(id: Self.c, number: 3, start: 7, duration: 3, sourceDuration: 3, trimStart: 0, trimEnd: 0,
                                  transition: "fadeToBlack", poster: ""),
            ],
            sounds: [
                MovieTimelineSound(id: "line-1", kind: "dialogue", track: 0, start: 1, duration: 2.5, label: "Mara: Hold the lamp"),
                MovieTimelineSound(id: "music-1", kind: "music", track: 0, start: 0, duration: 7, label: "Storm theme"),
                MovieTimelineSound(id: "music-2", kind: "music", track: 1, start: 6, duration: 4, label: "Dawn"),
            ],
            duration: 10)
    }

    /// The element alone, filled, settled.
    private func harness(width: Float = 1000) -> (UIHarness, MovieTimelineView) {
        let t = MovieTimelineView()
        let h = UIHarness(size: float2(width, 180)) { t }
        h.settle()
        t.setContent(self.content(), h.context)
        t.setZoom(90, h.context)
        h.settle()
        return (h, t)
    }

    /// A point on the lane at `seconds`, in the window.
    private func lane(_ t: MovieTimelineView, _ seconds: Double) -> float2 {
        t.hitPosition + float2(Float(seconds * 90), MovieTimelineMetrics.laneTop + MovieTimelineMetrics.laneHeight * 0.5)
    }

    func testItIsAsWideAsTheFilmAndAsTallAsItsSoundRows() {
        let (h, t) = self.harness()
        let m = MovieTimelineMetrics.self
        // 10 s at 90 points a second, and room past the end; a line row and two music rows (they overlap).
        XCTAssertEqual(t.hitSize.x, 10 * 90 + m.tail)
        XCTAssertEqual(t.hitSize.y, m.laneTop + m.laneHeight + m.soundGap + 3 * (m.soundHeight + m.soundSpacing) + m.bottom)
        t.setZoom(30, h.context)
        h.settle()
        XCTAssertEqual(t.hitSize.x, 10 * 30 + m.tail)
        t.setMinWidth(900, h.context)
        h.settle()
        XCTAssertEqual(t.hitSize.x, 900, "at least as wide as its scroll view")
    }

    func testAClickSelectsAClipAndADoubleClickOpensIt() {
        let (h, t) = self.harness()
        var selected: [String] = [], opened: [String] = []
        t.onSelect = { selected.append($0) }
        t.onOpen = { opened.append($0) }
        h.click(at: self.lane(t, 5))
        XCTAssertEqual(selected, [Self.b])
        h.doubleClick(at: self.lane(t, 8.5))
        XCTAssertEqual(opened, [Self.c])
    }

    func testDraggingAClipMovesItOnceItIsLetGo() {
        let (h, t) = self.harness()
        var moves: [[String]] = []
        t.onMove = { moves.append([$0, $1]) }
        // Shot 1 from its middle to past shot 2's middle: before shot 3.
        h.mouseDown(at: self.lane(t, 1.5))
        for x in stride(from: 1.5, through: 7.0, by: 0.5) {
            h.mouseDrag(to: self.lane(t, x))
            h.step()
        }
        XCTAssertEqual(moves.count, 0, "nothing moves while it is dragged")
        h.mouseUp(at: self.lane(t, 7))
        h.step()
        XCTAssertEqual(moves, [[Self.a, Self.c]])
        // Past the last clip: to the end.
        h.drag(from: self.lane(t, 1.5), to: self.lane(t, 10.2), steps: 8)
        h.step()
        XCTAssertEqual(moves.last, [Self.a, ""])
        // Dropped where it was: nothing.
        h.drag(from: self.lane(t, 4.5), to: self.lane(t, 5.2), steps: 4)
        h.step()
        XCTAssertEqual(moves.count, 2)
    }

    func testDraggingAnEdgeTrimsOnceWithinWhatTheClipHas() {
        let (h, t) = self.harness()
        var trims: [[Double]] = []
        var ids: [String] = []
        t.onTrim = { id, s, e in ids.append(id); trims.append([s, e]) }
        // Shot 2's right edge (at 7 s) half a second in: 0.5 more off its end.
        let edge = self.lane(t, 7) - float2(2, 0)
        h.mouseDown(at: edge)
        h.mouseDrag(to: edge - float2(20, 0))
        h.step()
        h.mouseDrag(to: edge - float2(45, 0))
        h.step()
        XCTAssertTrue(trims.isEmpty, "nothing is trimmed while the edge is dragged")
        h.mouseUp(at: edge - float2(45, 0))
        XCTAssertEqual(ids, [Self.b])
        XCTAssertEqual(trims.last, [0.5, 1.0])
        // Its left edge far left: it gives back only the 0.5 s trimmed off its start.
        let left = self.lane(t, 3) + float2(2, 0)
        h.drag(from: left, to: left - float2(400, 0), steps: 6)
        XCTAssertEqual(trims.last, [0, 0.5])
        // Its right edge far left: it keeps half a second.
        h.drag(from: edge, to: edge - float2(900, 0), steps: 6)
        XCTAssertEqual(trims.last, [0.5, 4.0], "4 s plays: 3.5 more off its end leaves the shortest clip")
    }

    func testTheRulerSeeks() {
        let (h, t) = self.harness()
        var seeks: [Double] = []
        t.onSeek = { seeks.append($0) }
        h.click(at: t.hitPosition + float2(450, 8))
        XCTAssertEqual(seeks.first ?? -1, 5, accuracy: 0.01)
        h.drag(from: t.hitPosition + float2(450, 8), to: t.hitPosition + float2(995, 8), steps: 4)
        XCTAssertEqual(seeks.last ?? -1, 10, accuracy: 0.01, "a drag scrubs, no further than the film")
    }

    func testThePlayheadRedrawsAndThenNothingDoes() {
        let (h, t) = self.harness()
        h.settle()
        let before = h.renders
        t.setPosition(2.5, h.context)
        h.step()
        XCTAssertEqual(h.renders, before + 1, "a new playhead is one frame drawn")
        t.setPosition(2.5, h.context)
        h.settle()
        let settled = h.renders
        h.step(frames: 30)
        XCTAssertEqual(h.renders, settled, "idle: nothing draws")
    }

    func testTheTimelineLooksAsRecorded() {
        let (h, t) = self.harness(width: 1000)
        t.setSelected(Self.b, h.context)
        t.setPosition(4.2, h.context)
        h.context.setTheme(.light)
        defer { h.context.setTheme(.light) }
        h.settle()
        assertSnapshot(h.snapshot(), named: "movie-timeline-light", testCase: self)
        h.context.setTheme(.dark)
        h.settle()
        assertSnapshot(h.snapshot(), named: "movie-timeline-dark", testCase: self)
    }

    // MARK: The pages

    /// The Edit page as the bridge fills it: the timeline built, the second clip selected, no film to preview (no
    /// files in a test).
    private func editStore() -> MoviesStore {
        let store = MoviesStore()
        let ws = store.workspace
        ws.shown = true
        ws.stage = "edit"
        ws.pageTitle = "Edit"
        ws.pageSubtitle = "Drag clips to reorder, drag their edges to trim, choose how each starts. Then export the film."
        ws.export = MovieButton("Export…", enabled: true, help: "Writes the film as an MP4 (on this Mac, free)", prominent: true)
        ws.export4K = true
        ws.approveEdit = MovieButton("Approve Edit", enabled: false, help: "Every sequence's sound must be approved first")
        ws.previewHeight = 260
        ws.timelineShown = true
        ws.timeline = self.content()
        ws.selectedClip = Self.b
        ws.position = 4.2
        ws.clock = "0:04.2 / 0:10.0"
        ws.missing = "1 shots have no clip"
        ws.inspectorShown = true
        ws.inspectorTitle = "Shot 2"
        ws.transition = "crossfade"
        ws.transitionTitle = "Crossfade"
        ws.trimStart = 0.5
        ws.trimEnd = 0.5
        ws.playsText = "plays 4 s of 5 s"
        store.setList("inspector", ["inspector:\(Self.b)|4.00|4.00"])
        return store
    }

    /// The Shots page: one scene, two shots, the first with a clip, the second still on its keyframe.
    private func clipsStore() -> MoviesStore {
        let store = MoviesStore()
        let ws = store.workspace
        ws.shown = true
        ws.stage = "video"
        ws.pageTitle = "Shots"
        ws.pageSubtitle = "1 of 2 shots have a MiniMax H3 clip, with its own sound."
        ws.makeClips = MovieButton("Make Missing Clips…", enabled: true, help: "One clip for each shot without one", prominent: true)
        ws.videoEngine = "minimax-h3"
        ws.videoEngineTitle = "MiniMax H3 (with sound)"
        ws.clipSpeed = "fast"
        ws.approveClips = MovieButton("Approve Shots", enabled: false, help: "Every shot needs a chosen clip first", prominent: true)
        ws.pageWidth = 700
        ws.cardWidth = MovieMetrics.grid(700).card
        ws.clipHeight = ((ws.cardWidth - 24) / (16.0 / 9.0)).rounded()
        let group = MovieGroupItem(id: "group:s1")
        group.heading = "EXT. LIGHTHOUSE – NIGHT"
        let one = MovieShotItem(id: Self.a)
        one.number = 1
        one.info = "WS · slow push · 3 s"
        one.clip = "/nonexistent/shot-1.mp4"
        one.mode = "Fast"
        one.modeHelp = "Made in MiniMax H3's Fast mode (Turbo LoRA, 8 steps)"
        one.qualityShown = true
        one.motionPrompt = "Waves crash against the rocks; the lamp turns."
        one.starts = "From its keyframe"
        let two = MovieShotItem(id: Self.b)
        two.number = 2
        two.info = "MCU · 4 s"
        two.motionPrompt = "Mara lifts the lamp."
        two.starts = "From shot 1's last frame to its keyframe"
        two.fromClip = true
        two.lipSync = "lip-synced"
        store.setItems([("shot:" + Self.a, one), ("shot:" + Self.b, two)])
        store.setList("groups", ["group:s1"], items: [("group:s1", group)])
        store.setList("group:s1.rows", ["row:shot:\(Self.a)|shot:\(Self.b)"])
        return store
    }

    private func texts(_ h: UIHarness) -> [String] { (h.all(Text.self) + h.overlayAll(Text.self)).filter(\.mounted).map(\.text) }

    func testTheEditPageShowsTheTimelineAndTheSelectedClip() {
        let store = self.editStore()
        let h = UIHarness(size: float2(1000, 720)) { MovieEditPage(store: store) }
        h.settle()
        let shown = self.texts(h)
        for text in ["Edit", "Export…", "Approve Edit", "0:04.2 / 0:10.0", "1 shots have no clip", "Burn In Subtitles",
                     "Speaker Names in .srt", "Shot 2", "Starts with", "Trim start", "Trim end", "plays 4 s of 5 s"] {
            XCTAssertTrue(shown.contains(text), "shows \(text)")
        }
        let timeline = h.all(MovieTimelineView.self).first { $0.mounted }
        XCTAssertEqual(timeline?.content.clips.count, 3)
        XCTAssertEqual(timeline?.selected, Self.b)
        XCTAssertEqual(timeline?.position, 4.2)
        XCTAssertNotNil(store.frame("movie-timeline"))
        XCTAssertNotNil(store.frame("movie-timeline-lane"))
        XCTAssertNotNil(store.frame("movie-export"))
    }

    func testTheEditPageLooksAsRecorded() {
        let store = self.editStore()
        let h = UIHarness(size: float2(1000, 720)) { MovieEditPage(store: store) }
        h.context.setTheme(.light)
        defer { h.context.setTheme(.light) }
        h.settle()
        assertSnapshot(h.snapshot(), named: "movie-edit-light", testCase: self)
        h.context.setTheme(.dark)
        h.settle()
        assertSnapshot(h.snapshot(), named: "movie-edit-dark", testCase: self)
    }

    func testTheShotsPageShowsTheClips() {
        let store = self.clipsStore()
        var asked: [MoviesAction] = []
        let done = expectation(description: "actions")
        done.expectedFulfillmentCount = 2
        store.setActions(perform: { asked.append($0); done.fulfill() })
        let h = UIHarness(size: float2(1000, 720)) { MovieClipsPage(store: store) }
        h.settle()
        let shown = self.texts(h)
        for text in ["Shots", "Make Missing Clips…", "Final Render in Quality…", "Approve Shots", "EXT. LIGHTHOUSE – NIGHT",
                     "WS · slow push · 3 s", "Fast", "Quality", "No clip yet", "From shot 1's last frame to its keyframe", "lip-synced"] {
            XCTAssertTrue(shown.contains(text), "shows \(text)")
        }
        XCTAssertFalse(shown.contains("Lip-sync"), "MiniMax H3 speaks its own lines")
        XCTAssertEqual(h.all(MovieClipCard.self).filter(\.mounted).count, 2)
        XCTAssertNotNil(store.frame("movie-clip:" + Self.a))
        h.all(MovieClipCard.self).first { $0.mounted && $0.item.number == 1 }?.play()
        (h.all(Text.self).filter(\.mounted).last { $0.text == "Make Missing Clips…" }?.nearestAncestor(Button.self))?.action?()
        wait(for: [done], timeout: 2)
        XCTAssertEqual(asked, [.playClip(Self.a), .press("makeClips")])
    }

    func testTheShotsPageLooksAsRecorded() {
        let store = self.clipsStore()
        let h = UIHarness(size: float2(1000, 720)) { MovieClipsPage(store: store) }
        h.context.setTheme(.light)
        defer { h.context.setTheme(.light) }
        h.settle()
        assertSnapshot(h.snapshot(), named: "movie-shots-light", testCase: self)
        h.context.setTheme(.dark)
        h.settle()
        assertSnapshot(h.snapshot(), named: "movie-shots-dark", testCase: self)
    }
}
