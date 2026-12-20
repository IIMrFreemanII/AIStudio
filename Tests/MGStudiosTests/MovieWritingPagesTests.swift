import AppKit
import Foundation
import MetalGraphicsLib
import MetalGraphicsTesting
@testable import MGStudios
import MGSurfaces
import XCTest

/// The movie's writing pages, headless: Story, Script and Shot List, from `MoviesStore`'s models and lists as the app's
/// bridge fills them, what their fields write, what their buttons ask, and the frames the Studio agent points at.
@MainActor
final class MovieWritingPagesTests: XCTestCase {
    private static let shotA = "6F1C1D4E-2B0A-4C1E-9E61-1D9A0A9C0201"
    private static let shotB = "6F1C1D4E-2B0A-4C1E-9E61-1D9A0A9C0202"
    private static let line = "6F1C1D4E-2B0A-4C1E-9E61-1D9A0A9C0301"

    /// A flat-colour picture, as a keyframe.
    private static func picture(_ hue: CGFloat) -> NSImage {
        NSImage(size: NSSize(width: 160, height: 90), flipped: false) { r in
            NSColor(hue: hue, saturation: 0.45, brightness: 0.8, alpha: 1).setFill() // design: a stand-in picture
            r.fill()
            return true
        }
    }

    private func choices(_ pairs: [(String, String)], _ chosen: String) -> [MovieChoice] {
        pairs.map { MovieChoice(id: $0.0, title: $0.1, checked: $0.0 == chosen) }
    }

    // MARK: Stores as the bridge fills them

    private func storyStore() -> MoviesStore {
        let store = MoviesStore()
        let ws = store.workspace
        ws.stage = "story"
        ws.pageTitle = "Story"
        ws.pageSubtitle = "2 characters · 1 places · 1 sequences · 2 scenes · 0:40 of 1:00"
        ws.rewriteStory = MovieButton("Rewrite Story…", help: "Writes a new bible and outline")
        ws.approveStory = MovieButton("Approve Story", help: "Locks the story in", prominent: true)
        ws.premise = "A keeper's daughter keeps the lamp burning through the storm."
        ws.tone = "Hushed, tense"
        ws.theme = "Low strings, a rising horn"
        ws.narratorAddable = true
        let mara = MovieCharacterItem(id: "mara")
        mara.name = "Mara"
        mara.role = "lead"
        mara.goal = "Keep the lamp lit"
        mara.look = "Twelve, oilskin coat, red scarf"
        let narrator = MovieCharacterItem(id: "narrator")
        narrator.name = "Narrator"
        narrator.narrator = true
        store.setList("characters", ["char:mara", "char:narrator"], items: [("char:mara", mara), ("char:narrator", narrator)])
        let place = MoviePlaceItem(id: "lighthouse")
        place.name = "Lighthouse"
        place.look = "White tower, black rocks, sea spray"
        store.setList("places", ["place:lighthouse"], items: [("place:lighthouse", place)])
        let q = MovieSequenceItem(id: "seq:q1")
        q.header = "ACT 1 · SEQUENCE 1"
        q.title = "The storm comes"
        q.summary = "The lamp fails as the storm breaks"
        q.total = "0:40"
        let s1 = MovieSceneItem(id: "scene:s1")
        s1.code = "S1"
        s1.heading = "EXT. LIGHTHOUSE – DUSK"
        s1.beat = "Mara climbs to the lamp"
        s1.seconds = 20
        s1.secondsText = "0:20"
        s1.cast = "Mara"
        s1.location = "lighthouse"
        s1.locationTitle = "Lighthouse"
        s1.locationChoices = self.choices([("", "No place"), ("lighthouse", "Lighthouse")], "lighthouse")
        store.setList("sequences", ["seq:q1"], items: [("seq:q1", q)])
        store.setList("seq:q1.scenes", ["scene:s1"], items: [("scene:s1", s1)])
        return store
    }

    private func scriptStore() -> MoviesStore {
        let store = MoviesStore()
        let ws = store.workspace
        ws.stage = "script"
        ws.pageTitle = "Script"
        ws.pageSubtitle = "1 of 2 scenes written. Each is written from the outline, with the scenes before it."
        ws.critique = true
        ws.writeScript = MovieButton("Rewrite All…", help: "Writes every scene in order")
        ws.approveScript = MovieButton("Approve Script", enabled: false, help: "Every scene needs writing first", prominent: true)
        ws.logline = "A girl keeps a lighthouse lit through the storm of the century."
        ws.canAddLine = true
        let q = MovieSequenceItem(id: "seq:q1")
        q.header = "SEQUENCE 1 · ACT 1"
        q.title = "The storm comes"
        q.notes = "Tighten the climb; the second line repeats the first."
        let s1 = MovieSceneItem(id: "scene:s1")
        s1.code = "S1"
        s1.heading = "EXT. LIGHTHOUSE – DUSK"
        s1.beat = "Mara climbs to the lamp"
        s1.written = true
        s1.summary = "Mara climbs as the wind rises"
        s1.action = "Rain lashes the gallery. MARA hauls herself up the last rungs."
        s1.mood = "low strings, slow"
        s1.sequence = "q1"
        s1.sequenceTitle = "Sequence 1"
        s1.sequenceChoices = self.choices([("q1", "Sequence 1"), ("q2", "Sequence 2")], "q1")
        let s2 = MovieSceneItem(id: "scene:s2")
        s2.code = "S2"
        s2.heading = "INT. LAMP ROOM – NIGHT"
        s2.written = false
        s2.sequence = "q1"
        s2.sequenceTitle = "Sequence 1"
        s2.sequenceChoices = self.choices([("q1", "Sequence 1"), ("q2", "Sequence 2")], "q1")
        let l = MovieLineItem(id: "line:s1:\(Self.line)")
        l.scene = "s1"
        l.character = "mara"
        l.characterTitle = "Mara"
        l.characterChoices = self.choices([("mara", "Mara"), ("narrator", "Narrator")], "mara")
        l.text = "Not tonight. Not ever."
        l.delivery = "through her teeth"
        store.setList("script", ["seq:q1", "scene:s1", "scene:s2"], items: [("seq:q1", q), ("scene:s1", s1), ("scene:s2", s2)])
        store.setList("scene:s1.lines", ["line:s1:\(Self.line)"], items: [("line:s1:\(Self.line)", l)])
        store.setList("scene:s2.lines", [])
        return store
    }

    private func shotsStore(empty: Bool = false) -> MoviesStore {
        let store = MoviesStore()
        let ws = store.workspace
        ws.stage = "shots"
        ws.pageTitle = "Shot List"
        ws.cardWidth = 380
        ws.shotThumbHeight = ((380 - 24) * 9 / 16).rounded()
        if empty {
            ws.pageSubtitle = "Each shot becomes one clip: a keyframe still, animated for its duration."
            ws.writeShots = MovieButton("Write Shot List…", prominent: true)
            ws.approveShots = MovieButton("Approve Shot List", prominent: true, shown: false)
            ws.shotsEmpty = true
            return store
        }
        ws.pageSubtitle = "2 shots · 0:08 of 1:00 planned"
        ws.writeShots = MovieButton("Rewrite All…")
        ws.approveShots = MovieButton("Approve Shot List", help: "Locks the shots in", prominent: true)
        let group = MovieGroupItem(id: "group:s1")
        group.heading = "EXT. LIGHTHOUSE – DUSK"
        group.detail = "2 shots · 0:08"
        group.note = "A line of the scene is in no shot"
        store.setList("groups", ["group:s1"], items: [("group:s1", group)])
        let transitions = [("cut", "Cut"), ("crossfade", "Crossfade"), ("fadeFromBlack", "Fade In"), ("fadeToBlack", "Fade Out")]
        func shot(_ id: String, _ n: Int, image: Bool) -> MovieShotItem {
            let s = MovieShotItem(id: id)
            s.number = n
            s.framing = n == 1 ? "WS" : "MCU"
            s.camera = n == 1 ? "slow push in" : "handheld"
            s.coverage = n == 1 ? "establishing" : "single"
            s.keyframePrompt = n == 1 ? "The lighthouse on black rocks at dusk, storm clouds" : "Mara at the lamp, rain on the glass"
            s.motionPrompt = "Waves break; the beam sweeps"
            s.sfx = "wind, surf"
            s.duration = 4
            s.durationMax = 10
            s.durationText = "4 s"
            s.transition = "cut"
            s.transitionTitle = "Cut"
            s.transitionChoices = self.choices(transitions, "cut")
            s.hasDialogue = n == 2
            s.talking = n == 2
            if image {
                s.image = Self.picture(0.58)
                s.hasImage = true
            }
            return s
        }
        let a = shot(Self.shotA, 1, image: true), b = shot(Self.shotB, 2, image: false)
        store.setItems([("shot:" + Self.shotA, a), ("shot:" + Self.shotB, b)])
        store.setList("group:s1.rows", ["row:\(Self.shotA)|\(Self.shotB)"])
        store.setList("shot:\(Self.shotA).lines", [])
        let l = MovieShotLineItem(id: "sline:\(Self.shotB):\(Self.line)")
        l.shot = Self.shotB
        l.speaker = "MARA"
        l.text = "Not tonight. Not ever."
        l.mode = "on"
        l.modeTitle = "On screen"
        l.modeChoices = self.choices([("on", "On screen"), ("off", "Off screen"), ("vo", "Voice-over")], "on")
        l.first = true
        l.last = true
        l.leadText = "No J cut"
        store.setList("shot:\(Self.shotB).lines", [l.id], items: [(l.id, l)])
        return store
    }

    // MARK: Helpers

    private func allTexts(_ h: UIHarness) -> [Text] { (h.all(Text.self) + h.overlayAll(Text.self)).filter(\.mounted) }
    private func texts(_ h: UIHarness) -> [String] { self.allTexts(h).map(\.text) }
    private func button(_ h: UIHarness, _ title: String) -> Button? {
        self.allTexts(h).last { $0.text == title }?.nearestAncestor(Button.self)
    }
    private func field(_ h: UIHarness, _ text: String) -> TextField? { h.all(TextField.self).first { $0.mounted && $0.text == text } }

    private func asked(_ store: MoviesStore, _ count: Int) -> (XCTestExpectation, () -> [MoviesAction]) {
        let done = expectation(description: "actions")
        done.expectedFulfillmentCount = count
        var actions: [MoviesAction] = []
        store.setActions(perform: { action in
            actions.append(action)
            done.fulfill()
        })
        return (done, { actions })
    }

    private func looksAsRecorded(_ name: String, size: float2, _ make: @escaping () -> UIElement) {
        let h = UIHarness(size: size, make)
        h.context.setTheme(.light)
        defer { h.context.setTheme(.light) }
        h.settle()
        assertSnapshot(h.snapshot(), named: name + "-light", testCase: self)
        h.context.setTheme(.dark)
        h.settle()
        assertSnapshot(h.snapshot(), named: name + "-dark", testCase: self)
    }

    // MARK: Story

    func testTheStoryPageShowsTheBibleAndTheOutline() {
        let store = self.storyStore()
        let h = UIHarness(size: float2(960, 1100)) { MovieStoryPage(store: store) }
        h.settle()
        let shown = self.texts(h)
        for text in ["Story", "Rewrite Story…", "Approve Story", "Premise", "Tone", "Main theme", "Characters", "Add Character",
                     "Add Narrator", "narrator · heard only", "Places", "Add Place", "Outline", "ACT 1 · SEQUENCE 1", "0:40", "S1",
                     "Lighthouse", "Mara", "Wants", "Look"] {
            XCTAssertTrue(shown.contains(text), "shows \(text)")
        }
        for name in ["movie-approve-story", "movie-premise", "movie-outline", "movie-character-bible"] {
            XCTAssertNotNil(store.frame(name), "places \(name)")
        }
        XCTAssertTrue(h.all(TextField.self).contains { $0.mounted && $0.text == "EXT. LIGHTHOUSE – DUSK" }, "the scene's heading")
    }

    func testTheStoryPagesFieldsWriteTheirItems() {
        let store = self.storyStore()
        let h = UIHarness(size: float2(960, 1100)) { MovieStoryPage(store: store) }
        h.settle()
        self.field(h, "Mara")?.onTextChange?("Mira")
        self.field(h, "The storm comes")?.onTextChange?("The storm breaks")
        h.settle()
        XCTAssertEqual((store.item("char:mara") as MovieCharacterItem?)?.name, "Mira")
        XCTAssertEqual((store.item("seq:q1") as MovieSequenceItem?)?.title, "The storm breaks")
    }

    func testTheStoryPageAsksTheApp() {
        let store = self.storyStore()
        let (done, actions) = self.asked(store, 5)
        let h = UIHarness(size: float2(960, 1100)) { MovieStoryPage(store: store) }
        h.settle()
        self.button(h, "Approve Story")?.action?()
        self.button(h, "Rewrite Story…")?.action?()
        self.button(h, "Add Character")?.action?()
        self.button(h, "Add Place")?.action?()
        h.all(Button.self).first { $0.mounted && $0.nearestAncestor(HelpElement.self)?.text == "Remove Mara" }?.action?()
        wait(for: [done], timeout: 2)
        XCTAssertEqual(actions(), [.press("approveStory"), .press("rewriteStory"), .addCharacter, .addPlace, .removeCharacter("mara")])
    }

    func testTheStoryPageLooksAsRecorded() {
        let store = self.storyStore()
        self.looksAsRecorded("movie-story", size: float2(960, 1100)) { MovieStoryPage(store: store) }
    }

    // MARK: Script

    func testTheScriptPageShowsTheScenes() {
        let store = self.scriptStore()
        let h = UIHarness(size: float2(960, 900)) { MovieScriptPage(store: store) }
        h.settle()
        let shown = self.texts(h)
        for text in ["Script", "Critique pass", "Rewrite All…", "Approve Script", "Logline", "SEQUENCE 1 · ACT 1", "Rewrite Sequence…",
                     "Editor's notes", "S1", "S2", "Mara climbs to the lamp", "Not written yet", "Mara", "Add Line", "Add Scene"] {
            XCTAssertTrue(shown.contains(text), "shows \(text)")
        }
        XCTAssertTrue(self.button(h, "Approve Script")?.isDisabled ?? false, "every scene needs writing first")
        XCTAssertTrue(h.all(TextField.self).contains { $0.mounted && $0.text == "Not tonight. Not ever." }, "the line")
        for name in ["movie-write-script", "movie-approve-script", "movie-critique-notes"] {
            XCTAssertNotNil(store.frame(name), "places \(name)")
        }
    }

    func testTheScriptPageAsksTheApp() {
        let store = self.scriptStore()
        let (done, actions) = self.asked(store, 4)
        let h = UIHarness(size: float2(960, 900)) { MovieScriptPage(store: store) }
        h.settle()
        self.button(h, "Rewrite All…")?.action?()
        self.button(h, "Rewrite Sequence…")?.action?()
        self.button(h, "Add Scene")?.action?()
        self.allTexts(h).first { $0.text == "Add Line" }?.nearestAncestor(Button.self)?.action?()
        wait(for: [done], timeout: 2)
        XCTAssertEqual(actions(), [.press("writeScript"), .rewriteSequence("q1"), .addScene, .addLine("s1")])
        self.field(h, "through her teeth")?.onTextChange?("quietly")
        h.settle()
        XCTAssertEqual((store.item("line:s1:\(Self.line)") as MovieLineItem?)?.delivery, "quietly")
    }

    func testTheScriptPageLooksAsRecorded() {
        let store = self.scriptStore()
        self.looksAsRecorded("movie-script", size: float2(960, 900)) { MovieScriptPage(store: store) }
    }

    // MARK: Shot list

    func testTheShotListShowsEachScenesShots() {
        let store = self.shotsStore()
        let h = UIHarness(size: float2(960, 1000)) { MovieShotsPage(store: store) }
        h.settle()
        let shown = self.texts(h)
        for text in ["Shot List", "Rewrite All…", "Approve Shot List", "EXT. LIGHTHOUSE – DUSK", "2 shots · 0:08", "Rewrite Scene…",
                     "A line of the scene is in no shot", "1", "2", "establishing", "Keyframe", "Motion", "Length", "4 s", "Cut",
                     "Lip-sync", "Continues previous", "On screen", "No J cut", "L cut"] {
            XCTAssertTrue(shown.contains(text), "shows \(text)")
        }
        XCTAssertEqual(h.all(MovieShotCard.self).filter(\.mounted).count, 2)
        for name in ["movie-write-shots", "movie-approve-shots", "movie-shot-note", "movie-shot-card", "movie-line-mode",
                     "movie-shot:\(Self.shotA)", "movie-shot:\(Self.shotB)"] {
            XCTAssertNotNil(store.frame(name), "places \(name)")
        }
        XCTAssertTrue(h.all(IDElement.self).contains { $0.mounted && $0.id == AnyHashable("movie-shot:\(Self.shotB)") },
                      "a card is its scroll target")
    }

    func testAnEmptyShotListSaysHow() {
        let store = self.shotsStore(empty: true)
        let h = UIHarness(size: float2(960, 600)) { MovieShotsPage(store: store) }
        h.settle()
        let shown = self.texts(h)
        XCTAssertTrue(shown.contains("No shots yet"))
        XCTAssertTrue(shown.contains("Write Shot List…"))
        XCTAssertFalse(shown.contains("Approve Shot List"), "nothing to approve")
    }

    func testTheShotListAsksTheApp() {
        let store = self.shotsStore()
        let (done, actions) = self.asked(store, 3)
        let h = UIHarness(size: float2(960, 1000)) { MovieShotsPage(store: store) }
        h.settle()
        self.button(h, "Rewrite All…")?.action?()
        self.button(h, "Rewrite Scene…")?.action?()
        self.button(h, "Approve Shot List")?.action?()
        wait(for: [done], timeout: 2)
        XCTAssertEqual(actions(), [.press("writeShots"), .rewriteSceneShots("s1"), .press("approveShots")])
        self.field(h, "handheld")?.onTextChange?("locked off")
        h.settle()
        XCTAssertEqual((store.item("shot:" + Self.shotB) as MovieShotItem?)?.camera, "locked off")
    }

    func testTheShotListLooksAsRecorded() {
        let store = self.shotsStore()
        self.looksAsRecorded("movie-shots", size: float2(960, 1000)) { MovieShotsPage(store: store) }
    }
}
