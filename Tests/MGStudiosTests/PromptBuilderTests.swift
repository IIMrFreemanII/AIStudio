import AppKit
import Foundation
import MetalGraphicsLib
import MetalGraphicsTesting
@testable import MGStudios
import MGSurfaces
import XCTest

/// The Prompt Builder and the Prompt Engine's run card, headless: what they show from `PromptBuilderStore`'s and
/// `PromptEngineStore`'s models and lists as the app's bridge fills them, and what their buttons, chips and menus ask
/// the app to do.
@MainActor
final class PromptBuilderTests: XCTestCase {
    /// A flat-colour picture, as a preview or a try.
    private static func picture(_ hue: CGFloat, width: Int = 104, height: Int = 152) -> NSImage {
        NSImage(size: NSSize(width: width, height: height), flipped: false) { r in
            NSColor(hue: hue, saturation: 0.45, brightness: 0.85, alpha: 1).setFill() // design: a stand-in picture
            r.fill()
            NSColor(hue: hue, saturation: 0.6, brightness: 0.55, alpha: 1).setFill() // design: a stand-in picture
            NSBezierPath(ovalIn: NSRect(x: r.width * 0.3, y: r.height * 0.4, width: r.width * 0.4, height: r.height * 0.36)).fill()
            return true
        }
    }

    private func group(_ store: PromptBuilderStore, _ id: String, _ title: String, _ chips: [(String, String, Bool)],
                       detail: String = "", category: String? = nil) -> (String, AnyObject) {
        let e = TraitEntryItem(id: id)
        e.title = title
        e.detail = detail
        var ids: [String] = []
        for (key, label, picked) in chips {
            let parts = key.split(separator: "/").map(String.init)
            let chipID = (category == "place" ? "place:" : "choice:") + key
            let c = TraitChipItem(id: chipID)
            c.category = category ?? parts[0]
            c.option = parts[1]
            c.label = label
            c.picked = picked
            c.help = label.lowercased()
            store.lists.setItems([(chipID, c)])
            ids.append(chipID)
        }
        e.chipRows = [ids]
        return (id, e)
    }

    /// The builder as the bridge fills it: a person on SDXL, a LoRA, a few chips (one picked), a written prompt, two
    /// previews.
    private func builderStore(inSheet: Bool = false) -> PromptBuilderStore {
        let store = PromptBuilderStore(inSheet: inSheet)
        let f = store.form
        f.lockedModel = inSheet
        f.modelTitle = "SDXL"
        f.modelChoices = [CharacterChoice(id: "sdxl", title: "SDXL", checked: true), CharacterChoice(id: "flux", title: "Flux")]
        f.characterTitle = "No character"
        f.characterChoices = [CharacterChoice(id: "", title: "No character", checked: true),
                              CharacterChoice(id: "6F1C1D4E-2B0A-4C1E-9E61-1D9A0A9C0101", title: "Mia")]
        f.gender = "woman"
        f.age = 28
        f.subject = "a jazz singer"
        f.subjectPrompt = "Who they are (optional): a lighthouse keeper, a jazz singer…"
        f.lorasShown = true
        f.canAddLoRA = true
        f.addLoRAHelp = "Use an SDXL LoRA from the Models library"
        f.loraChoices = [CharacterChoice(id: "grain", title: "Film Grain"), CharacterChoice(id: "soft", title: "Soft Light")]
        f.lookPicked = "2 picked"
        f.action = "singing into a vintage microphone"
        f.actionPrompt = "What they're doing: reading by the window, mid-laugh…"
        f.place = "a dim cocktail bar"
        f.takesTriggerWords = true
        f.triggerPrompt = "More trigger words, comma-separated (the picked LoRAs' are added)"
        f.avoidPrompt = "Keep out (negative prompt), comma-separated"
        f.howItReads = "Reads a short comma list: the first words weigh most."
        f.prompt = "photo of a 28-year-old adult woman, a jazz singer, singing into a vintage microphone, a dim cocktail bar, rim light"
        f.negative = "cartoon, blurry, child, minor"
        f.tokensLine = "About 38 tokens"
        f.canUse = true
        f.previewNote = ""
        f.seedHelp = "New seed (1099)"
        f.canPreview = true
        f.statusLine = "≈ $0.003 · warm"
        f.hasShot = true
        f.shotImage = Self.picture(0.08)
        f.shotCaption = "SDXL · seed 1099 · $0.003"
        f.shotPrompt = "photo of a jazz singer"
        f.canCompare = true
        f.hasShots = true

        let lora = BuilderLoRAItem(id: "lora:0")
        lora.title = "Film Grain"
        lora.strength = 0.7
        lora.strengthText = "0.70"
        lora.adds = "Adds: grainy film"
        store.lists.setList("loras", ["lora:0"], items: [("lora:0", lora)])
        let places = self.group(store, "places:520", "", [("place/bar", "Cocktail bar", true), ("place/street", "Street", false)],
                                category: "place")
        store.lists.setList("places", [places.0], items: [places])
        let groups = [self.group(store, "group:lighting:520", "Lighting", [("lighting/rim", "Rim light", true), ("lighting/golden", "Golden hour", false)],
                                 detail: "up to 2"),
                      self.group(store, "group:mood:520", "Mood", [("mood/intimate", "Intimate", false), ("mood/dreamy", "Dreamy", false)])]
        store.lists.setList("groups", groups.map { $0.0 }, items: groups)
        let shots = [("A1", 0.08, true), ("B2", 0.55, false)].map { id, hue, selected -> (String, AnyObject) in
            let s = PreviewShotItem(id: id)
            s.image = Self.picture(hue)
            s.hasImage = true
            s.selected = selected
            s.prompt = "photo of a jazz singer"
            return (id, s)
        }
        store.lists.setList("shots", shots.map { $0.0 }, items: shots)
        return store
    }

    private func allTexts(_ h: UIHarness) -> [Text] { (h.all(Text.self) + h.overlayAll(Text.self)).filter(\.mounted) }
    private func texts(_ h: UIHarness) -> [String] { self.allTexts(h).map(\.text) }
    private func button(_ h: UIHarness, _ title: String) -> Button? {
        self.allTexts(h).last { $0.text == title }?.nearestAncestor(Button.self)
    }

    private func asked(_ store: PromptBuilderStore, _ count: Int) -> (XCTestExpectation, () -> [PromptBuilderAction]) {
        let done = expectation(description: "actions")
        done.expectedFulfillmentCount = count
        var actions: [PromptBuilderAction] = []
        store.setActions(perform: { action in
            actions.append(action)
            done.fulfill()
        })
        return (done, { actions })
    }

    // MARK: The builder

    func testTheWindowShowsTheDraftAndWhatItWrites() {
        let store = self.builderStore()
        let h = UIHarness(size: float2(1000, 1100)) { PromptBuilderPanel(store: store) }
        h.settle()
        let shown = self.texts(h)
        for text in ["Model and subject", "Start from", "Write for", "No character", "LoRAs", "Film Grain", "Adds: grainy film", "Look",
                     "2 picked", "What happens and where", "Cocktail bar", "Lighting", "up to 2", "Rim light", "Golden hour", "Mood",
                     "Extras", "Clear All", "SDXL", "Prompt", "Negative", "About 38 tokens", "Copy Prompt", "Copy Negative",
                     "Refine in Chat", "Preview", "Keep seed", "SDXL · seed 1099 · $0.003", "Compare", "Use These Choices"] {
            XCTAssertTrue(shown.contains(text), "shows \(text)")
        }
        for text in ["Use in Node", "Engine Chat…", "Cancel", "Writing for SDXL"] {
            XCTAssertFalse(shown.contains(text), "the window has no \(text)")
        }
        XCTAssertTrue(h.all(TextField.self).contains { $0.mounted && $0.text == "a jazz singer" }, "the subject field")
        XCTAssertEqual(h.all(BuilderChoiceChip.self).filter(\.mounted).count, 6)
        XCTAssertEqual(h.all(PreviewShotThumb.self).filter(\.mounted).count, 2)
        XCTAssertGreaterThan(store.form.columnWidth, 500, "the left column says how wide it is, for the chips' rows")
    }

    func testTheSheetWritesIntoItsNode() {
        let store = self.builderStore(inSheet: true)
        let h = UIHarness(size: float2(960, 760)) { PromptBuilderSheet(store: store) }
        h.settle()
        let shown = self.texts(h)
        for text in ["Prompt Builder", "Engine Chat…", "Cancel", "Writing for SDXL", "Use in Node"] {
            XCTAssertTrue(shown.contains(text), "shows \(text)")
        }
        XCTAssertFalse(shown.contains("Write for"), "the node fixes the model")
        XCTAssertFalse(shown.contains("Refine in Chat"))
        XCTAssertGreaterThan(store.form.engineChatFrame.z, 0, "Engine Chat… reports its frame (the prompt-builder-engine-chat anchor)")
    }

    func testNothingWrittenCannotBeUsedOrCopied() {
        let store = self.builderStore(inSheet: true)
        store.form.canUse = false
        store.form.prompt = ""
        store.form.negative = ""
        store.form.problem = "Subject describes someone under 18 (“teen”)."
        let h = UIHarness(size: float2(960, 760)) { PromptBuilderSheet(store: store) }
        h.settle()
        XCTAssertTrue(self.texts(h).contains("Subject describes someone under 18 (“teen”)."))
        XCTAssertTrue(self.button(h, "Use in Node")?.isDisabled ?? false)
        XCTAssertTrue(self.button(h, "Copy Prompt")?.isDisabled ?? false)
        XCTAssertTrue(self.button(h, "Copy Negative")?.isDisabled ?? false)
    }

    func testTheBuilderAsksTheApp() {
        let store = self.builderStore(inSheet: true)
        let (done, actions) = self.asked(store, 14)
        let h = UIHarness(size: float2(960, 1400)) { PromptBuilderPanel(store: store) }
        h.settle()
        let chips = h.all(BuilderChoiceChip.self).filter(\.mounted)
        chips.first { $0.item.label == "Golden hour" }?.toggle()
        chips.first { $0.item.label == "Street" }?.toggle()
        h.all(BuilderLoRARow.self).first(where: \.mounted)?.remove()
        h.all(BuilderLoRARow.self).first(where: \.mounted)?.choices().compactMap { $0 as? MenuItem }.last?.action?()
        let panel = h.all(PromptBuilderPanel.self).first(where: \.mounted)!
        panel.toggleLook()
        panel.characterItems().compactMap { $0 as? MenuItem }.last?.action?()
        self.button(h, "Add LoRA")?.action?()
        self.button(h, "Copy Prompt")?.action?()
        self.button(h, "Use in Node")?.action?()
        panel.engineChat()
        self.button(h, "Cancel")?.action?()
        h.all(PreviewShotThumb.self).first { $0.mounted && $0.item.id == "B2" }?.show()
        self.button(h, "Preview")?.action?()
        self.button(h, "Compare")?.action?()
        wait(for: [done], timeout: 2)
        XCTAssertEqual(actions(), [.toggleChoice("lighting/golden"), .pickPlace("street"), .removeLoRA(0), .setLoRA(0, "soft"), .toggleLook,
                                   .setCharacter("6F1C1D4E-2B0A-4C1E-9E61-1D9A0A9C0101"), .addLoRA, .copyPrompt, .use, .engineChat, .close,
                                   .showShot("B2"), .preview, .compare])
    }

    func testAPreviewsMenuNamesIt() {
        let store = self.builderStore()
        let (done, actions) = self.asked(store, 3)
        let menu = PromptPreviewSection.menu(store, "B2").compactMap { $0 as? MenuItem }
        XCTAssertEqual(menu.count, 6, "Open, Reveal in Finder, Copy Image, Copy Prompt, Use These Choices, Delete")
        menu[4].action?()
        menu[5].action?()
        PromptPreviewSection.menu(store, "").compactMap { $0 as? MenuItem }.first?.action?()
        wait(for: [done], timeout: 2)
        XCTAssertEqual(actions(), [.useShot("B2"), .deleteShot("B2"), .openShot("")])
    }

    func testTheLookIsTheCharacterCreatorsChips() {
        let store = self.builderStore()
        store.form.lookOpen = true
        let hair = TraitEntryItem(id: "section:hair")
        hair.kind = "section"
        hair.title = "Hair"
        hair.detail = "1 picked"
        let colour = TraitEntryItem(id: "cat:hairColor:woman:520")
        colour.title = "Hair color"
        colour.chipRows = [["chip:hairColor/auburn", "chip:hairColor/black"]]
        for (key, label, picked) in [("hairColor/auburn", "Auburn", true), ("hairColor/black", "Black", false)] {
            let c = TraitChipItem(id: "chip:" + key)
            c.category = "hairColor"
            c.option = String(key.split(separator: "/")[1])
            c.label = label
            c.picked = picked
            store.lists.setItems([("chip:" + key, c)])
        }
        let adult = TraitEntryItem(id: "adult")
        adult.kind = "adult"
        let look: [(String, AnyObject)] = [("section:hair", hair), ("cat:hairColor:woman:520", colour), ("adult", adult)]
        store.lists.setList("traits:look", look.map { $0.0 }, items: look)
        let done = expectation(description: "look actions")
        done.expectedFulfillmentCount = 2
        var asked: [CharactersAction] = []
        store.lists.setActions(perform: { action in
            asked.append(action)
            done.fulfill()
        })
        let h = UIHarness(size: float2(1000, 1400)) { PromptBuilderPanel(store: store) }
        h.settle()
        let shown = self.texts(h)
        for text in ["Hair", "Hair color", "Auburn", "Black", "Show 18+ options"] { XCTAssertTrue(shown.contains(text), "shows \(text)") }
        h.all(TraitChip.self).first { $0.mounted && $0.item.label == "Black" }?.toggle()
        h.all(TraitSectionHeader.self).first(where: \.mounted)?.toggle()
        wait(for: [done], timeout: 2)
        XCTAssertEqual(asked, [.toggleTrait("hairColor/black"), .toggleSection("hair")])
    }

    func testTwoPreviewsCompare() {
        let store = self.builderStore()
        store.form.comparing = true
        store.form.beforeImage = Self.picture(0.55)
        store.form.afterImage = Self.picture(0.08)
        store.form.changesLine = "+ Freckles · Seed 12 → 40"
        let h = UIHarness(size: float2(1000, 1300)) { PromptBuilderPanel(store: store) }
        h.settle()
        let shown = self.texts(h)
        for text in ["Before", "After", "+ Freckles · Seed 12 → 40", "Done"] { XCTAssertTrue(shown.contains(text), "shows \(text)") }
        XCTAssertFalse(shown.contains("Use These Choices"), "one picture's buttons give way")
    }

    func testAVideoModelDrawsNoPreview() {
        let store = self.builderStore()
        store.form.canDraw = false
        store.form.hasShot = false
        store.form.hasShots = false
        let h = UIHarness(size: float2(1000, 1100)) { PromptBuilderPanel(store: store) }
        h.settle()
        XCTAssertTrue(self.texts(h).contains("Preview draws stills: pick an image model."))
        XCTAssertNil(self.button(h, "Preview"))
    }

    func testTheWindowLooksAsRecorded() {
        let store = self.builderStore()
        let h = UIHarness(size: float2(1000, 1000)) { PromptBuilderPanel(store: store) }
        h.context.setTheme(.light)
        defer { h.context.setTheme(.light) }
        h.settle()
        assertSnapshot(h.snapshot(), named: "prompt-builder-window-light", testCase: self)
        h.context.setTheme(.dark)
        h.settle()
        assertSnapshot(h.snapshot(), named: "prompt-builder-window-dark", testCase: self)
    }

    func testTheSheetLooksAsRecorded() {
        let store = self.builderStore(inSheet: true)
        let h = UIHarness(size: float2(960, 760)) { PromptBuilderSheet(store: store) }
        h.context.setTheme(.light)
        defer { h.context.setTheme(.light) }
        h.settle()
        assertSnapshot(h.snapshot(), named: "prompt-builder-sheet-light", testCase: self)
        h.context.setTheme(.dark)
        h.settle()
        assertSnapshot(h.snapshot(), named: "prompt-builder-sheet-dark", testCase: self)
    }

    func testChipsAreLaidOutInRowsByWidth() {
        let rows = ChipRows.rows([("a", 100.0), ("b", 100), ("c", 100), ("d", 250)], width: 320, spacing: 6)
        XCTAssertEqual(rows, [["a", "b", "c"], ["d"]])
        XCTAssertEqual(ChipRows.rows([("wide", 500.0)], width: 320, spacing: 6), [["wide"]], "a chip wider than the row has a row of its own")
        XCTAssertEqual(ChipRows.chipWidth("Rim"), 20 + 3 * 6.7, accuracy: 0.001)
    }

    // MARK: The Prompt Engine's run

    private func engineStore(finished: Bool) -> PromptEngineStore {
        let store = PromptEngineStore()
        let r = store.run
        r.status = finished ? "Done" : "Judging try 2…"
        r.running = !finished
        r.spent = "Spent $0.07"
        r.spentHelp = "GPU $0.02 for drafts, $0.04 for the language model."
        r.hasChecklist = true
        store.setChecklist(["one woman", "adult, clearly 18 or older", "standing", "whole body in frame, head to toe",
                            "kitchen with cabinets", "sunlight in the room"], width: 560)
        if finished {
            r.hasResult = true
            r.hasBest = true
            r.resultTitle = "Result: try 2 on SDXL"
            r.resultNotes = "Weighting the full-body framing brought the feet into frame with the same seed."
            r.useTitle = "Use in Node"
        }
        let t1 = EngineTryItem(id: "try:1")
        t1.title = "Try 1"
        t1.verdict = "needsWork"
        t1.detail = "SDXL · seed 1099 · $0.012"
        t1.issues = ["cut at the knees: the feet aren't in frame"]
        t1.next = "Next: weight the framing: (full body:1.3) first, same seed"
        t1.prompt = "photo of a 30-year-old adult woman standing in a sunlit kitchen"
        t1.image = Self.picture(0.1, width: 120, height: 170)
        t1.hasImage = true
        let t2 = EngineTryItem(id: "try:2")
        t2.title = "Try 2"
        t2.verdict = finished ? "pass" : ""
        t2.chosen = finished
        t2.detail = "SDXL · seed 1099 · $0.012"
        t2.prompt = "(full body:1.3), photo of a 30-year-old adult woman standing in a sunlit kitchen"
        t2.image = Self.picture(0.12, width: 120, height: 170)
        t2.hasImage = true
        t2.actions = [EngineTryButton(title: "Copy Prompt"), EngineTryButton(title: "Animate", disabled: true)]
        store.lists.setList("tries", ["try:2", "try:1"], items: [("try:2", t2), ("try:1", t1)])
        return store
    }

    func testARunShowsItsChecklistResultAndTries() {
        let store = self.engineStore(finished: true)
        let h = UIHarness(size: float2(620, 860)) { PromptEngineRunView(store: store) }
        h.settle()
        let shown = self.texts(h)
        for text in ["Done", "Spent $0.07", "Checklist", "one woman", "sunlight in the room", "Result: try 2 on SDXL", "Copy Prompt",
                     "Open as Workflow", "Use in Node", "Try 1", "Needs work", "Try 2", "Passed", "Chosen",
                     "cut at the knees: the feet aren't in frame", "Show Prompt", "Animate"] {
            XCTAssertTrue(shown.contains(text), "shows \(text)")
        }
        XCTAssertTrue(self.button(h, "Animate")?.isDisabled ?? false)
        XCTAssertGreaterThan(store.lists.ids("checklist").count, 1, "the checklist wraps into rows")
    }

    func testARunsCardsAskTheApp() {
        let store = self.engineStore(finished: true)
        let done = expectation(description: "engine actions")
        done.expectedFulfillmentCount = 5
        var asked: [PromptEngineAction] = []
        store.setActions(perform: { action in
            asked.append(action)
            done.fulfill()
        })
        let h = UIHarness(size: float2(620, 900)) { PromptEngineRunView(store: store) }
        h.settle()
        self.button(h, "Open as Workflow")?.action?()
        self.button(h, "Use in Node")?.action?()
        let cards = h.all(PromptEngineTryCard.self).filter(\.mounted)
        cards.first { $0.item.id == "try:1" }?.open()
        h.all(EngineTryActionButton.self).first { $0.mounted && $0.title == "Copy Prompt" }?.run()
        self.allTexts(h).first { $0.text == "Copy Prompt" }?.nearestAncestor(Button.self)?.action?()
        wait(for: [done], timeout: 2)
        XCTAssertEqual(asked, [.openAsWorkflow, .use, .openTry("try:1"), .tryAction("try:2", "Copy Prompt"), .copyPrompt])
        // Show Prompt is the card's own.
        let first = cards.first { $0.item.id == "try:1" }!
        self.allTexts(h).first { $0.text == "Show Prompt" }?.nearestAncestor(Button.self)?.action?()
        h.settle()
        XCTAssertTrue(first.item.showPrompt || cards.contains { $0.item.showPrompt })
    }

    func testARunLooksAsRecorded() {
        for finished in [false, true] {
            let store = self.engineStore(finished: finished)
            let h = UIHarness(size: float2(620, finished ? 860 : 720)) { PromptEngineRunView(store: store).padding(20) }
            h.context.setTheme(.light)
            defer { h.context.setTheme(.light) }
            h.settle()
            let name = "prompt-engine-" + (finished ? "finished" : "running")
            assertSnapshot(h.snapshot(), named: name + "-light", testCase: self)
            h.context.setTheme(.dark)
            h.settle()
            assertSnapshot(h.snapshot(), named: name + "-dark", testCase: self)
        }
    }
}
