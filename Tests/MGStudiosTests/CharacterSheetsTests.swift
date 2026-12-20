import AppKit
import Foundation
import MetalGraphicsLib
import MetalGraphicsTesting
@testable import MGStudios
import MGSurfaces
import XCTest

/// The character sheets, headless: the gallery's cards and group picking, the editor's form, the creator's steps and
/// the memory sheet, from `CharactersStore`'s models and lists as the app's bridge fills them, and what their buttons,
/// chips and menus ask the app to do.
@MainActor
final class CharacterSheetsTests: XCTestCase {
    private static let mia = "6F1C1D4E-2B0A-4C1E-9E61-1D9A0A9C0101"
    private static let theo = "6F1C1D4E-2B0A-4C1E-9E61-1D9A0A9C0102"
    private static let template = "6F1C1D4E-2B0A-4C1E-9E61-1D9A0A9C0103"

    /// A flat-colour picture, as a portrait or a tile.
    private static func picture(_ hue: CGFloat, width: Int = 64, height: Int = 64) -> NSImage {
        NSImage(size: NSSize(width: width, height: height), flipped: false) { r in
            NSColor(hue: hue, saturation: 0.45, brightness: 0.85, alpha: 1).setFill() // design: a stand-in picture
            r.fill()
            return true
        }
    }

    private func card(_ store: CharactersStore, _ id: String, _ name: String, mine: Bool, photo: Bool = false) -> (String, AnyObject) {
        let item = CharacterCardItem(id: id)
        item.name = name
        item.detail = "27 · woman"
        item.personality = "warm, playful, curious"
        item.mine = mine
        item.avatar.setName(name)
        if photo {
            item.avatar.image = Self.picture(0.6)
            item.avatar.hasPhoto = true
        }
        return (id, item)
    }

    private func galleryStore(mine: Bool = true) -> CharactersStore {
        let store = CharactersStore()
        let cards = [self.card(store, "mine:" + Self.mia, "Mia", mine: true, photo: true),
                     self.card(store, "mine:" + Self.theo, "Theo", mine: true)]
        let templates = [self.card(store, "template:" + Self.template, "Luna", mine: false)]
        store.setItems(cards + templates)
        store.setList("mine", mine ? ["pair:mine:\(Self.mia)|mine:\(Self.theo)"] : [])
        store.setList("templates", ["pair:template:\(Self.template)"])
        store.sheets.hasMine = mine
        store.sheets.canGroup = mine
        store.sheets.groupHelp = "Chat with two to four of your characters at once"
        return store
    }

    /// The editor's and creator's lists as the bridge fills them: a few chips (one picked), two portraits, a voice
    /// sample, a LoRA.
    private func formStore(isNew: Bool = false) -> CharactersStore {
        let store = CharactersStore()
        let f = store.form
        f.isNew = isNew
        f.title = isNew ? "New Character" : "Edit Mia"
        f.name = "Mia"
        f.age = 27
        f.gender = "woman"
        f.backstory = "Runs a café by the harbour."
        f.deletable = !isNew
        f.canSave = true
        f.trainingState = "ready"
        f.makePicturesTitle = "Make Training Pictures"
        f.canMakePictures = true
        f.trainingSummary = "pictures ≈ $0.20 · training ≈ $1.10"
        f.portraitsEmpty = false
        f.makePhotosTitle = "Make 4 More"
        f.canMakePhotos = true
        f.photosFooter = "The chosen portrait is their profile photo and their face in photos."
        f.samplesEmpty = false
        f.makeVoiceTitle = "Make Another"
        f.canMakeVoice = true
        f.voiceFooter = "Voice messages and video messages clone the chosen sample."
        f.checkInTitle = "After 8 hours"
        f.checkInChoices = [CharacterChoice(id: "0", title: "Never"), CharacterChoice(id: "8", title: "After 8 hours", checked: true)]
        f.variantChoices = [CharacterChoice(id: "", title: "SDXL base", checked: true), CharacterChoice(id: "juggernaut", title: "Juggernaut")]
        f.variantTitle = "SDXL base"
        f.loraChoices = [CharacterChoice(id: "soft-light", title: "Soft Light")]
        f.addLoRAShown = true
        f.canAddLoRA = true
        f.autoUSDText = "$0.05"
        f.stepTitle = "Step 1 of 6: Basics"
        f.avatar.setName("Mia")

        func entry(_ id: String, _ title: String, _ chips: [(String, String, Bool)], detail: String = "") -> (String, AnyObject) {
            let e = TraitEntryItem(id: id)
            e.title = title
            e.detail = detail
            e.chipRows = [chips.map { "chip:" + $0.0 }]
            for (key, label, picked) in chips {
                let c = TraitChipItem(id: "chip:" + key)
                let parts = key.split(separator: "/").map(String.init)
                c.category = parts[0]
                c.option = parts[1]
                c.label = label
                c.picked = picked
                c.hintLine = label + ": a hint"
                store.setItems([("chip:" + key, c)])
            }
            if let picked = chips.first(where: { $0.2 }) { e.pickHint = picked.1 + ": a hint" }
            return (id, e)
        }
        let basics = [entry("cat:occupation:woman:460", "Occupation", [("occupation/barista", "Barista", true), ("occupation/artist", "Artist", false),
                                                                     ("occupation/nurse", "Nurse", false)])]
        store.setList("traits:basics", basics.map { $0.0 }, items: basics)
        let hair = TraitEntryItem(id: "section:hair")
        hair.kind = "section"
        hair.title = "Hair"
        hair.detail = "1 picked"
        let face = TraitEntryItem(id: "section:face")
        face.kind = "section"
        face.title = "Face"
        face.open = false
        let colour = entry("cat:hairColor:woman:460", "Hair color", [("hairColor/auburn", "Auburn", true), ("hairColor/black", "Black", false)])
        (store.item("chip:hairColor/auburn") as TraitChipItem?)?.hasSwatch = true
        (store.item("chip:hairColor/auburn") as TraitChipItem?)?.swatch = SIMD4(0.55, 0.25, 0.15, 1) // design: a hair colour's swatch
        let adult = TraitEntryItem(id: "adult")
        adult.kind = "adult"
        let look: [(String, AnyObject)] = [("section:hair", hair), colour, ("section:face", face), ("adult", adult)]
        store.setList("traits:look", look.map { $0.0 }, items: look)

        let portraits = ["portrait-a.png", "portrait-b.png"].enumerated().map { i, name -> (String, AnyObject) in
            let p = PortraitItem(id: "portrait:" + name)
            p.name = name
            p.image = Self.picture(0.1 + CGFloat(i) * 0.3)
            p.hasImage = true
            p.selected = i == 1
            return ("portrait:" + name, p)
        }
        store.setList("portraits", portraits.map { $0.0 }, items: portraits)
        let sample = VoiceSampleItem(id: "sample:voice-a.wav")
        sample.name = "voice-a.wav"
        sample.label = "Voice sample 1"
        sample.url = URL(fileURLWithPath: "/nonexistent/voice-a.wav")
        sample.chosen = true
        store.setList("samples", ["sample:voice-a.wav"], items: [("sample:voice-a.wav", sample)])
        let lora = LoRAItem(id: "lora:0")
        lora.title = "Soft Light"
        lora.strength = 0.7
        lora.strengthText = "0.70"
        store.setList("loras", ["lora:0"], items: [("lora:0", lora)])
        return store
    }

    private func allTexts(_ h: UIHarness) -> [Text] { (h.all(Text.self) + h.overlayAll(Text.self)).filter(\.mounted) }
    private func texts(_ h: UIHarness) -> [String] { self.allTexts(h).map(\.text) }
    private func button(_ h: UIHarness, _ title: String) -> Button? {
        self.allTexts(h).last { $0.text == title }?.nearestAncestor(Button.self)
    }
    private func help(_ h: UIHarness, _ text: String) -> Bool { h.all(HelpElement.self).contains { $0.mounted && $0.text == text } }

    private func asked(_ store: CharactersStore, _ count: Int) -> (XCTestExpectation, () -> [CharactersAction]) {
        let done = expectation(description: "actions")
        done.expectedFulfillmentCount = count
        var actions: [CharactersAction] = []
        store.setActions(perform: { action in
            actions.append(action)
            done.fulfill()
        })
        return (done, { actions })
    }

    // MARK: The gallery

    func testTheGalleryShowsYourCharactersAndTheTemplates() {
        let store = self.galleryStore()
        let h = UIHarness(size: float2(720, 600)) { CharacterGallery(store: store) }
        h.settle()
        let shown = self.texts(h)
        for text in ["Characters", "New Group Chat", "New Character", "Your characters", "Mia", "Theo", "Start from a template",
                     "Luna", "Chat", "Edit", "Use", "Close", "T", "L"] {
            XCTAssertTrue(shown.contains(text), "shows \(text)")
        }
        XCTAssertFalse(shown.contains("M"), "Mia's card shows her photo, not her initial")
        XCTAssertEqual(h.all(CharacterCard.self).filter(\.mounted).count, 3)
    }

    func testAnEmptyGalleryInvitesATemplate() {
        let store = self.galleryStore(mine: false)
        let h = UIHarness(size: float2(720, 600)) { CharacterGallery(store: store) }
        h.settle()
        XCTAssertTrue(self.texts(h).contains("No characters yet"))
        XCTAssertTrue(self.button(h, "New Group Chat")?.isDisabled ?? false, "a group chat needs two characters")
    }

    func testTheGalleryAsksTheApp() {
        let store = self.galleryStore()
        let (done, actions) = self.asked(store, 6)
        let h = UIHarness(size: float2(720, 600)) { CharacterGallery(store: store) }
        h.settle()
        self.button(h, "New Character")?.action?()
        let cards = h.all(CharacterCard.self).filter(\.mounted)
        cards.first { $0.item.name == "Mia" }?.chat()
        cards.first { $0.item.name == "Theo" }?.edit()
        cards.first { $0.item.name == "Luna" }?.use()
        self.button(h, "New Group Chat")?.action?()
        self.button(h, "Close")?.action?()
        wait(for: [done], timeout: 2)
        XCTAssertEqual(actions(), [.newCharacter, .chat(Self.mia), .edit(Self.theo), .useTemplate(Self.template), .startPicking, .closeGallery])
    }

    func testPickingAGroupChatsCast() {
        let store = self.galleryStore()
        store.sheets.picking = true
        store.sheets.pickedCount = 1
        (store.item("mine:" + Self.mia) as CharacterCardItem?)?.picked = true
        let h = UIHarness(size: float2(720, 600)) { CharacterGallery(store: store) }
        h.settle()
        let shown = self.texts(h)
        XCTAssertTrue(shown.contains("Who's in the group chat? Pick two to four."))
        XCTAssertFalse(shown.contains("Start from a template"), "templates are not cast")
        XCTAssertFalse(shown.contains("New Group Chat"))
        XCTAssertTrue(self.button(h, "Start Group Chat")?.isDisabled ?? false, "one is not a group")
        store.sheets.pickedCount = 2
        store.sheets.startTitle = "Start Group Chat (2)"
        h.settle()
        XCTAssertFalse(self.button(h, "Start Group Chat (2)")?.isDisabled ?? true)
        let (done, actions) = self.asked(store, 2)
        h.all(CharacterCard.self).first { $0.mounted && $0.item.name == "Theo" }?.togglePick()
        self.button(h, "Start Group Chat (2)")?.action?()
        wait(for: [done], timeout: 2)
        XCTAssertEqual(actions(), [.togglePick(Self.theo), .startGroup])
    }

    func testTheGalleryLooksAsRecorded() {
        let store = self.galleryStore()
        let h = UIHarness(size: float2(720, 600)) { CharacterGallery(store: store) }
        h.context.setTheme(.light)
        defer { h.context.setTheme(.light) }
        h.settle()
        assertSnapshot(h.snapshot(), named: "character-gallery-light", testCase: self)
        h.context.setTheme(.dark)
        h.settle()
        assertSnapshot(h.snapshot(), named: "character-gallery-dark", testCase: self)
    }

    // MARK: The editor

    func testTheEditorShowsTheCharacter() {
        let store = self.formStore()
        let h = UIHarness(size: float2(560, 680)) { CharacterEditor(store: store) }
        h.settle()
        let shown = self.texts(h)
        for text in ["Edit Mia", "Persona", "Occupation", "Barista", "Barista: a hint", "Backstory", "Delete", "Cancel", "Save", "Save & Chat"] {
            XCTAssertTrue(shown.contains(text), "shows \(text)")
        }
        XCTAssertFalse(self.button(h, "Save")?.isDisabled ?? true)
        XCTAssertTrue(h.all(TextField.self).contains { $0.mounted && $0.text == "Mia" }, "the name field")
    }

    func testANewCharacterWithoutANameCannotBeSaved() {
        let store = self.formStore(isNew: true)
        store.form.name = ""
        store.form.canSave = false
        store.form.problems = "Add a name."
        let h = UIHarness(size: float2(560, 680)) { CharacterEditor(store: store) }
        h.settle()
        let shown = self.texts(h)
        XCTAssertTrue(shown.contains("New Character"))
        XCTAssertTrue(shown.contains("Add a name."))
        XCTAssertFalse(shown.contains("Delete"), "nothing to delete yet")
        XCTAssertTrue(self.button(h, "Save")?.isDisabled ?? false)
        XCTAssertTrue(self.button(h, "Save & Chat")?.isDisabled ?? false)
    }

    func testTheEditorAsksTheApp() {
        let store = self.formStore()
        let (done, actions) = self.asked(store, 9)
        let h = UIHarness(size: float2(560, 3600)) { CharacterEditor(store: store) }
        h.settle()
        h.all(TraitChip.self).first { $0.mounted && $0.item.label == "Artist" }?.toggle()
        h.all(TraitSectionHeader.self).first { $0.mounted && $0.item.title == "Face" }?.toggle()
        h.all(PortraitThumb.self).first { $0.mounted && $0.item.name == "portrait-a.png" }?.select()
        h.all(CharacterLoRARow.self).first(where: \.mounted)?.remove()
        self.button(h, "Make Training Pictures")?.action?()
        self.button(h, "Delete")?.action?()
        self.button(h, "Save & Chat")?.action?()
        let editor = h.all(CharacterEditor.self).first(where: \.mounted)!
        editor.checkInItems().compactMap { $0 as? MenuItem }.first?.action?()
        editor.variantItems().compactMap { $0 as? MenuItem }.last?.action?()
        wait(for: [done], timeout: 2)
        XCTAssertEqual(actions(), [.toggleTrait("occupation/artist"), .toggleSection("face"), .selectPortrait("portrait-a.png"),
                                   .removeLoRA(0), .makeTrainingPictures, .delete, .save(chat: true), .setCheckIn(0),
                                   .setVariant("juggernaut")])
    }

    func testTheTrainingSectionSaysWhyItWaits() {
        let store = self.formStore(isNew: true)
        store.form.trainingState = "unsaved"
        let h = UIHarness(size: float2(560, 3600)) { CharacterEditor(store: store) }
        h.settle()
        XCTAssertTrue(self.texts(h).contains("Save the character first."))
        XCTAssertNil(self.button(h, "Make Training Pictures"))
        store.form.trainingState = "unsupported"
        h.settle()
        XCTAssertTrue(self.texts(h).contains("LoRA training is for SDXL and MiniMax characters."))
    }

    func testAnAlertInTheEditorAnswersByPlace() {
        let store = self.formStore()
        store.sheets.alertTitle = "Delete “Mia”?"
        store.sheets.alertButtons = [CharacterAlertButton(id: 0, label: "Delete", role: "destructive"),
                                     CharacterAlertButton(id: 1, label: "Cancel", role: "cancel")]
        let buttons = CharacterEditor.alertButtons(store).compactMap { $0 as? Button }
        XCTAssertEqual(buttons.count, 2)
        let (done, actions) = self.asked(store, 1)
        buttons[0].action?()
        wait(for: [done], timeout: 2)
        XCTAssertEqual(actions(), [.answerAlert(0)])
    }

    func testTheEditorLooksAsRecorded() {
        let store = self.formStore()
        let h = UIHarness(size: float2(560, 680)) { CharacterEditor(store: store) }
        h.context.setTheme(.light)
        defer { h.context.setTheme(.light) }
        h.settle()
        assertSnapshot(h.snapshot(), named: "character-editor-light", testCase: self)
        h.context.setTheme(.dark)
        h.settle()
        assertSnapshot(h.snapshot(), named: "character-editor-dark", testCase: self)
    }

    // MARK: The creator

    func testTheCreatorGoesStepByStep() {
        let store = self.formStore(isNew: true)
        let h = UIHarness(size: float2(640, 660)) { CharacterCreator(store: store) }
        h.settle()
        var shown = self.texts(h)
        for text in ["Mia", "Step 1 of 6: Basics", "Surprise Me", "Write Details", "Who they are", "Basics", "Look", "Voice", "Next", "Cancel"] {
            XCTAssertTrue(shown.contains(text), "shows \(text)")
        }
        XCTAssertFalse(shown.contains("Back"), "the first step has no Back")
        XCTAssertTrue(self.button(h, "Write Details")?.isDisabled ?? false, "no chat model")
        store.form.step = 4
        store.form.stepTitle = "Step 5 of 6: Photo"
        store.form.nextTitle = "Skip"
        store.form.nextProminent = false
        h.settle()
        shown = self.texts(h)
        for text in ["Drawn as", "Profile photo", "Make 4 More", "Import Artwork…", "Back", "Skip"] {
            XCTAssertTrue(shown.contains(text), "the photo step shows \(text)")
        }
        XCTAssertFalse(shown.contains("Who they are"))
        store.form.step = 5
        store.form.isLast = true
        h.settle()
        shown = self.texts(h)
        XCTAssertTrue(shown.contains("Create") && shown.contains("Create & Chat"), "the last step creates")
        XCTAssertTrue(shown.contains("Make Another"))
        let (done, actions) = self.asked(store, 4)
        h.all(CreatorStepTab.self).first { $0.mounted && $0.index == 1 }?.go()
        self.button(h, "Back")?.action?()
        self.button(h, "Surprise Me")?.action?()
        self.button(h, "Create & Chat")?.action?()
        wait(for: [done], timeout: 2)
        XCTAssertEqual(actions(), [.step(1), .back, .surprise, .save(chat: true)])
    }

    func testTheCreatorLooksAsRecorded() {
        let store = self.formStore(isNew: true)
        let h = UIHarness(size: float2(640, 660)) { CharacterCreator(store: store) }
        h.context.setTheme(.light)
        defer { h.context.setTheme(.light) }
        h.settle()
        assertSnapshot(h.snapshot(), named: "character-creator-light", testCase: self)
        h.context.setTheme(.dark)
        h.settle()
        assertSnapshot(h.snapshot(), named: "character-creator-dark", testCase: self)
    }

    // MARK: The memory sheet

    private func memoryStore() -> CharactersStore {
        let store = CharactersStore()
        let m = store.memory
        m.title = "Mia's Memory"
        m.avatar.setName("Mia")
        m.stage = "flirting"
        m.affection = 47
        m.mood = "curious"
        m.summary = "You met on a rainy Tuesday and talked about painting until closing time."
        m.spent = "Spent on this character so far (memory updates, portraits and photos): $0.04"
        m.factsEmpty = false
        m.albumEmpty = false
        let facts = ["Works nights as a nurse and hates mornings", "Has a dog called Biscuit"].enumerated().map { i, text -> (String, AnyObject) in
            let f = MemoryFactItem(id: "fact:\(i)")
            f.text = text
            return ("fact:\(i)", f)
        }
        store.setList("facts", facts.map { $0.0 }, items: facts)
        let album = (0 ..< 3).map { i -> (String, AnyObject) in
            let a = AlbumEntryItem(id: "album:\(i)")
            a.date = "Dec \(18 - i), 2026"
            a.image = Self.picture(0.1 + CGFloat(i) * 0.2)
            a.hasImage = true
            a.reusable = true
            return ("album:\(i)", a)
        }
        store.setItems(album)
        store.setList("album", ["arow:" + album.map { $0.0 }.joined(separator: "|")])
        return store
    }

    func testTheMemorySheetShowsWhatTheyKnow() {
        let store = self.memoryStore()
        let h = UIHarness(size: float2(560, 680)) { CharacterMemorySheet(store: store) }
        h.settle()
        let shown = self.texts(h)
        for text in ["Mia's Memory", "Relationship", "Works nights as a nurse and hates mornings", "Has a dog called Biscuit",
                     "Album", "Dec 18, 2026", "Your story so far", "Save"] {
            XCTAssertTrue(shown.contains(text), "shows \(text)")
        }
        XCTAssertFalse(shown.contains("Nothing yet. They pick things up as you chat."))
        XCTAssertTrue(self.button(h, "Add")?.isDisabled ?? false, "nothing typed")
        let (done, actions) = self.asked(store, 3)
        h.all(MemoryFactRow.self).first { $0.mounted && $0.item.text == "Has a dog called Biscuit" }?.forget()
        let thumb = h.all(AlbumThumb.self).first(where: \.mounted)!
        XCTAssertEqual(thumb.menuItems().compactMap { $0 as? MenuItem }.count, 2, "Open and Use This Look Again")
        thumb.open()
        self.button(h, "Save")?.action?()
        wait(for: [done], timeout: 2)
        XCTAssertEqual(actions(), [.forgetFact("fact:1"), .openAlbumItem("album:0"), .saveMemory])
    }

    func testTheMemorySheetLooksAsRecorded() {
        let store = self.memoryStore()
        let h = UIHarness(size: float2(560, 680)) { CharacterMemorySheet(store: store) }
        h.context.setTheme(.light)
        defer { h.context.setTheme(.light) }
        h.settle()
        assertSnapshot(h.snapshot(), named: "character-memory-light", testCase: self)
        h.context.setTheme(.dark)
        h.settle()
        assertSnapshot(h.snapshot(), named: "character-memory-dark", testCase: self)
    }

    // MARK: The design system

    func testTheSheetsTakeTheirColoursFromTheTheme() throws {
        try DesignLint.assertThemeColours([.init("Sources/MGStudios")])
    }

    // MARK: The avatar

    func testTheAvatarIsAnInitialOnTheNamesHue() {
        let a = CharacterAvatarModel()
        a.setName("  zoë")
        XCTAssertEqual(a.initial, "Z")
        XCTAssertEqual(a.hue, CharacterAvatarModel.hue("  zoë"), "stable for a name")
        a.setName("")
        XCTAssertEqual(a.initial, "?")
    }
}
