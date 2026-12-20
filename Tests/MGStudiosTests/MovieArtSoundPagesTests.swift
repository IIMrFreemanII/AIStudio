import AppKit
import AVFoundation
import Foundation
import MetalGraphicsLib
import MetalGraphicsTesting
@testable import MGStudios
import MGSurfaces
import XCTest

/// The movie's picture and sound pages, headless: Cast (& Places), Keyframes, Voices and Sound, from `MoviesStore`'s
/// models and lists as the app's bridge fills them, the take strips, the Studio agent's anchors they place, and what
/// their buttons, takes and fields ask the app to do.
@MainActor
final class MovieArtSoundPagesTests: XCTestCase {
    private static let shot1 = "8A7B1C2D-0000-4000-8000-000000000001"
    private static let shot2 = "8A7B1C2D-0000-4000-8000-000000000002"
    private static let line1 = "8A7B1C2D-0000-4000-8000-0000000000A1"
    private static let take1 = "8A7B1C2D-0000-4000-8000-0000000000F1"
    private static let take2 = "8A7B1C2D-0000-4000-8000-0000000000F2"
    private static let sound1 = "8A7B1C2D-0000-4000-8000-0000000000E1"

    /// A flat-colour picture, as a sheet, plate or keyframe.
    private static func picture(_ hue: CGFloat, width: Int = 160, height: Int = 90) -> NSImage {
        NSImage(size: NSSize(width: width, height: height), flipped: false) { r in
            NSColor(hue: hue, saturation: 0.45, brightness: 0.85, alpha: 1).setFill() // design: a stand-in picture
            r.fill()
            return true
        }
    }

    /// Half a second of a quiet tone, as a take's sound.
    private static let tone: URL = {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("movie-take-tone.caf")
        if !FileManager.default.fileExists(atPath: url.path) {
            let format = AVAudioFormat(standardFormatWithSampleRate: 22_050, channels: 1)!
            let frames = AVAudioFrameCount(11_025)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
            buffer.frameLength = frames
            for i in 0 ..< Int(frames) { buffer.floatChannelData![0][i] = 0.3 * sin(Float(i) * 0.06) * Float(i % 2205) / 2205 }
            let file = try! AVAudioFile(forWriting: url, settings: format.settings)
            try! file.write(from: buffer)
        }
        return url
    }()

    private func take(_ store: MoviesStore, _ id: String, owner: String, n: Int, selected: Bool, image: NSImage? = nil,
                      sound: Bool = false) -> (String, AnyObject) {
        let t = MovieTakeItem(id: id)
        t.owner = owner
        t.label = "Take \(n)"
        t.selected = selected
        t.help = selected ? "Chosen · $0.02" : "Choose this take · $0.02"
        if let image {
            t.image = image
            t.hasImage = true
        }
        if sound { t.url = Self.tone }
        return ("take:" + id, t)
    }

    private func fillShell(_ store: MoviesStore, title: String, subtitle: String) {
        let ws = store.workspace
        ws.shown = true
        ws.pageTitle = title
        ws.pageSubtitle = subtitle
        ws.cardWidth = 340
    }

    // MARK: Cast

    private func castStore() -> MoviesStore {
        let store = MoviesStore()
        self.fillShell(store, title: "Cast & Places", subtitle: "One reference sheet per character, made from their look, and an empty plate of each place.")
        let ws = store.workspace
        ws.stage = "cast"
        ws.makeSheets = MovieButton("Make Missing…", help: "A sheet for each character and a plate for each place without one", prominent: true)
        ws.approveCast = MovieButton("Approve Cast", enabled: false, help: "Every character needs a chosen sheet first", prominent: true)
        ws.fastPictures = true
        ws.hasPlaces = true
        let mara = MovieCharacterItem(id: "mara")
        mara.name = "Mara"
        mara.detail = "in 3 shots"
        mara.look = "Twelve, freckles, a yellow raincoat"
        mara.makeTitle = "Another Take…"
        mara.hasTakes = true
        let theo = MovieCharacterItem(id: "theo")
        theo.name = "Theo"
        theo.detail = "in 1 shot"
        theo.look = "Her father, grey beard, wool jumper"
        theo.makeTitle = "Make Sheet…"
        store.setList("cast", ["char:mara", "char:theo"], items: [("char:mara", mara), ("char:theo", theo)])
        let takes = [self.take(store, Self.take1, owner: "char:mara", n: 1, selected: true, image: Self.picture(0.08)),
                     self.take(store, Self.take2, owner: "char:mara", n: 2, selected: false, image: Self.picture(0.55))]
        store.setList("char:mara.takes", takes.map(\.0), items: takes)
        let lamp = MoviePlaceItem(id: "lamp")
        lamp.name = "Lamp room"
        lamp.detail = "in 2 scenes"
        lamp.look = "Brass lens, salt-streaked glass, storm light"
        lamp.makeTitle = "Make Plate…"
        store.setList("places", ["place:lamp"], items: [("place:lamp", lamp)])
        return store
    }

    private func allTexts(_ h: UIHarness) -> [Text] { (h.all(Text.self) + h.overlayAll(Text.self)).filter(\.mounted) }
    private func texts(_ h: UIHarness) -> [String] { self.allTexts(h).map(\.text) }
    private func button(_ h: UIHarness, _ title: String) -> Button? {
        self.allTexts(h).last { $0.text == title }?.nearestAncestor(Button.self)
    }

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

    func testTheCastPageShowsItsCardsAndPlacesItsAnchors() {
        let store = self.castStore()
        let h = UIHarness(size: float2(1000, 760)) { MovieCastPage(store: store) }
        h.settle()
        let shown = self.texts(h)
        for text in ["Cast & Places", "Make Missing…", "Fast", "Quality", "Edit Template", "Approve Cast", "Mara", "in 3 shots",
                     "Another Take…", "Theo", "Make Sheet…", "No sheet yet", "PLACES", "Lamp room", "No plate yet"] {
            XCTAssertTrue(shown.contains(text), "shows \(text)")
        }
        XCTAssertTrue(self.button(h, "Approve Cast")?.isDisabled ?? false, "no chosen sheet for Theo yet")
        XCTAssertEqual(h.all(MovieTakeCell.self).filter(\.mounted).count, 2, "Mara's two sheets")
        for name in ["movie-make-sheets", "movie-fast-pictures", "movie-approve-cast", "movie-cast-card", "movie-cast:mara",
                     "movie-cast:theo", "movie-place-card", "movie-place:lamp"] {
            XCTAssertNotNil(store.frame(name), "places \(name)")
        }
    }

    func testTheCastPageAsksTheApp() {
        let store = self.castStore()
        let (done, actions) = self.asked(store, 6)
        let h = UIHarness(size: float2(1000, 760)) { MovieCastPage(store: store) }
        h.settle()
        self.button(h, "Make Missing…")?.action?()
        self.button(h, "Edit Template")?.action?()
        self.button(h, "Make Sheet…")?.action?()
        self.button(h, "Make Plate…")?.action?()
        let cells = h.all(MovieTakeCell.self).filter(\.mounted)
        cells.first { $0.item.id == Self.take2 }?.select()
        cells.first { $0.item.id == Self.take1 }?.open()
        wait(for: [done], timeout: 2)
        XCTAssertEqual(actions(), [.press("makeSheets"), .editTemplate("sheet"), .makeSheet("theo"), .makePlate("lamp"),
                                   .selectTake("char:mara", Self.take2), .openTake("char:mara", Self.take1)])
    }

    func testATakeIsNotChosenWhileTheMovieIsBusy() {
        let store = self.castStore()
        store.workspace.busy = true
        var actions: [MoviesAction] = []
        store.setActions(perform: { actions.append($0) })
        let h = UIHarness(size: float2(1000, 760)) { MovieCastPage(store: store) }
        h.settle()
        h.all(MovieTakeCell.self).first { $0.mounted && $0.item.id == Self.take2 }?.select()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(actions, [])
    }

    func testTheCastPageLooksAsRecorded() {
        let store = self.castStore()
        let h = UIHarness(size: float2(1000, 760)) { MovieCastPage(store: store) }
        h.context.setTheme(.light)
        defer { h.context.setTheme(.light) }
        h.settle()
        assertSnapshot(h.snapshot(), named: "movie-cast-light", testCase: self)
        h.context.setTheme(.dark)
        h.settle()
        assertSnapshot(h.snapshot(), named: "movie-cast-dark", testCase: self)
    }

    // MARK: Keyframes

    private func keyframesStore() -> MoviesStore {
        let store = MoviesStore()
        self.fillShell(store, title: "Keyframes", subtitle: "1 of 2 shots have a keyframe. Each is the still its clip starts from.")
        let ws = store.workspace
        ws.stage = "keyframes"
        ws.makeKeyframes = MovieButton("Make Missing Keyframes…", help: "One keyframe for each shot without one", prominent: true)
        ws.approveKeyframes = MovieButton("Approve Keyframes", enabled: false, help: "Every shot needs a chosen keyframe first", prominent: true)
        ws.keyframeAspect = 16.0 / 9.0
        let group = MovieGroupItem(id: "group:s1")
        group.heading = "INT. LIGHTHOUSE – NIGHT"
        store.setList("groups", ["group:s1"], items: [("group:s1", group)])
        let a = MovieShotItem(id: Self.shot1)
        a.number = 1
        a.info = "WS · 4 s"
        a.image = Self.picture(0.6, width: 320, height: 180)
        a.hasImage = true
        a.keyframeTakes = true
        a.keyframePrompt = "The lighthouse on its rock, waves breaking, the lamp turning"
        a.refs = "From Lamp room"
        a.hasRefs = true
        a.retakeHelp = "Another take of this keyframe (you see the cost first)"
        let b = MovieShotItem(id: Self.shot2)
        b.number = 2
        b.info = "MCU · 3 s"
        b.keyframePrompt = "Mara at the window, rain on the glass"
        b.refs = "From the prompt alone"
        b.retakeHelp = "Make this shot's keyframe (you see the cost first)"
        store.setItems([("shot:" + Self.shot1, a), ("shot:" + Self.shot2, b)])
        store.setList("group:s1.rows", ["row:shot:\(Self.shot1)|shot:\(Self.shot2)"])
        let takes = [self.take(store, Self.take1, owner: "keyframe:" + Self.shot1, n: 1, selected: true, image: Self.picture(0.6)),
                     self.take(store, Self.take2, owner: "keyframe:" + Self.shot1, n: 2, selected: false, image: Self.picture(0.7))]
        store.setList("keyframe:\(Self.shot1).takes", takes.map(\.0), items: takes)
        return store
    }

    func testTheKeyframesPageShowsAGridOfCards() {
        let store = self.keyframesStore()
        let (done, actions) = self.asked(store, 3)
        let h = UIHarness(size: float2(1000, 760)) { MovieKeyframesPage(store: store) }
        h.settle()
        let shown = self.texts(h)
        for text in ["Keyframes", "INT. LIGHTHOUSE – NIGHT", "1", "2", "WS · 4 s", "MCU · 3 s", "From Lamp room", "From the prompt alone"] {
            XCTAssertTrue(shown.contains(text), "shows \(text)")
        }
        XCTAssertEqual(h.all(MovieKeyframeCard.self).filter(\.mounted).count, 2)
        for name in ["movie-make-keyframes", "movie-approve-keyframes", "movie-keyframe-card", "movie-keyframe:" + Self.shot1,
                     "movie-keyframe:" + Self.shot2] {
            XCTAssertNotNil(store.frame(name), "places \(name)")
        }
        let cards = h.all(MovieKeyframeCard.self).filter(\.mounted)
        XCTAssertEqual(Set(cards.map { store.frame("movie-keyframe:" + $0.item.id)!.y }).count, 1, "two cards side by side")
        self.button(h, "Make Missing Keyframes…")?.action?()
        cards.first { $0.item.id == Self.shot1 }?.view()
        h.all(MovieTakeCell.self).first { $0.mounted && $0.item.id == Self.take2 }?.select()
        wait(for: [done], timeout: 2)
        XCTAssertEqual(actions(), [.press("makeKeyframes"), .viewKeyframes(Self.shot1), .selectTake("keyframe:" + Self.shot1, Self.take2)])
    }

    func testTheKeyframesPageLooksAsRecorded() {
        let store = self.keyframesStore()
        let h = UIHarness(size: float2(1000, 760)) { MovieKeyframesPage(store: store) }
        h.context.setTheme(.light)
        defer { h.context.setTheme(.light) }
        h.settle()
        assertSnapshot(h.snapshot(), named: "movie-keyframes-light", testCase: self)
        h.context.setTheme(.dark)
        h.settle()
        assertSnapshot(h.snapshot(), named: "movie-keyframes-dark", testCase: self)
    }

    // MARK: Voices

    private func voicesStore(takes: Bool = false) -> MoviesStore {
        let store = MoviesStore()
        self.fillShell(store, title: "Voices", subtitle: "1 of 2 lines are spoken. Each character's lines use the voice you choose for them.")
        let ws = store.workspace
        ws.stage = "voices"
        ws.voiceEngine = "qwen3-tts"
        ws.voiceEngineTitle = "Qwen3-TTS"
        ws.voiceEngineChoices = [MovieChoice(id: "qwen3-tts", title: "Qwen3-TTS", checked: true), MovieChoice(id: "breeze-tts", title: "Breeze TTS 2")]
        ws.makeVoices = MovieButton("Retake Voices…", help: "A new voice take for every speaking character")
        ws.speakLines = MovieButton("Speak Missing Lines…", help: "Speaks each line without a take", prominent: true)
        ws.approveVoices = MovieButton("Approve Voices", help: "1 line without a take will be silent", prominent: true)
        let mara = MovieCharacterItem(id: "mara")
        mara.name = "Mara"
        mara.voice = "A girl of twelve, bright, a little breathless"
        mara.makeTitle = "Another Take…"
        mara.hasTakes = takes
        store.setList("voices", ["char:mara"], items: [("char:mara", mara)])
        if takes {
            let t = [self.take(store, Self.sound1, owner: "voice:mara", n: 1, selected: true, sound: true)]
            store.setList("voice:mara.takes", t.map(\.0), items: t)
        }
        let shot = MovieShotItem(id: Self.shot1)
        shot.number = 1
        shot.info = "MCU · 3 s"
        shot.talking = true
        shot.needs = "Lines need 3.4 s"
        shot.lipSyncBadgeHelp = "The speaker is on screen: this shot is animated from its lines"
        store.setList("lines", ["shot:" + Self.shot1], items: [("shot:" + Self.shot1, shot)])
        let line = MovieShotLineItem(id: Self.line1)
        line.shot = Self.shot1
        line.speaker = "Mara"
        line.text = "Papa, the lamp!"
        line.delivery = "shouting over the wind"
        line.marks = "J −0.5 s"
        line.marksHelp = "A J cut: it starts over the end of the shot before"
        store.setList("shot:\(Self.shot1).lines", ["sline:\(Self.shot1):\(Self.line1)"], items: [("sline:\(Self.shot1):\(Self.line1)", line)])
        return store
    }

    func testTheVoicesPageShowsTheCastAndTheLines() {
        let store = self.voicesStore(takes: true)
        let (done, actions) = self.asked(store, 4)
        let h = UIHarness(size: float2(1000, 760)) { MovieVoicesPage(store: store) }
        h.settle()
        let shown = self.texts(h)
        for text in ["Voices", "Qwen3-TTS", "Retake Voices…", "Speak Missing Lines…", "Approve Voices", "CAST", "Mara", "LINES",
                     "Lip-sync", "Lines need 3.4 s", "Papa, the lamp!", "(shouting over the wind)", "J −0.5 s", "Take 1"] {
            XCTAssertTrue(shown.contains(text), "shows \(text)")
        }
        XCTAssertEqual(h.all(MediaPlayer.self).filter(\.mounted).count, 1, "the voice take's player")
        for name in ["movie-voice-engine", "movie-make-voices", "movie-speak-lines", "movie-approve-voices", "movie-voice-card",
                     "movie-voice:mara", "movie-lines-card", "movie-lines:" + Self.shot1] {
            XCTAssertNotNil(store.frame(name), "places \(name)")
        }
        self.button(h, "Speak Missing Lines…")?.action?()
        self.button(h, "Another Take…")?.action?()
        h.all(MovieSoundTakeCell.self).first { $0.mounted }?.select()
        h.all(MovieSoundTakeCell.self).first { $0.mounted }?.open()
        wait(for: [done], timeout: 2)
        XCTAssertEqual(actions(), [.press("speakLines"), .makeVoice("mara"), .selectTake("voice:mara", Self.sound1),
                                   .openTake("voice:mara", Self.sound1)])
    }

    func testNoSoundTakePlaysUnderTheViewer() {
        let store = self.voicesStore(takes: true)
        let viewer = ResultsStore.shared.viewer
        defer { viewer.shown = false }
        let h = UIHarness(size: float2(1000, 760)) { MovieVoicesPage(store: store) }
        h.settle()
        XCTAssertEqual(h.all(MediaPlayer.self).filter(\.mounted).count, 1)
        viewer.shown = true
        h.settle()
        XCTAssertEqual(h.all(MediaPlayer.self).filter(\.mounted).count, 0, "the viewer took the sound: the player went (and paused)")
        viewer.shown = false
        h.settle()
        XCTAssertEqual(h.all(MediaPlayer.self).filter(\.mounted).count, 1)
    }

    /// Plays nothing, but says it does.
    private final class FakePlayback: MediaPlayback {
        var duration: Double = 2
        var currentTime: Double = 0
        var isPlaying = false
        var volume: Float = 1
        func play() { self.isPlaying = true }
        func pause() { self.isPlaying = false }
    }

    func testOneTakePlaysAtATime() {
        let a = FakePlayback(), b = FakePlayback()
        let one = MediaPlayer("Take 1", playback: a, kind: .audio)
        let two = MediaPlayer("Take 2", playback: b, kind: .audio)
        one.onStateChange = { MovieSoundPlaying.started($0) }
        two.onStateChange = { MovieSoundPlaying.started($0) }
        one.play()
        XCTAssertTrue(a.isPlaying)
        two.play()
        XCTAssertTrue(b.isPlaying)
        XCTAssertFalse(a.isPlaying, "starting another take stops the first")
        one.play()
        XCTAssertFalse(b.isPlaying)
    }

    func testTheVoicesPageLooksAsRecorded() {
        let store = self.voicesStore()
        let h = UIHarness(size: float2(1000, 620)) { MovieVoicesPage(store: store) }
        h.context.setTheme(.light)
        defer { h.context.setTheme(.light) }
        h.settle()
        assertSnapshot(h.snapshot(), named: "movie-voices-light", testCase: self)
        h.context.setTheme(.dark)
        h.settle()
        assertSnapshot(h.snapshot(), named: "movie-voices-dark", testCase: self)
    }

    // MARK: Sound

    private func soundStore() -> MoviesStore {
        let store = MoviesStore()
        self.fillShell(store, title: "Sound", subtitle: "Effects for 0 of 1 shots, music for 0 of 1 scenes. Both are optional.")
        let ws = store.workspace
        ws.stage = "sound"
        ws.makeEffects = MovieButton("Make Effects…", help: "Sound effects for each shot with a sound prompt and no take", prominent: true)
        ws.makeMusic = MovieButton("Make Music…", help: "A piece of music for each scene without one", prominent: true)
        ws.approveSound = MovieButton("Approve Sound", help: "Locks the sound in", prominent: true)
        ws.mixDialogue = 1
        ws.mixEffects = 0.8
        ws.mixMusic = 0.6
        ws.mixDuck = 0.3
        let cue = MovieMusicItem(id: "s1")
        cue.heading = "INT. LIGHTHOUSE – NIGHT"
        cue.seconds = "24 s"
        cue.prompt = "Low strings, a music box motif, storm drums"
        cue.makeTitle = "Another Take…"
        store.setList("music", ["cue:s1"], items: [("cue:s1", cue)])
        let shot = MovieShotItem(id: Self.shot1)
        shot.number = 1
        shot.sfx = ""
        shot.durationText = "4 s"
        shot.canEffects = false
        shot.effectsHelp = "Make this shot's sound effects (you see the cost first)"
        store.setList("effects", ["shot:" + Self.shot1], items: [("shot:" + Self.shot1, shot)])
        return store
    }

    func testTheSoundPageShowsTheMixTheMusicAndTheEffects() {
        let store = self.soundStore()
        let (done, actions) = self.asked(store, 3)
        let h = UIHarness(size: float2(1000, 760)) { MovieSoundPage(store: store) }
        h.settle()
        let shown = self.texts(h)
        for text in ["Sound", "Make Effects…", "Make Music…", "Approve Sound", "MIX", "100 %", "80 %", "60 %", "30 %", "MUSIC",
                     "INT. LIGHTHOUSE – NIGHT", "24 s", "EFFECTS", "4 s"] {
            XCTAssertTrue(shown.contains(text), "shows \(text)")
        }
        for name in ["movie-make-effects", "movie-make-music", "movie-approve-sound", "movie-music-card", "movie-music:s1",
                     "movie-effects-card", "movie-effects:" + Self.shot1] {
            XCTAssertNotNil(store.frame(name), "places \(name)")
        }
        self.button(h, "Make Music…")?.action?()
        self.button(h, "Approve Sound")?.action?()
        self.button(h, "Make Music…")?.action?()
        wait(for: [done], timeout: 2)
        XCTAssertEqual(actions(), [.press("makeMusic"), .press("approveSound"), .press("makeMusic")])
        store.workspace.makeEffects.shown = false
        h.settle()
        XCTAssertFalse(self.texts(h).contains("Make Effects…"), "H3 clips carry their own effects")
    }

    func testTypingAShotsSoundEffectsLandsInItsItem() throws {
        let store = self.soundStore()
        let h = UIHarness(size: float2(1000, 760)) { MovieSoundPage(store: store) }
        h.settle()
        let field = try XCTUnwrap(h.all(TextField.self).first { $0.mounted && $0.prompt.hasPrefix("What it sounds like") })
        let focus = try XCTUnwrap(h.all(FocusableElement.self).first { $0.mounted && $0.nearestAncestor(TextField.self) === field })
        h.click(on: focus)
        h.type("rain on a tin roof")
        h.settle()
        XCTAssertEqual((store.item("shot:" + Self.shot1) as MovieShotItem?)?.sfx, "rain on a tin roof")
    }

    func testTheSoundPageLooksAsRecorded() {
        let store = self.soundStore()
        let h = UIHarness(size: float2(1000, 620)) { MovieSoundPage(store: store) }
        h.context.setTheme(.light)
        defer { h.context.setTheme(.light) }
        h.settle()
        assertSnapshot(h.snapshot(), named: "movie-sound-light", testCase: self)
        h.context.setTheme(.dark)
        h.settle()
        assertSnapshot(h.snapshot(), named: "movie-sound-dark", testCase: self)
    }

    func testAPageLetsGoOfItsAnchorsWhenItCloses() {
        let store = self.castStore()
        let ws = store.workspace
        ws.stage = "cast"
        let h = UIHarness(size: float2(1000, 760)) { MovieCastPage(store: store) }
        h.settle()
        XCTAssertNotNil(store.frame("movie-cast:mara"))
        store.setList("cast", ["char:theo"])
        h.settle()
        XCTAssertNil(store.frame("movie-cast:mara"), "Mara's card went")
        XCTAssertNotNil(store.frame("movie-cast-card"), "Theo's is still a cast card")
    }
}
