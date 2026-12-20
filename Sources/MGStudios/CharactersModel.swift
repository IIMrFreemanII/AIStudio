import AppKit
import Foundation
import MetalGraphicsLib
import MGChat
import MGSurfaces
import ReactiveUI

// The Characters studio's sheets, drawn by MetalGraphics (docs/metalgraphics-migration-plan.md, phase 5.6): the
// gallery, the editor, the six-step creator and the memory sheet. The truth stays in the app's `CharactersModel`
// on main; its bridge mirrors what these sheets show into the models below, reads back what their fields write, and
// does what their buttons ask (`CharactersAction`).

/// Which character sheets are up, the gallery's state, and an alert asked while one is up.
@Model
public final class CharacterSheetsModel {
    // The gallery (File ▸ New Character Chat…)
    public var galleryShown: Bool = false
    /// Choosing who is in a new group chat: the cards tick in and out.
    public var picking: Bool = false
    public var pickedCount: Int = 0
    public var startTitle: String = "Start Group Chat"
    public var hasMine: Bool = false
    /// Two or more characters: New Group Chat can go.
    public var canGroup: Bool = false
    public var groupHelp: String = "Make at least two characters for a group chat"

    // The sheets over the window, or over the gallery while it is up (a sheet on a sheet, as AppKit stacks them).
    public var editorShown: Bool = false
    public var editorInGallery: Bool = false
    public var creatorShown: Bool = false
    public var creatorInGallery: Bool = false
    public var memoryShown: Bool = false
    public var memoryInGallery: Bool = false

    /// An alert model code asked (`AlertPresenting`) while the editor, the creator or the memory sheet is up: the
    /// window under a sheet takes no input, so it is drawn in the sheet.
    public var alertShown: Bool = false
    public var alertTitle: String = ""
    public var alertMessage: String = ""
    public var alertButtons: [CharacterAlertButton] = []

    /// Frames in their window (x, y, width, height): the Studio agent's anchors.
    public var newCharacterFrame: SIMD4<Float> = .zero
    public var trainingMakeFrame: SIMD4<Float> = .zero
    public var trainingTrainFrame: SIMD4<Float> = .zero

    public init() {}
}

/// One button of a sheet's alert: its place in the alert's actions, its label and role ("cancel", "destructive" or "").
public struct CharacterAlertButton: Equatable, Sendable, Identifiable {
    public var id: Int
    public var label: String
    public var role: String

    public init(id: Int, label: String, role: String) {
        self.id = id
        self.label = label
        self.role = role
    }
}

/// One choice of a menu: its value and title, the chosen one checked.
public struct CharacterChoice: Equatable, Sendable {
    public var id: String
    public var title: String
    public var checked: Bool

    public init(id: String, title: String, checked: Bool = false) {
        self.id = id
        self.title = title
        self.checked = checked
    }
}

/// The character the editor or the creator edits: an unsaved copy, as the bridge mirrors it. The fields a control
/// writes come back to the bridge; the rest it computes.
@Model
public final class CharacterFormModel {
    public var isNew: Bool = true
    /// "New Character" or "Edit Mia".
    public var title: String = "New Character"

    // Persona
    public var name: String = ""
    public var age: Int = 25
    public var gender: String = "woman"
    /// The creator's gender picker: "woman", "man", "non-binary", or "other" for a gender typed in the editor.
    public var genderChoice: String = "woman"
    public var customGender: Bool = false
    public var backstory: String = ""
    public var greeting: String = ""
    public var look: String = ""
    public var personality: String = ""
    public var speakingStyle: String = ""
    public var likes: String = ""
    /// Show 18+ options (a setting for every character).
    public var adult: Bool = false

    // Chat
    public var temperature: Double = 0.8
    public var topP: Double = 0.95
    public var initiative: Int = 2
    public var checkInTitle: String = "Never"
    public var checkInChoices: [CharacterChoice] = []
    public var sendsPhotos: Bool = true
    public var sendsVideos: Bool = true
    public var sendsVoice: Bool = true
    public var sendsTalk: Bool = true
    public var photosHaveModes: Bool = false
    public var fastPhotos: Bool = true
    /// "fastest", "fast" or "quality".
    public var videoSpeed: String = "fastest"

    // Photos
    /// "photoreal" or "anime".
    public var style: String = "photoreal"
    /// "sdxl", "chroma" or "minimax".
    public var family: String = "sdxl"
    public var takesLibraryModels: Bool = true
    public var takesLoRAs: Bool = true
    public var variantTitle: String = "SDXL base"
    public var variantHelp: String = ""
    /// The base model, then the Models library's fine-tunes of the family.
    public var variantChoices: [CharacterChoice] = []
    /// The Models library's LoRAs of the family.
    public var loraChoices: [CharacterChoice] = []
    public var canAddLoRA: Bool = false
    public var addLoRAShown: Bool = false
    public var addLoRAHelp: String = ""
    /// What one photo may cost without asking, for every character.
    public var autoUSD: Double = 0.05
    public var autoUSDText: String = "$0.05"
    /// The creator's photo step: "From their look: …".
    public var fullLook: String = ""

    // Voice
    public var voice: String = ""
    /// "qwen3-tts" or "breeze-tts".
    public var voiceEngine: String = "qwen3-tts"
    public var samplesEmpty: Bool = true
    public var makeVoiceTitle: String = "Make a Voice Sample"
    public var canMakeVoice: Bool = false
    public var makeVoiceHelp: String = ""
    public var voiceRunning: Bool = false
    public var voiceProblem: String = ""
    public var voiceFooter: String = ""

    // The profile photo
    public var portraitsEmpty: Bool = true
    public var makePhotosTitle: String = "Make 4 Photos"
    public var canMakePhotos: Bool = false
    public var makePhotosHelp: String = ""
    public var photosRunning: Bool = false
    public var photosProgress: String = ""
    public var photosProblem: String = ""
    public var photosFooter: String = ""

    // The character LoRA: "unsaved", "unsupported" or "ready".
    public var trainingState: String = "unsaved"
    public var hasPictures: Bool = false
    public var makePicturesTitle: String = "Make Training Pictures"
    public var canMakePictures: Bool = false
    public var makePicturesHelp: String = ""
    public var canTrain: Bool = false
    public var trainHelp: String = ""
    public var trainingRunning: Bool = false
    public var trainingStatus: String = ""
    public var trainingSummary: String = ""
    public var trainingError: String = ""
    /// The cost sheet of a training step, over the editor.
    public var gateShown: Bool = false

    // Saving
    /// What stops a save, one per line ("" when it can go).
    public var problems: String = ""
    public var canSave: Bool = false
    public var deletable: Bool = false

    // The creator
    public var step: Int = 0
    public var stepTitle: String = "Step 1 of 6: Basics"
    public var isLast: Bool = false
    /// The creator shows the problems on the first and last steps, or after a failed save.
    public var showProblems: Bool = true
    public var nextTitle: String = "Next"
    public var nextProminent: Bool = true
    public var writing: Bool = false
    public var writingPhase: String = ""
    /// What Surprise Me or Write Details said, or why writing failed (`writeFailed`).
    public var writeNote: String = ""
    public var writeFailed: Bool = false
    public var canWrite: Bool = false
    public var writeHelp: String = ""

    /// The creator's header picture.
    public let avatar: CharacterAvatarModel = CharacterAvatarModel()

    public init() {}
}

/// What a character remembers about the user, as the memory sheet edits it.
@Model
public final class CharacterMemoryModel {
    public var title: String = "Character's Memory"
    public let avatar: CharacterAvatarModel = CharacterAvatarModel()
    /// "strangers", "flirting", "dating" or "partners".
    public var stage: String = "strangers"
    public var affection: Double = 20
    public var mood: String = ""
    public var newFact: String = ""
    public var factsEmpty: Bool = true
    public var albumEmpty: Bool = true
    public var summary: String = ""
    public var spent: String = ""

    public init() {}
}

/// A card in the gallery: one of your characters (or a template), and its tick while a group chat's cast is chosen.
@Model
public final class CharacterCardItem {
    public var id: String = ""
    public var name: String = ""
    /// "25 · woman".
    public var detail: String = ""
    public var personality: String = ""
    public var mine: Bool = true
    public var picked: Bool = false
    /// Four are ticked: only ticked ones can change.
    public var pickable: Bool = true
    public var pickHelp: String = ""
    public let avatar: CharacterAvatarModel = CharacterAvatarModel()

    public init(id: String) { self.id = id }
}

/// A character's picture: their profile photo (a square from its top, so the face shows), or their initial on a
/// colour from their name.
@Model
public final class CharacterAvatarModel {
    public var initial: String = "?"
    /// A palette hue's place among `CharacterAvatar.hues`, from the name.
    public var hue: Int = 0
    public var image: NSImage = NSImage()
    public var hasPhoto: Bool = false

    public init() {}

    /// The initial and hue of a name, as the SwiftUI avatar drew them.
    public func setName(_ name: String) {
        let initial = String(name.trimmingCharacters(in: .whitespaces).first ?? "?").uppercased()
        if initial != self.initial { self.initial = initial }
        let hue = CharacterAvatarModel.hue(name)
        if hue != self.hue { self.hue = hue }
    }

    /// A stable place for a name (Swift's own hash changes on every launch).
    public static func hue(_ name: String) -> Int {
        let sum = name.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) % 100_003 }
        return sum % 8
    }
}

/// An entry of a trait group's list: a look section's header ("section"), a category of chips ("category") or a
/// line of text ("note").
@Model
public final class TraitEntryItem {
    public var id: String = ""
    public var kind: String = "category"
    public var title: String = ""
    /// A category's "up to 3", a section's "2 picked".
    public var detail: String = ""
    /// A section is open.
    public var open: Bool = true
    /// The hint of the latest pick, and of the chip under the pointer (which wins while there).
    public var pickHint: String = ""
    public var hoverHint: String = ""
    /// The chips, row by row (laid out by width: TODO use the library's wrapping layout when it lands, plan 5.2),
    /// fixed for the entry's id.
    public var chipRows: [[String]] = []
    /// Picture tiles rather than chips.
    public var tiles: Bool = false

    public init(id: String) { self.id = id }
}

/// One option: a chip (with a colour swatch or a symbol) or a picture tile.
@Model
public final class TraitChipItem {
    public var id: String = ""
    public var category: String = ""
    public var option: String = ""
    public var label: String = ""
    public var picked: Bool = false
    public var help: String = ""
    /// "Label: hint", shown under the row while hovered.
    public var hintLine: String = ""
    public var tile: NSImage = NSImage()
    public var hasTile: Bool = false
    public var swatch: SIMD4<Float> = .zero
    public var hasSwatch: Bool = false
    public var symbol: String = ""

    public init(id: String) { self.id = id }
}

/// A portrait candidate: the chosen one is their profile photo and their face in photos.
@Model
public final class PortraitItem {
    public var id: String = ""
    public var name: String = ""
    public var image: NSImage = NSImage()
    public var hasImage: Bool = false
    public var selected: Bool = false

    public init(id: String) { self.id = id }
}

/// A voice sample: its file and whether it is the one cloned.
@Model
public final class VoiceSampleItem {
    public var id: String = ""
    public var name: String = ""
    public var label: String = ""
    public var url: URL = URL(fileURLWithPath: "/")
    public var chosen: Bool = false

    public init(id: String) { self.id = id }
}

/// One of the character's LoRAs: which one and how strongly.
@Model
public final class LoRAItem {
    public var id: String = ""
    public var index: Int = 0
    public var title: String = "Pick a LoRA"
    public var strength: Double = 1
    public var strengthText: String = "1.00"
    public var help: String = ""

    public init(id: String) { self.id = id }
}

/// A training picture, picked (trained on) or left out.
@Model
public final class TrainingPictureItem {
    public var id: String = ""
    public var file: String = ""
    public var image: NSImage = NSImage()
    public var hasImage: Bool = false
    public var picked: Bool = true

    public init(id: String) { self.id = id }
}

/// Something the character knows about the user.
@Model
public final class MemoryFactItem {
    public var id: String = ""
    public var text: String = ""

    public init(id: String) { self.id = id }
}

/// A photo, video or voice note in the character's album.
@Model
public final class AlbumEntryItem {
    public var id: String = ""
    public var date: String = ""
    public var image: NSImage = NSImage()
    public var hasImage: Bool = false
    /// A photo or video: its look can be used again.
    public var reusable: Bool = false

    public init(id: String) { self.id = id }
}

/// What the sheets ask main to do; characters are named by their id, list rows by theirs.
public enum CharactersAction: Equatable, Sendable {
    // The gallery
    case closeGallery
    case newCharacter
    case useTemplate(String)
    case chat(String)
    case edit(String)
    case startPicking
    case cancelPicking
    case togglePick(String)
    case startGroup
    // The editor and the creator
    case cancelEdit
    /// Save, or Create; `chat` opens a chat with them after.
    case save(chat: Bool)
    case delete
    case toggleTrait(String)
    case toggleSection(String)
    case setCheckIn(Int)
    case setVariant(String)
    case addLoRA
    case setLoRA(Int, String)
    case setLoRAStrength(Int, Double)
    case removeLoRA(Int)
    case makePortraits
    case cancelPortraits
    case importArtwork
    case selectPortrait(String)
    case deletePortrait(String)
    case makeVoiceSample
    case useVoiceSample(String)
    case deleteVoiceSample(String)
    case makeTrainingPictures
    case redrawTrainingPicture(String)
    case toggleTrainingPicture(String)
    case trainLoRA
    case cancelTraining
    case runGate
    case cancelGate
    // The creator
    case step(Int)
    case next
    case back
    case surprise
    case writeDetails
    case stopWriting
    // The memory sheet
    case cancelMemory
    case saveMemory
    case addFact
    case forgetFact(String)
    case openAlbumItem(String)
    case reuseAlbumItem(String)
    // An alert in a sheet: its button by place.
    case answerAlert(Int)
}

/// The sheets' models, their lists and the way back to main. Thread-safe: the trees read it on their own thread.
public final class CharactersStore: @unchecked Sendable {
    public static let shared = CharactersStore()

    public let sheets: CharacterSheetsModel
    public let form: CharacterFormModel
    public let memory: CharacterMemoryModel
    /// The training step's cost sheet, presented over the editor (`CostGatePanel` on a store of its own, so the
    /// window's gate and its commands are not this one).
    public let gate = SheetsStore()

    private let lock = NSLock()
    private var lists: [String: [String]] = [:]
    private var items: [String: AnyObject] = [:]
    private var observers: [String: ModelObservers] = [:]
    private var perform: @MainActor @Sendable (CharactersAction) -> Void = { _ in }

    public init(sheets: CharacterSheetsModel = CharacterSheetsModel(), form: CharacterFormModel = CharacterFormModel(),
                memory: CharacterMemoryModel = CharacterMemoryModel()) {
        self.sheets = sheets
        self.form = form
        self.memory = memory
    }

    /// The list's readers: notified when its rows change.
    public func changes(_ list: String) -> ModelObservers {
        self.lock.withLock {
            if let o = self.observers[list] { return o }
            let o = ModelObservers()
            self.observers[list] = o
            return o
        }
    }

    public func rows(_ list: String) -> [ModelsRowID] { self.lock.withLock { (self.lists[list] ?? []).map(ModelsRowID.init) } }

    public func ids(_ list: String) -> [String] { self.lock.withLock { self.lists[list] ?? [] } }

    public func item<T: AnyObject>(_ id: String, as type: T.Type = T.self) -> T? { self.lock.withLock { self.items[id] as? T } }

    /// Items not in a list (a grid's cells, trait chips), by id.
    public func setItems(_ new: [(String, AnyObject)]) {
        self.lock.withLock { for (id, item) in new { self.items[id] = item } }
    }

    /// The list's rows, in order; `items` are kept by their id (an id no list or `setItems` holds any more stays
    /// until `prune`).
    public func setList(_ list: String, _ ids: [String], items: [(String, AnyObject)] = []) {
        let changed: Bool = self.lock.withLock {
            for (id, item) in items { self.items[id] = item }
            let changed = self.lists[list] != ids
            self.lists[list] = ids
            return changed
        }
        if changed { self.changes(list).notify() }
    }

    /// Drops the items whose id `keep` refuses.
    public func prune(keeping keep: (String) -> Bool) {
        self.lock.withLock { self.items = self.items.filter { keep($0.key) } }
    }

    public func setActions(perform: @escaping @MainActor @Sendable (CharactersAction) -> Void) {
        self.lock.withLock { self.perform = perform }
    }

    public func request(_ action: CharactersAction) {
        let perform = self.lock.withLock { self.perform }
        DispatchQueue.main.async { perform(action) }
    }
}

/// A list of the store's, refreshed from it by hand (a list over a store's array); `make` builds a row by its id.
@Component
public final class CharacterRows: SingleChildElement {
    let store: CharactersStore
    let list: String
    let make: (String) -> UIElement
    @State var rows: [ModelsRowID] = []

    public init(store: CharactersStore, list: String, make: @escaping (String) -> UIElement) {
        self.store = store
        self.list = list
        self.make = make
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VList(alignment: .leading, spacing: 8, items: self.rows) { row in self.make(row.id) }
    }

    public override func onMount(_ context: UIContext) {
        self.store.changes(self.list).add(self, token: 0)
        self.refresh()
    }

    public override func onUnmount(_ context: UIContext) { self.store.changes(self.list).remove(self) }
    public override func __modelDidChange(_ token: Int, _ animated: Bool) { self.refresh() }

    private func refresh() {
        let rows = self.store.rows(self.list)
        if rows != self.rows { self.rows = rows }
    }
}

/// The same, across: a horizontal list.
@Component
public final class CharacterRowsAcross: SingleChildElement {
    let store: CharactersStore
    let list: String
    let spacing: Float
    let make: (String) -> UIElement
    @State var rows: [ModelsRowID] = []

    public init(store: CharactersStore, list: String, spacing: Float = 10, make: @escaping (String) -> UIElement) {
        self.store = store
        self.list = list
        self.spacing = spacing
        self.make = make
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        HList(alignment: .top, spacing: self.spacing, items: self.rows) { row in self.make(row.id) }
    }

    public override func onMount(_ context: UIContext) {
        self.store.changes(self.list).add(self, token: 0)
        self.refresh()
    }

    public override func onUnmount(_ context: UIContext) { self.store.changes(self.list).remove(self) }
    public override func __modelDidChange(_ token: Int, _ animated: Bool) { self.refresh() }

    private func refresh() {
        let rows = self.store.rows(self.list)
        if rows != self.rows { self.rows = rows }
    }
}

/// A row of cells whose ids are fixed: a grid's row (`"<prefix>:<id>|<id>…"`), a row of chips.
@Component
public final class CharacterCellRow: SingleChildElement {
    let spacing: Float
    let make: (String) -> UIElement
    @State var cells: [ModelsRowID]

    public init(cells: [String], spacing: Float, make: @escaping (String) -> UIElement) {
        self.cells = cells.map(ModelsRowID.init)
        self.spacing = spacing
        self.make = make
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        HList(alignment: .top, spacing: self.spacing, items: self.cells) { cell in self.make(cell.id) }
    }

    /// A grid row's cells: what follows the prefix, split at "|".
    public static func cells(of row: String) -> [String] {
        guard let colon = row.firstIndex(of: ":") else { return [] }
        return row[row.index(after: colon)...].split(separator: "|").map(String.init)
    }
}

/// The SF Symbols the studios draw, as templates the role tints.
enum StudioIcons {
    static func symbol(_ name: String, size: CGFloat = 11) -> NSImage { ChatIcons.symbol(name, size: size) }
}
