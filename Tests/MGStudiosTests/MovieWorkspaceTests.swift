import AppKit
import Foundation
import MetalGraphicsLib
import MetalGraphicsTesting
@testable import MGStudios
import MGSurfaces
import XCTest

/// The Movies panel and the movie's workspace, headless: the panel's rows and menu, the stage rail, the job and error
/// bars, the sequence bar, the Idea page's fields, what they write and ask, and the frames the Studio agent points at.
@MainActor
final class MovieWorkspaceTests: XCTestCase {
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

    // MARK: Stores as the bridge fills them

    private static let first = "1B6A2D10-0000-4000-8000-000000000001"
    private static let second = "1B6A2D10-0000-4000-8000-000000000002"

    private func panelStore(empty: Bool = false) -> MoviesStore {
        let store = MoviesStore()
        store.panel.empty = empty
        guard !empty else { return store }
        let a = MovieRowItem(id: Self.first)
        a.title = "The Lighthouse"
        a.detail = "Shot List · 12 shots"
        a.open = true
        a.active = true
        let b = MovieRowItem(id: Self.second)
        b.title = "Harbour at Dawn"
        b.detail = "Idea · 0 shots"
        store.setList("movies", [Self.first, Self.second], items: [(Self.first, a), (Self.second, b)])
        return store
    }

    private func workspaceStore() -> MoviesStore {
        let store = MoviesStore()
        let ws = store.workspace
        ws.shown = true
        ws.stage = "idea"
        let stages: [(String, String, String)] = [
            ("idea", "Idea", "lightbulb"), ("story", "Story", "book"), ("script", "Script", "doc.text"),
            ("shots", "Shot List", "rectangle.split.3x3"), ("cast", "Cast", "person.2"),
            ("keyframes", "Keyframes", "photo.on.rectangle"), ("voices", "Voices", "waveform"), ("video", "Shots", "film"),
            ("sound", "Sound", "music.note"), ("edit", "Edit", "timeline.selection"),
        ]
        let items = stages.enumerated().map { i, s -> (String, AnyObject) in
            let item = MovieStageItem(id: s.0)
            item.title = s.1
            item.image = MovieIcons.symbol(s.2, size: 12)
            item.selected = i == 0
            item.approved = i < 1
            item.unlocked = i < 3
            item.help = s.1
            if s.0 == "shots" {
                item.dots = [true, false, true]
                item.dotsHelp = "2 of 3 sequences approved"
            }
            return ("stage:" + s.0, item)
        }
        store.setList("stages", items.map(\.0), items: items)
        ws.summaryShots = "12 shots · 1:04"
        ws.summarySequences = "3 sequences"
        ws.summaryAim = "aim 1:30"
        ws.summarySpent = "spent $1.20 of $10.00"
        ws.jobShown = true
        ws.jobTitle = "Writing the script"
        ws.jobLines = "Scene 2 of 5 · 1.2k characters"
        ws.jobHasProgress = true
        ws.jobProgress = 0.4
        ws.busy = true
        ws.error = "The movie's model is on a server that isn't connected any more: choose another one."
        ws.pageTitle = "Idea"
        ws.pageSubtitle = "What the film is about, how it looks and how long it runs. The model develops the story from it."
        ws.hasStory = true
        ws.writeStory = MovieButton("Rewrite Story…", enabled: false, help: "Writes a new story bible and outline", prominent: true)
        ws.title = "The Lighthouse"
        ws.idea = "A lighthouse keeper's daughter keeps the lamp burning through the storm of the century."
        ws.style = "cinematic"
        ws.styleTitle = "Cinematic"
        ws.styleChoices = [MovieChoice(id: "cinematic", title: "Cinematic", checked: true), MovieChoice(id: "anime", title: "Anime")]
        ws.aspect = "wide"
        ws.length = 90
        ws.lengthText = "1:30"
        ws.budget = "10"
        ws.estimateText = "≈ $4.11 to finish with these engines · $1.20 spent"
        ws.styleBrief = "Photoreal live-action film, natural light, shallow depth of field, anamorphic framing"
        ws.llm = "gpu\u{1F}qwen"
        ws.llmTitle = "Qwen 3 32B · H100 · Modal"
        ws.llmChoices = [MovieChoice(id: "gpu\u{1F}qwen", title: "Qwen 3 32B · H100 · Modal", checked: true)]
        return store
    }

    // MARK: The panel

    func testThePanelListsTheMoviesAndAsksTheApp() {
        let store = self.panelStore()
        let (done, actions) = self.asked(store, 3)
        let h = UIHarness(size: float2(270, 400)) { MoviesPanel(store: store) }
        h.settle()
        let shown = self.texts(h)
        for text in ["Movies", "The Lighthouse", "Shot List · 12 shots", "Harbour at Dawn", "Idea · 0 shots"] {
            XCTAssertTrue(shown.contains(text), "shows \(text)")
        }
        XCTAssertFalse(shown.contains { $0.hasPrefix("Make a short film") }, "no empty note with movies")
        XCTAssertNotNil(store.frame("movies-new"), "New Movie's anchor")
        XCTAssertNotNil(store.frame("movie-row:The Lighthouse"), "a row's anchor, by its title")
        self.allTexts(h).first { $0.text == "Harbour at Dawn" }?.nearestAncestor(ListRow.self)?.action?()
        h.all(Button.self).first { $0.mounted && $0.nearestAncestor(HelpElement.self)?.text == "New movie (⌃⌘N)" }?.action?()
        h.all(Button.self).first { $0.mounted && $0.nearestAncestor(HelpElement.self)?.text == "Open the movies folder in Finder" }?.action?()
        wait(for: [done], timeout: 2)
        XCTAssertEqual(actions(), [.open(Self.second), .newMovie, .revealFolder])
    }

    func testAnEmptyPanelSaysHowToStart() {
        let store = self.panelStore(empty: true)
        let h = UIHarness(size: float2(270, 300)) { MoviesPanel(store: store) }
        h.settle()
        XCTAssertTrue(self.texts(h).contains { $0.hasPrefix("Make a short film from an idea") })
    }

    func testMoveToTrashAsksInTheTree() {
        let store = self.panelStore()
        let (done, actions) = self.asked(store, 1)
        let h = UIHarness(size: float2(270, 400)) { MoviesPanel(store: store) }
        h.settle()
        store.panel.trashTitle = "The Lighthouse"
        store.panel.trashShown = true
        h.settle()
        XCTAssertTrue(self.texts(h).contains("Move “The Lighthouse” to the Trash?"), "the alert asks")
        self.button(h, "Move to Trash")?.action?()
        wait(for: [done], timeout: 2)
        XCTAssertEqual(actions(), [.confirmTrash])
    }

    func testThePanelLooksAsRecorded() {
        let store = self.panelStore()
        self.looksAsRecorded("movies-panel", size: float2(270, 220)) { MoviesPanel(store: store) }
    }

    // MARK: The workspace

    func testTheWorkspaceShowsTheRailTheBarsAndThePage() {
        let store = self.workspaceStore()
        let h = UIHarness(size: float2(1100, 760)) { MovieWorkspace(store: store) }
        h.settle()
        let shown = self.texts(h)
        for text in ["STAGES", "Idea", "Story", "Edit", "12 shots · 1:04", "3 sequences", "aim 1:30", "spent $1.20 of $10.00",
                     "Writing the script", "Scene 2 of 5 · 1.2k characters", "Stop", "Rewrite Story…", "Go to Story", "1:30",
                     "Writes with", "Photoreal live-action film, natural light, shallow depth of field, anamorphic framing"] {
            XCTAssertTrue(shown.contains(text), "shows \(text)")
        }
        XCTAssertTrue(shown.contains { $0.hasPrefix("The movie's model is on a server") }, "the error bar")
        for name in ["movie-view", "movie-job", "movie-error", "movie-stage-idea", "movie-stage-edit", "movie-write-story",
                     "movie-idea", "movie-length", "movie-budget"] {
            XCTAssertNotNil(store.frame(name), "places \(name)")
        }
        XCTAssertEqual(self.button(h, "Rewrite Story…")?.isDisabled, true, "Rewrite Story is off while it is not enabled")
    }

    func testTheRailAndTheBarsAskTheApp() {
        let store = self.workspaceStore()
        let (done, actions) = self.asked(store, 3)
        let h = UIHarness(size: float2(1100, 760)) { MovieWorkspace(store: store) }
        h.settle()
        func row(_ title: String) -> ListRow? {
            self.allTexts(h).first { $0.text == title && $0.nearestAncestor(MovieStageRow.self) != nil }?.nearestAncestor(ListRow.self)
        }
        row("Story")?.action?()
        row("Keyframes")?.action?()  // locked: nothing asked
        self.button(h, "Stop")?.action?()
        self.button(h, "Go to Story")?.action?()
        wait(for: [done], timeout: 2)
        XCTAssertEqual(actions(), [.stage("story"), .stopJob, .goToStory])
    }

    func testTheIdeaPagesFieldsWriteTheWorkspace() {
        let store = self.workspaceStore()
        let h = UIHarness(size: float2(1100, 760)) { MovieWorkspace(store: store) }
        h.settle()
        h.all(TextField.self).first { $0.mounted && $0.text == "The Lighthouse" }?.onTextChange?("The Lamp")
        h.all(TextField.self).first { $0.mounted && $0.text == "10" }?.onTextChange?("12.5")
        h.settle()
        XCTAssertEqual(store.workspace.title, "The Lamp")
        XCTAssertEqual(store.workspace.budget, "12.5")
    }

    func testTheSequenceBarShowsWhichSequence() {
        let store = self.workspaceStore()
        let ws = store.workspace
        ws.sequenceBarShown = true
        ws.sequenceTitle = "2. The storm · act 2"
        ws.sequenceChoices = [MovieChoice(id: "", title: "Whole film (all 3)"), MovieChoice(id: "q2", title: "2. The storm · act 2", checked: true)]
        ws.sequenceInfo = "4 shots · 0:20"
        ws.sequenceState = "at Keyframes"
        let h = UIHarness(size: float2(1100, 760)) { MovieWorkspace(store: store) }
        h.settle()
        let shown = self.texts(h)
        for text in ["2. The storm · act 2", "4 shots · 0:20", "at Keyframes"] { XCTAssertTrue(shown.contains(text), "shows \(text)") }
        XCTAssertNotNil(store.frame("movie-sequence-picker"))
    }

    func testTheWorkspaceIsIdleOnceSettled() {
        let store = self.workspaceStore()
        store.workspace.jobShown = false
        let h = UIHarness(size: float2(1100, 760)) { MovieWorkspace(store: store) }
        h.settle()
        let renders = h.renders
        h.step(frames: 30)
        XCTAssertEqual(h.renders, renders, "nothing draws while nothing changes")
    }

    func testTheWorkspaceLooksAsRecorded() {
        let store = self.workspaceStore()
        self.looksAsRecorded("movie-workspace", size: float2(1100, 760)) { MovieWorkspace(store: store) }
    }
}
