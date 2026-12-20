import AIStudioLibrary
import AppKit
import CharacterCore
import Characters
import Foundation
import ImageIO
import MetalGraphicsLib
import MGStudios
import MGSurfaces
import MovieCore
import NodesRemote
import NodesStandard
import Observation

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// The character sheets (`CharactersStore`: the gallery, the editor, the creator and the memory sheet), on main
/// (docs/metalgraphics-migration-plan.md, phase 5.6). It opens a sheet when `CharactersModel` asks for one
/// (`showCharacterGallery`, `editingCharacter`, `creatingCharacter`, `memoryCharacter`), keeps the edited copy of the
/// character, mirrors it into the form, reads back what the fields write, and does what the buttons ask through the
/// model's own calls, as the SwiftUI sheets did. Alerts model code asks while a sheet is up are drawn in that sheet.
@MainActor
package final class CharactersBridge {
    package static var current: CharactersBridge?

    package typealias Companion = CharacterCore.Character

    /// Which sheet edits the copy.
    package enum Mode { case editor, creator }

    private weak var app: AppModel?
    private let store: CharactersStore
    private var sheets: CharacterSheetsModel { self.store.sheets }
    private var form: CharacterFormModel { self.store.form }
    private var memory: CharacterMemoryModel { self.store.memory }
    private var watchers: [ModelWatcher] = []
    private var mirroring = false
    private var mirrorPending = false

    // What is open
    private var galleryOpen = false
    private(set) var mode: Mode?
    private var editID: UUID?
    private(set) var draft = Companion(name: "", age: 25, gender: "woman")
    private(set) var isNew = true
    private var saveProblems: [String] = []
    private(set) var memoryID: UUID?
    private var memoryRefID: UUID?
    private(set) var memoryDraft = CharacterMemory()
    /// Choosing a group chat's cast, in the order ticked.
    private(set) var picks: [UUID]?

    // The creator
    private var rolledName = false
    private var saved = false
    private var writing: Task<Void, Never>?

    // Work for the open character
    private var portraitTask: Task<Void, Never>?
    private var voiceRunning = false
    private var photosProblem = ""
    private var voiceProblem = ""
    private var photosProgress = ""
    /// The look sections open; nil until one is folded (Hair and those with picks start open).
    private var openSections: Set<String>?
    /// The trained LoRA when the editor opened: a new one joins the copy.
    private var trainedLoRA: String?
    /// The training step's cost sheet, waiting for Run.
    private var gate: CostGate?

    // An alert in a sheet
    private var alertActions: [AlertAction] = []
    private var alertRouter: CharacterSheetAlerts?

    // Pictures, made off main
    private var images: [String: NSImage] = [:]
    private var loading: Set<String> = []
    private var anchorNames: Set<String> = []
    /// The LoRA rows whose sliders the bridge watches.
    private var watchedLoRAs: Set<ObjectIdentifier> = []

    /// The chips' row width: the editor's form and the creator's are not as wide.
    private var chipWidth: Double { self.mode == .creator ? 540 : 460 }

    package init(model: AppModel, store: CharactersStore = .shared) {
        self.app = model
        self.store = store
        store.setActions(perform: { [weak self] action in _ = self?.perform(action) })
        store.gate.setActions(perform: { [weak self] action in
            guard let self else { return }
            switch action {
            case .runGate: _ = self.perform(.runGate)
            case .cancelGate: _ = self.perform(.cancelGate)
            default: break
            }
        })
        for observers in [store.sheets.__observers(named: "*"), store.form.__observers(named: "*"),
                          store.memory.__observers(named: "*"), store.gate.gate.__observers(named: "*")] {
            let watcher = ModelWatcher { [weak self] in self?.treeChanged() }
            observers.add(watcher, token: 0)
            self.watchers.append(watcher)
        }
        let router = CharacterSheetAlerts(bridge: self, fallback: model.alerts)
        self.alertRouter = router
        model.charactersModel.alertsOverride = router
        self.mirror()
    }

    private var chars: CharactersModel? { self.app?.charactersModel }

    // MARK: Into the sheets

    package func mirror() {
        guard let chars else { return }
        let asked = withObservationTracking { () -> (Bool, CharacterEdit?, CharacterEdit?, CharacterRef?, [Companion], Int, [UUID: String]) in
            (chars.showCharacterGallery, chars.editingCharacter, chars.creatingCharacter, chars.memoryCharacter,
             chars.characters, chars.trainingRevision, chars.trainingStatus)
        } onChange: { [weak self] in
            Task { @MainActor in self?.scheduleMirror() }
        }
        let (gallery, editing, creating, remembering, _, _, _) = asked
        self.write {
            if gallery != self.galleryOpen {
                self.galleryOpen = gallery
                if gallery {
                    chars.sweepStaleDrafts()
                    chars.reloadCharacters()
                    self.picks = nil
                }
                self.sheets.galleryShown = gallery
            }
            if gallery { self.rebuildCards() }

            if let e = editing, e.id != self.editID {
                self.open(e, as: .editor)
            } else if editing == nil, self.mode == .editor {
                self.closeForm()
            }
            if let e = creating, e.id != self.editID {
                self.open(e, as: .creator)
            } else if creating == nil, self.mode == .creator {
                self.closeForm()
            }
            if let r = remembering, r.id != self.memoryRefID {
                self.openMemory(r)
            } else if remembering == nil, self.memoryRefID != nil {
                self.closeMemory()
            }
            if self.mode != nil { self.refreshTraining() }
        }
        self.updateAnchors()
    }

    private func scheduleMirror() {
        guard !self.mirrorPending else { return }
        self.mirrorPending = true
        DispatchQueue.main.async {
            self.mirrorPending = false
            self.mirror()
        }
    }

    private func write(_ body: () -> Void) {
        let was = self.mirroring
        self.mirroring = true
        body()
        self.mirroring = was
    }

    /// A sheet shows over the window, or over the gallery while it is up.
    private func present(_ window: ReferenceWritableKeyPath<CharacterSheetsModel, Bool>,
                         _ inGallery: ReferenceWritableKeyPath<CharacterSheetsModel, Bool>, _ on: Bool) {
        let over = on && self.galleryOpen
        put(self.sheets, inGallery, over)
        put(self.sheets, window, on && !over)
    }

    private func shown(_ window: KeyPath<CharacterSheetsModel, Bool>, _ inGallery: KeyPath<CharacterSheetsModel, Bool>) -> Bool {
        self.sheets[keyPath: window] || self.sheets[keyPath: inGallery]
    }

    // MARK: The gallery

    private func card(_ id: String, _ c: Companion, mine: Bool) -> CharacterCardItem {
        let item: CharacterCardItem = self.store.item(id) ?? CharacterCardItem(id: id)
        put(item, \.name, c.name.isEmpty ? "Unnamed" : c.name)
        put(item, \.detail, "\(c.age) · \(c.gender)")
        put(item, \.personality, c.fullPersonality)
        put(item, \.mine, mine)
        let picked = self.picks?.contains(c.id) ?? false
        put(item, \.picked, picked)
        put(item, \.pickable, picked || (self.picks?.count ?? 0) < 4)
        put(item, \.pickHelp, picked ? "Leave \(c.name) out" : (self.picks?.count ?? 0) >= 4 ? "A group chat has at most four characters" : "Add \(c.name)")
        self.setAvatar(item.avatar, name: c.name, photo: mine ? self.chars?.portraitURL(c) : nil)
        return item
    }

    private func rebuildCards() {
        guard let chars else { return }
        let mine = chars.characters.map { c -> (String, AnyObject) in ("mine:" + c.id.uuidString, self.card("mine:" + c.id.uuidString, c, mine: true)) }
        let templates = CharacterTemplates.all.map { t -> (String, AnyObject) in
            ("template:" + t.id.uuidString, self.card("template:" + t.id.uuidString, t, mine: false))
        }
        self.store.setItems(mine + templates)
        func pairs(_ ids: [String]) -> [String] {
            stride(from: 0, to: ids.count, by: 2).map { "pair:" + ids[$0 ..< min($0 + 2, ids.count)].joined(separator: "|") }
        }
        self.store.setList("mine", pairs(mine.map { $0.0 }))
        self.store.setList("templates", pairs(templates.map { $0.0 }))
        let count = chars.characters.count
        put(self.sheets, \.hasMine, count > 0)
        put(self.sheets, \.canGroup, count >= 2)
        put(self.sheets, \.groupHelp, count < 2 ? "Make at least two characters for a group chat" : "Chat with two to four of your characters at once")
        put(self.sheets, \.picking, self.picks != nil)
        let n = self.picks?.count ?? 0
        put(self.sheets, \.pickedCount, n)
        put(self.sheets, \.startTitle, n < 2 ? "Start Group Chat" : "Start Group Chat (\(n))")
    }

    // MARK: The editor and the creator

    private func open(_ e: CharacterEdit, as mode: Mode) {
        guard let chars else { return }
        // One copy at a time: the other sheet's request goes.
        if let was = self.mode, was != mode { self.closeForm(clearing: true) }
        self.mode = mode
        self.editID = e.id
        self.draft = e.character
        self.isNew = e.isNew
        self.saveProblems = []
        self.saved = false
        self.rolledName = false
        self.openSections = nil
        self.photosProblem = ""
        self.voiceProblem = ""
        self.photosProgress = ""
        self.trainedLoRA = chars.trainingSet(e.character.id).loraID
        put(self.form, \.step, 0)
        put(self.form, \.writeNote, "")
        put(self.form, \.writeFailed, false)
        put(self.form, \.writing, false)
        self.fillForm()
        self.rebuildTraits()
        self.refresh()
        if mode == .editor {
            self.present(\.editorShown, \.editorInGallery, true)
        } else {
            self.present(\.creatorShown, \.creatorInGallery, true)
        }
    }

    /// Closes the editor or the creator; `clearing` also clears the model's request.
    private func closeForm(clearing: Bool = false) {
        guard let mode = self.mode else { return }
        self.writing?.cancel()
        self.writing = nil
        self.gate = nil
        self.mode = nil
        self.editID = nil
        self.write {
            self.form.gateShown = false
            if self.sheets.alertShown { self.sheets.alertShown = false }
            self.alertActions = []
            self.present(\.editorShown, \.editorInGallery, false)
            self.present(\.creatorShown, \.creatorInGallery, false)
        }
        if clearing {
            if mode == .editor { self.chars?.editingCharacter = nil } else { self.chars?.creatingCharacter = nil }
        }
        self.updateAnchors()
    }

    /// Cancel, Escape or a click outside: an unsaved character takes the portraits and voices made for it along.
    private func cancelForm() {
        guard let mode, let chars else { return }
        if mode == .editor ? self.isNew : !self.saved { chars.discardDraft(self.draft.id) }
        self.closeForm(clearing: true)
    }

    /// Every field of the form from the copy.
    private func fillForm() {
        let c = self.draft, f = self.form
        put(f, \.isNew, self.isNew)
        put(f, \.name, c.name)
        put(f, \.age, c.age)
        put(f, \.gender, c.gender)
        let choices = ["woman", "man", "non-binary"]
        put(f, \.customGender, !choices.contains(c.gender))
        put(f, \.genderChoice, choices.contains(c.gender) ? c.gender : "other")
        put(f, \.backstory, c.backstory)
        put(f, \.greeting, c.greeting)
        put(f, \.look, c.look)
        put(f, \.personality, c.personality)
        put(f, \.speakingStyle, c.speakingStyle)
        put(f, \.likes, c.likes)
        put(f, \.voice, c.voice)
        put(f, \.voiceEngine, c.voiceEngine.rawValue)
        put(f, \.temperature, c.temperature)
        put(f, \.topP, c.topP)
        put(f, \.initiative, c.initiative)
        put(f, \.sendsPhotos, c.media.contains(.photo))
        put(f, \.sendsVideos, c.media.contains(.video))
        put(f, \.sendsVoice, c.media.contains(.voice))
        put(f, \.sendsTalk, c.media.contains(.talk))
        put(f, \.fastPhotos, c.fastPhotos)
        put(f, \.videoSpeed, c.videoSpeed.rawValue)
        put(f, \.style, c.artModel.style.rawValue)
        put(f, \.family, c.artModel.family.rawValue)
        put(f, \.adult, AppDefaults.shared.bool(forKey: CharactersModel.adultOptionsKey))
        if let chars {
            let usd = min(max(chars.characterAutoMediaUSD, 0.01), 0.50)
            put(f, \.autoUSD, usd)
        }
    }

    /// The fields the sheet's controls write, into the copy. True when the copy changed.
    private func readForm() -> Bool {
        let f = self.form
        var c = self.draft
        let before = c
        c.name = f.name
        c.age = min(max(f.age, 18), 99)
        if self.mode == .creator {
            if f.genderChoice != "other" { c.gender = f.genderChoice }
        } else {
            c.gender = f.gender
        }
        c.backstory = f.backstory
        c.greeting = f.greeting
        c.look = f.look
        c.personality = f.personality
        c.speakingStyle = f.speakingStyle
        c.likes = f.likes
        c.voice = f.voice
        c.voiceEngine = VoiceEngine(rawValue: f.voiceEngine) ?? c.voiceEngine
        c.temperature = f.temperature
        c.topP = f.topP
        c.initiative = min(max(f.initiative, 0), 10)
        let on: [CharacterCore.MediaKind: Bool] = [.photo: f.sendsPhotos, .video: f.sendsVideos, .voice: f.sendsVoice, .talk: f.sendsTalk]
        let media = CharacterCore.MediaKind.toggled.filter { on[$0] == true }
        if media != c.media.filter({ CharacterCore.MediaKind.toggled.contains($0) }) { c.media = media }
        c.fastPhotos = f.fastPhotos
        c.videoSpeed = ClipSpeed(rawValue: f.videoSpeed) ?? c.videoSpeed
        c.artModel.style = ArtModel.Style(rawValue: f.style) ?? c.artModel.style
        // Switching families drops the fine-tune and LoRAs: they only fit the model they were made for.
        if let family = ArtModel.Family(rawValue: f.family), family != c.artModel.family {
            c.artModel.family = family
            c.artModel.variant = nil
            c.loras = []
        }
        // The LoRA rows' sliders.
        for i in c.loras.indices {
            if let item: LoRAItem = self.store.item("lora:\(i)") { c.loras[i].strength = item.strength }
        }
        self.draft = c
        return c != before
    }

    /// Everything the sheet shows that follows from the copy.
    private func refresh() {
        guard let chars else { return }
        let c = self.draft, f = self.form
        put(f, \.title, self.isNew ? "New Character" : "Edit \(self.storedName ?? c.name)")
        put(f, \.name, c.name)
        put(f, \.gender, c.gender)
        let choices = ["woman", "man", "non-binary"]
        put(f, \.customGender, !choices.contains(c.gender))
        put(f, \.genderChoice, choices.contains(c.gender) ? c.gender : "other")
        put(f, \.deletable, !self.isNew)
        self.setAvatar(f.avatar, name: c.name, photo: chars.portraitURL(c))

        // Saving
        var problems = AgeGuard.problems(c)
        if c.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { problems.insert("Add a name.", at: 0) }
        let shown = self.saveProblems.isEmpty ? problems : self.saveProblems
        put(f, \.problems, shown.joined(separator: "\n"))
        put(f, \.canSave, problems.isEmpty)

        // The creator
        let step = f.step
        let last = step == CharacterCreator.stepTitles.count - 1
        put(f, \.stepTitle, "Step \(step + 1) of \(CharacterCreator.stepTitles.count): \(CharacterCreator.stepTitles[step])")
        put(f, \.isLast, last)
        put(f, \.showProblems, self.mode == .editor || step == 0 || last || !self.saveProblems.isEmpty)
        let skippable = step == 4 && c.selectedPortrait == nil
        put(f, \.nextTitle, skippable ? "Skip" : "Next")
        put(f, \.nextProminent, !skippable)
        put(f, \.canWrite, self.writing == nil && chars.hasChatModel)
        put(f, \.writeHelp, !chars.hasChatModel ? "Install a chat model on your GPU server first"
            : "Your chat model writes their story, personality, likes, texting style and first message from the options")
        put(f, \.fullLook, c.fullLook)

        // Chat
        put(f, \.photosHaveModes, c.photosHaveModes)
        put(f, \.checkInTitle, CheckIn.label(c.checkInHours))
        put(f, \.checkInChoices, CheckIn.choices.map { CharacterChoice(id: "\($0)", title: CheckIn.label($0), checked: $0 == c.checkInHours) })
        put(f, \.family, c.artModel.family.rawValue)
        put(f, \.autoUSDText, CostEstimate.format(f.autoUSD))

        // Photos: the fine-tune and the LoRAs, from the Models library.
        let family = c.artModel.family.libraryFamily
        let familyName = LoRASources.familyName(family)
        let library = chars.host.loraLibrary
        put(f, \.takesLibraryModels, c.artModel.family.takesLibraryModels)
        put(f, \.takesLoRAs, c.artModel.family.takesLoRAs)
        var variants = [CharacterChoice(id: "", title: RemoteNodes.baseTitle(family: family), checked: c.artModel.variant == nil)]
        variants += (library?.models(for: family) ?? []).map { CharacterChoice(id: $0.id, title: $0.title, checked: $0.id == c.artModel.variant) }
        if let v = c.artModel.variant, !variants.contains(where: { $0.id == v }) {
            variants.append(CharacterChoice(id: v, title: "Missing: \(v)", checked: true))
        }
        put(f, \.variantChoices, variants)
        put(f, \.variantTitle, variants.first { $0.checked }?.title ?? variants[0].title)
        put(f, \.variantHelp, "The \(familyName) fine-tune that draws their photos (from the Models library)")
        let loras = library?.loras(for: family) ?? []
        put(f, \.loraChoices, loras.map { CharacterChoice(id: $0.id, title: library?.loraTitle($0, for: family) ?? $0.title) })
        put(f, \.addLoRAShown, c.artModel.family.takesLoRAs && c.loras.count < CharacterArt.maxLoRAs)
        put(f, \.canAddLoRA, !loras.isEmpty)
        put(f, \.addLoRAHelp, loras.isEmpty ? "Add a \(familyName) LoRA in the Models library first"
            : "Add a LoRA that shapes their photos (up to \(CharacterArt.maxLoRAs))")
        let loraItems = c.loras.enumerated().map { i, l -> (String, AnyObject) in
            let item: LoRAItem = self.store.item("lora:\(i)") ?? LoRAItem(id: "lora:\(i)")
            if !self.watchedLoRAs.contains(ObjectIdentifier(item)), let watcher = self.watchers.first {
                self.watchedLoRAs.insert(ObjectIdentifier(item))
                item.__observers(named: "*").add(watcher, token: 0)
            }
            put(item, \.index, i)
            let title = loras.first { $0.id == l.lora }.map { library?.loraTitle($0, for: family) ?? $0.title }
                ?? (l.lora.isEmpty ? "Pick a LoRA" : "Missing: \(l.lora)")
            put(item, \.title, title)
            put(item, \.strength, l.strength)
            put(item, \.strengthText, String(format: "%.2f", l.strength))
            put(item, \.help, "A \(familyName) LoRA from the Models library")
            return ("lora:\(i)", item)
        }
        self.store.setList("loras", loraItems.map { $0.0 }, items: loraItems)

        // The profile photo
        let server = chars.gpuServer
        let running = self.portraitTask != nil
        put(f, \.portraitsEmpty, c.portraits.isEmpty)
        put(f, \.makePhotosTitle, c.portraits.isEmpty ? "Make 4 Photos" : "Make 4 More")
        put(f, \.canMakePhotos, server != nil && !running)
        put(f, \.makePhotosHelp, server == nil ? "Add a GPU server in Servers first" : "Draw 4 portraits from their look on your GPU server, then pick one")
        put(f, \.photosRunning, running)
        put(f, \.photosProgress, self.photosProgress)
        put(f, \.photosProblem, self.photosProblem)
        var photos = "Add a GPU server in Servers to draw their photo."
        if let server {
            photos = "The chosen portrait is their profile photo and their face in photos."
            if let each = chars.photoEstimate(server: server, family: c.artModel.family) {
                photos += " Making 4 costs about \(CostEstimate.format(4 * each))."
            }
        }
        put(f, \.photosFooter, photos)
        let folder = chars.characterStore.portraitsFolder(c.id)
        let portraits = c.portraits.map { name -> (String, AnyObject) in
            let id = "portrait:" + name
            let item: PortraitItem = self.store.item(id) ?? PortraitItem(id: id)
            put(item, \.name, name)
            put(item, \.selected, c.selectedPortrait == name)
            self.setPicture(folder.appendingPathComponent(name), pixels: 264, square: true) { [weak item] image in
                guard let item else { return }
                item.image = image
                item.hasImage = true
            }
            return (id, item)
        }
        self.store.setList("portraits", portraits.map { $0.0 }, items: portraits)

        // The voice
        put(f, \.samplesEmpty, c.voiceSamples.isEmpty)
        put(f, \.makeVoiceTitle, c.voiceSamples.isEmpty ? "Make a Voice Sample" : "Make Another")
        put(f, \.canMakeVoice, server != nil && !self.voiceRunning)
        put(f, \.makeVoiceHelp, server == nil ? "Add a GPU server in Servers first" : "Design a voice from the options and description, saying a sample sentence")
        put(f, \.voiceRunning, self.voiceRunning)
        put(f, \.voiceProblem, self.voiceProblem)
        var voice = "Add a GPU server in Servers to hear their voice."
        if let server {
            voice = "Voice messages and video messages clone the chosen sample. With none, the first voice message makes one."
            let line = "Hey you, I was just thinking about you. Call me when you're free tonight?"
            if let each = chars.mediaEstimate(.voice, character: c, text: line, server: server) {
                voice += " A voice message costs about \(CostEstimate.format(each))\(c.voiceSamples.isEmpty ? ", the first with its sample" : "")."
            }
            if c.voiceEngine == .breeze { voice += " Breeze TTS 2 is for research and non-commercial use only." }
        }
        put(f, \.voiceFooter, voice)
        let voices = chars.characterStore.voiceFolder(c.id)
        let samples = c.voiceSamples.enumerated().map { i, name -> (String, AnyObject) in
            let id = "sample:" + name
            let item: VoiceSampleItem = self.store.item(id) ?? VoiceSampleItem(id: id)
            put(item, \.name, name)
            put(item, \.label, "Voice sample \(i + 1)")
            put(item, \.url, voices.appendingPathComponent(name))
            put(item, \.chosen, c.selectedVoiceSample == name)
            return (id, item)
        }
        self.store.setList("samples", samples.map { $0.0 }, items: samples)

        self.refreshTraining()
        self.refreshPicks()
    }

    /// The stored character's name (the editor's title keeps it while the field changes).
    private var storedName: String? { self.isNew ? nil : self.chars?.characters.first { $0.id == self.draft.id }?.name }

    // MARK: The character LoRA

    private func refreshTraining() {
        guard let chars, self.mode != nil else { return }
        let c = self.draft, f = self.form
        let saved = chars.character(c.id) != nil && !self.isNew
        let supported = CharacterTraining.task(c.artModel.family) != nil
        put(f, \.trainingState, !saved ? "unsaved" : !supported ? "unsupported" : "ready")
        let set = chars.trainingSet(c.id)
        // A training that finished while the editor is open: its LoRA joins this copy too.
        if let id = set.loraID, id != self.trainedLoRA {
            self.trainedLoRA = id
            if !self.draft.loras.contains(where: { $0.lora == id }), self.draft.loras.count < CharacterArt.maxLoRAs {
                self.draft.loras.append(CharacterLoRA(lora: id, strength: CharacterTraining.loraStrength))
                self.refresh()
                return
            }
        }
        let running = chars.trainingTasks[c.id] != nil
        put(f, \.hasPictures, !set.pictures.isEmpty)
        put(f, \.makePicturesTitle, set.pictures.isEmpty ? "Make Training Pictures" : "Make 10 More")
        put(f, \.canMakePictures, !running && !c.portraits.isEmpty)
        put(f, \.makePicturesHelp, c.portraits.isEmpty ? "Make or pick a profile photo first: the pictures use its face"
            : "Draw varied pictures of them (angles, framings, outfits, places, light) with their face")
        put(f, \.canTrain, !running && set.canTrain)
        put(f, \.trainHelp, set.canTrain ? "Train a LoRA on the picked pictures on your GPU server"
            : "Pick \(CharacterTraining.minPicked)–\(CharacterTraining.maxPicked) pictures to train on")
        put(f, \.trainingRunning, running)
        put(f, \.trainingStatus, chars.trainingStatus[c.id] ?? "")
        var parts: [String] = []
        if !set.pictures.isEmpty { parts.append("\(set.picked.count) of \(set.pictures.count) picked") }
        let e = chars.trainingEstimate(c, pictures: set.pictures.isEmpty ? CharacterTraining.pictureCount : 10,
                                       picked: max(set.picked.count, CharacterTraining.minPicked))
        if let d = e.draw { parts.append("pictures ≈ " + CostEstimate.format(d)) }
        if let t = e.train { parts.append("training ≈ " + CostEstimate.format(t)) }
        if set.spentUSD > 0 { parts.append("spent " + CostEstimate.format(set.spentUSD)) }
        if let id = set.loraID, let item = chars.host.loraLibrary?.item(id) {
            parts.append("trained: \(item.title)" + (set.trigger.map { ", trigger \($0)" } ?? ""))
        }
        put(f, \.trainingSummary, parts.joined(separator: " · "))
        put(f, \.trainingError, set.error ?? "")
        let folder = chars.characterStore.trainingFolder(c.id)
        let revision = chars.trainingRevision
        var cells: [(String, AnyObject)] = []
        for p in set.pictures {
            let id = "train:" + p.file
            let item: TrainingPictureItem = self.store.item(id) ?? TrainingPictureItem(id: id)
            put(item, \.file, p.file)
            put(item, \.picked, p.picked)
            self.setPicture(folder.appendingPathComponent(p.file), pixels: 168, square: true, revision: revision) { [weak item] image in
                guard let item else { return }
                item.image = image
                item.hasImage = true
            }
            cells.append((id, item))
        }
        self.store.setItems(cells)
        let ids = cells.map { $0.0 }
        self.store.setList("training", stride(from: 0, to: ids.count, by: 5).map { "trow:" + ids[$0 ..< min($0 + 5, ids.count)].joined(separator: "|") })
    }

    // MARK: Traits

    /// The trait lists of every group, laid out for the sheet's width; again when the gender, the 18+ switch or a
    /// section's fold changes.
    private func rebuildTraits() {
        let c = self.draft
        let adult = AppDefaults.shared.bool(forKey: CharactersModel.adultOptionsKey)
        let genderKey = ["man", "woman"].contains(c.gender.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
            ? c.gender.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() : "any"
        let width = self.chipWidth
        func shown(_ cats: [CharacterOptions.Category]) -> [CharacterOptions.Category] {
            cats.filter { !CharacterOptions.options($0, gender: c.gender).isEmpty }
        }
        func category(_ cat: CharacterOptions.Category) -> (String, AnyObject) {
            let id = "cat:\(cat.id):\(genderKey):\(Int(width))"
            let entry: TraitEntryItem = self.store.item(id) ?? TraitEntryItem(id: id)
            put(entry, \.kind, "category")
            put(entry, \.title, cat.title)
            put(entry, \.detail, cat.max > 1 ? "up to \(cat.max)" : "")
            let options = CharacterOptions.options(cat, gender: c.gender)
            let photo = CharacterOptions.photoCategories.contains(cat.id)
            var widths: [(String, Double)] = []
            var chips: [(String, AnyObject)] = []
            for o in options {
                let chipID = "chip:\(cat.id)/\(o.id)"
                let chip: TraitChipItem = self.store.item(chipID) ?? TraitChipItem(id: chipID)
                put(chip, \.category, cat.id)
                put(chip, \.option, o.id)
                put(chip, \.label, o.label)
                let hint = CharacterOptions.hint(category: cat.id, option: o.id)
                put(chip, \.hintLine, hint.isEmpty ? o.label : "\(o.label): \(hint)")
                let tile = photo ? OptionImages.url(category: cat.id, option: o.id, gender: c.gender) : nil
                put(chip, \.hasTile, tile != nil)
                if let tile {
                    self.setPicture(tile, pixels: 224, square: false) { [weak chip] image in chip?.tile = image }
                }
                var extra = 0.0
                switch CharacterOptions.visual(category: cat.id, option: o.id) {
                case .swatch(let hex):
                    put(chip, \.swatch, Self.color(hex))
                    put(chip, \.hasSwatch, true)
                    put(chip, \.symbol, "")
                    extra = 17
                case .symbol(let name):
                    put(chip, \.hasSwatch, false)
                    put(chip, \.symbol, name)
                    extra = 16
                default:
                    put(chip, \.hasSwatch, false)
                    put(chip, \.symbol, "")
                }
                // A chip: its label in 11-point JetBrains Mono (0.6 em a character), 10 points each side.
                widths.append((chipID, tile != nil ? Double(TraitChip.tileWidth) : 20 + extra + Double(o.label.count) * 6.7))
                chips.append((chipID, chip))
            }
            self.store.setItems(chips)
            let spacing = photo ? 8.0 : 6.0
            var rows: [[String]] = [], row: [String] = [], used = 0.0
            for (chipID, w) in widths {
                if !row.isEmpty, used + spacing + w > width {
                    rows.append(row)
                    row = []
                    used = 0
                }
                used += (row.isEmpty ? 0 : spacing) + w
                row.append(chipID)
            }
            if !row.isEmpty { rows.append(row) }
            entry.chipRows = rows
            put(entry, \.tiles, photo && widths.contains { $0.1 == Double(TraitChip.tileWidth) })
            return (id, entry)
        }
        for group in [CharacterOptions.Group.basics, .personality, .habits, .voice] {
            let entries = shown(CharacterOptions.categories(group)).map(category)
            self.store.setList("traits:" + group.rawValue, entries.map { $0.0 }, items: entries)
        }
        // The look: its folding sections, the 18+ switch and, when it is on, the intimate details.
        var look: [(String, AnyObject)] = []
        for section in CharacterOptions.Section.allCases {
            let cats = shown(CharacterOptions.categories(section))
            guard !cats.isEmpty else { continue }
            let id = "section:" + section.rawValue
            let header: TraitEntryItem = self.store.item(id) ?? TraitEntryItem(id: id)
            put(header, \.kind, "section")
            put(header, \.title, section.title)
            let open = self.isOpen(section)
            put(header, \.open, open)
            look.append((id, header))
            if open { look += cats.map(category) }
        }
        let toggle: TraitEntryItem = self.store.item("adult") ?? TraitEntryItem(id: "adult")
        put(toggle, \.kind, "adult")
        look.append(("adult", toggle))
        if adult {
            let cats = shown(CharacterOptions.categories(.intimate))
            if !cats.isEmpty {
                let note: TraitEntryItem = self.store.item("note:intimate") ?? TraitEntryItem(id: "note:intimate")
                put(note, \.kind, "note")
                put(note, \.title, "18+ details: only written into photos that show them")
                look.append(("note:intimate", note))
                look += cats.map(category)
            }
        }
        self.store.setList("traits:look", look.map { $0.0 }, items: look)
        self.refreshPicks()
    }

    private func picks(_ section: CharacterOptions.Section) -> Int {
        CharacterOptions.categories(section).reduce(0) { $0 + (self.draft.traits[$1.id]?.count ?? 0) }
    }

    private func isOpen(_ section: CharacterOptions.Section) -> Bool {
        if let open = self.openSections { return open.contains(section.rawValue) }
        return section == .hair || self.picks(section) > 0
    }

    /// What is picked: the chips, each category's hint line and each section's count.
    private func refreshPicks() {
        let traits = self.draft.traits
        for cat in CharacterOptions.all {
            let picked = traits[cat.id] ?? []
            for o in cat.options {
                guard let chip: TraitChipItem = self.store.item("chip:\(cat.id)/\(o.id)") else { continue }
                let on = picked.contains(o.id)
                put(chip, \.picked, on)
                let hint = CharacterOptions.hint(category: cat.id, option: o.id)
                put(chip, \.help, (on ? "Drop “\(o.label)”" : "Pick “\(o.label)”") + (hint.isEmpty ? "" : ": \(hint)"))
            }
            let line: String = {
                guard let id = picked.last, let o = cat.options.first(where: { $0.id == id }) else { return "" }
                let hint = CharacterOptions.hint(category: cat.id, option: o.id)
                return hint.isEmpty ? o.label : "\(o.label): \(hint)"
            }()
            for key in ["man", "woman", "any"] {
                for width in [460, 540] {
                    if let entry: TraitEntryItem = self.store.item("cat:\(cat.id):\(key):\(width)") { put(entry, \.pickHint, line) }
                }
            }
        }
        for section in CharacterOptions.Section.allCases {
            if let header: TraitEntryItem = self.store.item("section:" + section.rawValue) {
                let n = self.picks(section)
                put(header, \.detail, n > 0 ? "\(n) picked" : "")
            }
        }
    }

    /// "#RRGGBB" as a colour (gray when it doesn't parse): a hair, eye or skin colour's own swatch.
    static func color(_ hex: String) -> SIMD4<Float> {
        guard hex.count == 7, hex.hasPrefix("#"), let v = UInt32(hex.dropFirst(), radix: 16) else {
            return SIMD4(0.5, 0.5, 0.5, 1) // design: an option's colour swatch, the option's own colour
        }
        return SIMD4(Float((v >> 16) & 0xFF) / 255, Float((v >> 8) & 0xFF) / 255, Float(v & 0xFF) / 255, 1) // design: the option's own colour
    }

    // MARK: The memory sheet

    private func openMemory(_ r: CharacterRef) {
        guard let chars else { return }
        self.memoryRefID = r.id
        self.memoryID = r.id
        self.memoryDraft = chars.characterStore.memory(r.id)
        let c = chars.character(r.id)
        let m = self.memoryDraft, s = self.memory
        put(s, \.title, "\(c?.name ?? "Character")'s Memory")
        self.setAvatar(s.avatar, name: c?.name ?? "?", photo: c.flatMap { chars.portraitURL($0) })
        put(s, \.stage, m.relationship.stage.rawValue)
        put(s, \.affection, Double(m.relationship.affection))
        put(s, \.mood, m.relationship.mood)
        put(s, \.newFact, "")
        put(s, \.summary, m.summary)
        put(s, \.spent, String(format: "Spent on this character so far (memory updates, portraits and photos): $%.2f", m.spentUSD))
        self.refreshFacts()
        let folder = chars.characterStore.albumFolder(r.id)
        let album = m.album.sorted { $0.date > $1.date }.map { a -> (String, AnyObject) in
            let id = "album:" + a.id.uuidString
            let item: AlbumEntryItem = self.store.item(id) ?? AlbumEntryItem(id: id)
            put(item, \.date, a.date.formatted(date: .abbreviated, time: .omitted))
            put(item, \.reusable, a.kind == .photo || a.kind == .video)
            if a.kind == .photo {
                self.setPicture(folder.appendingPathComponent(a.file), pixels: 220, square: true) { [weak item] image in
                    guard let item else { return }
                    item.image = image
                    item.hasImage = true
                }
            }
            return (id, item)
        }
        self.store.setItems(album)
        put(s, \.albumEmpty, album.isEmpty)
        let ids = album.map { $0.0 }
        self.store.setList("album", stride(from: 0, to: ids.count, by: 4).map { "arow:" + ids[$0 ..< min($0 + 4, ids.count)].joined(separator: "|") })
        self.present(\.memoryShown, \.memoryInGallery, true)
    }

    private func refreshFacts() {
        let facts = self.memoryDraft.facts.map { f -> (String, AnyObject) in
            let id = "fact:" + f.id.uuidString
            let item: MemoryFactItem = self.store.item(id) ?? MemoryFactItem(id: id)
            put(item, \.text, f.text)
            return (id, item)
        }
        self.store.setList("facts", facts.map { $0.0 }, items: facts)
        put(self.memory, \.factsEmpty, facts.isEmpty)
    }

    private func readMemory() {
        let s = self.memory
        self.memoryDraft.relationship.stage = CharacterMemory.Stage(rawValue: s.stage) ?? self.memoryDraft.relationship.stage
        self.memoryDraft.relationship.affection = max(0, min(100, Int(s.affection.rounded())))
        self.memoryDraft.relationship.mood = s.mood
        self.memoryDraft.summary = s.summary
    }

    private func closeMemory(clearing: Bool = false) {
        self.memoryRefID = nil
        self.memoryID = nil
        self.write {
            if self.sheets.alertShown { self.sheets.alertShown = false }
            self.present(\.memoryShown, \.memoryInGallery, false)
        }
        if clearing { self.chars?.memoryCharacter = nil }
    }

    // MARK: Pictures

    /// The avatar's initial, hue and photo (a square from the picture's top, so the face shows).
    private func setAvatar(_ avatar: CharacterAvatarModel, name: String, photo: URL?) {
        avatar.setName(name)
        guard let photo else {
            put(avatar, \.hasPhoto, false)
            return
        }
        self.setPicture(photo, pixels: 224, square: true) { [weak avatar] image in
            guard let avatar else { return }
            avatar.image = image
            avatar.hasPhoto = true
        }
    }

    /// Hands `set` a small copy of the picture, made off main (at once when it is made already).
    private func setPicture(_ url: URL, pixels: Int, square: Bool, revision: Int = 0, _ set: @escaping @MainActor (NSImage) -> Void) {
        let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?.timeIntervalSince1970 ?? 0
        let key = "\(url.path)#\(pixels)#\(square)#\(modified)#\(revision)"
        if let hit = self.images[key] {
            set(hit)
            return
        }
        guard !self.loading.contains(key) else {
            // Asked again while it loads: the first request's `set` runs; this one follows on the next mirror.
            return
        }
        self.loading.insert(key)
        Task { [weak self] in
            let image = await Task.detached(priority: .utility) { () -> NSImage? in
                Self.thumbnail(url, pixels: pixels, square: square)
            }.value
            guard let self else { return }
            self.loading.remove(key)
            guard let image else { return }
            self.images[key] = image
            set(image)
        }
    }

    nonisolated static func thumbnail(_ url: URL, pixels: Int, square: Bool) -> NSImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              var image = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: pixels,
                  kCGImageSourceCreateThumbnailWithTransform: true,
              ] as CFDictionary) else { return nil }
        if square, image.width != image.height {
            let side = min(image.width, image.height)
            let x = (image.width - side) / 2
            // From the top, so a portrait's face shows.
            if let cropped = image.cropping(to: CGRect(x: x, y: 0, width: side, height: side)) { image = cropped }
        }
        return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }

    // MARK: The tree wrote

    /// Automation wrote the sheets' fields, as their controls do: read them as the tree's writes are.
    package func fieldsChanged() { self.treeChanged() }

    /// The training step's cost sheet is up.
    package var gateOpen: Bool { self.gate != nil }

    /// A field typed, a switch flipped, a sheet closed itself (Escape, a click outside) or an alert answered.
    private func treeChanged() {
        guard !self.mirroring else { return }
        self.write {
            if self.galleryOpen, !self.sheets.galleryShown {
                self.galleryOpen = false
                self.picks = nil
                self.chars?.showCharacterGallery = false
            }
            if self.mode == .editor, !self.shown(\.editorShown, \.editorInGallery) { self.cancelForm() }
            if self.mode == .creator, !self.shown(\.creatorShown, \.creatorInGallery) { self.cancelForm() }
            if self.memoryRefID != nil, !self.shown(\.memoryShown, \.memoryInGallery) { self.closeMemory(clearing: true) }
            if !self.alertActions.isEmpty, !self.sheets.alertShown {
                // Escape or a click outside: Cancel, unless a button's answer is on its way.
                let count = self.alertActions.count
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                    guard let self, self.alertActions.count == count, !self.sheets.alertShown else { return }
                    let cancel = self.alertActions.first { $0.role == .cancel }
                    self.alertActions = []
                    cancel?.action()
                }
            }
            if self.gate != nil {
                if !self.form.gateShown {
                    self.gate = nil
                } else if let gate = self.gate {
                    SheetsBridge.readLines(self.store.gate.gate, of: gate)
                }
            }
            if self.mode != nil {
                let adult = AppDefaults.shared.bool(forKey: CharactersModel.adultOptionsKey)
                if self.form.adult != adult { AppDefaults.shared.set(self.form.adult, forKey: CharactersModel.adultOptionsKey) }
                if let chars, abs(chars.characterAutoMediaUSD - self.form.autoUSD) > 0.0001 {
                    chars.characterAutoMediaUSD = (self.form.autoUSD * 100).rounded() / 100
                }
                let gender = self.draft.gender
                if self.readForm() { self.saveProblems = [] }
                if self.draft.gender != gender || self.form.adult != adult { self.rebuildTraits() }
                self.refresh()
            }
            if self.memoryRefID != nil { self.readMemory() }
        }
    }

    // MARK: Out of the sheets: what they ask

    /// Does what a button, a chip or a menu asked. False when it can't now (nothing open for it, a save the age
    /// guard refuses, an unknown row).
    @discardableResult package func perform(_ action: CharactersAction) -> Bool {
        guard let chars else { return false }
        var done = true
        self.write {
            done = self.apply(action, chars)
        }
        self.updateAnchors()
        return done
    }

    private func uuid(_ s: String) -> UUID? { UUID(uuidString: s) }

    private func apply(_ action: CharactersAction, _ chars: CharactersModel) -> Bool {
        switch action {
        // The gallery
        case .closeGallery:
            chars.showCharacterGallery = false
            self.galleryOpen = false
            self.picks = nil
            self.sheets.galleryShown = false
        case .newCharacter:
            chars.creatingCharacter = CharacterEdit(character: Companion(name: "", age: 25, gender: "woman"), isNew: true)
            self.mirror()
        case .useTemplate(let id):
            guard let t = CharacterTemplates.all.first(where: { $0.id.uuidString == id }) else { return false }
            chars.creatingCharacter = CharacterEdit(character: CharacterTemplates.make(t), isNew: true)
            self.mirror()
        case .chat(let id):
            guard let id = self.uuid(id), chars.characters.contains(where: { $0.id == id }) else { return false }
            chars.showCharacterGallery = false
            chars.host.chat(withCharacter: id)
        case .edit(let id):
            guard let id = self.uuid(id), let c = chars.character(id) else { return false }
            chars.editingCharacter = CharacterEdit(character: c, isNew: false)
            self.mirror()
        case .startPicking:
            guard chars.characters.count >= 2 else { return false }
            self.picks = []
            self.rebuildCards()
        case .cancelPicking:
            self.picks = nil
            self.rebuildCards()
        case .togglePick(let id):
            guard var picks = self.picks, let id = self.uuid(id), chars.characters.contains(where: { $0.id == id }) else { return false }
            if let i = picks.firstIndex(of: id) { picks.remove(at: i) } else {
                guard picks.count < 4 else { return false }
                picks.append(id)
            }
            self.picks = picks
            self.rebuildCards()
        case .startGroup:
            guard let picks = self.picks, picks.count >= 2 else { return false }
            self.picks = nil
            chars.showCharacterGallery = false
            chars.host.startCharacterChat(picks)

        // The editor and the creator
        case .cancelEdit:
            guard self.mode != nil else { return false }
            self.cancelForm()
        case .save(let chat):
            return self.save(chat: chat)
        case .delete:
            guard self.mode == .editor, !self.isNew else { return false }
            let id = self.draft.id, name = self.storedName ?? self.draft.name
            chars.alerts.alert("Delete “\(name)”?", message: "The character and what they remember move to the Trash. Their chats stay.", actions: [
                .destructive("Delete") { [weak self] in
                    chars.deleteCharacter(id)
                    if self?.draft.id == id { self?.closeForm(clearing: true) }
                },
                .cancel(),
            ])
        case .toggleTrait(let key):
            guard self.mode != nil else { return false }
            let parts = key.split(separator: "/", maxSplits: 1).map(String.init)
            guard parts.count == 2, let cat = CharacterOptions.category(parts[0]), cat.options.contains(where: { $0.id == parts[1] }) else { return false }
            self.draft.traits = CharacterOptions.toggle(self.draft.traits, category: parts[0], option: parts[1])
            self.saveProblems = []
            self.refresh()
        case .toggleSection(let raw):
            guard self.mode != nil, let section = CharacterOptions.Section(rawValue: raw) else { return false }
            var open = Set(CharacterOptions.Section.allCases.filter { self.isOpen($0) }.map(\.rawValue))
            if open.contains(raw) { open.remove(raw) } else { open.insert(raw) }
            _ = section
            self.openSections = open
            self.rebuildTraits()
        case .setCheckIn(let hours):
            guard self.mode != nil, CheckIn.choices.contains(hours) else { return false }
            self.draft.checkInHours = hours
            self.refresh()
        case .setVariant(let id):
            guard self.mode != nil, self.form.variantChoices.contains(where: { $0.id == id }) else { return false }
            self.draft.artModel.variant = id.isEmpty ? nil : id
            self.refresh()
        case .addLoRA:
            guard self.mode != nil, self.form.addLoRAShown, let first = self.form.loraChoices.first else { return false }
            self.draft.loras.append(CharacterLoRA(lora: first.id))
            self.refresh()
        case .setLoRA(let i, let id):
            guard self.draft.loras.indices.contains(i), self.form.loraChoices.contains(where: { $0.id == id }) else { return false }
            self.draft.loras[i].lora = id
            self.refresh()
        case .setLoRAStrength(let i, let v):
            guard self.draft.loras.indices.contains(i) else { return false }
            self.draft.loras[i].strength = min(max(v, -1), 2)
            if let item: LoRAItem = self.store.item("lora:\(i)") { item.strength = self.draft.loras[i].strength }
            self.refresh()
        case .removeLoRA(let i):
            guard self.draft.loras.indices.contains(i) else { return false }
            self.draft.loras.remove(at: i)
            for j in self.draft.loras.indices {
                if let item: LoRAItem = self.store.item("lora:\(j)") { item.strength = self.draft.loras[j].strength }
            }
            self.refresh()
        case .makePortraits:
            return self.makePortraits()
        case .cancelPortraits:
            guard let task = self.portraitTask else { return false }
            task.cancel()
        case .importArtwork:
            guard self.mode != nil, self.portraitTask == nil else { return false }
            guard !ServerConnection.isAutomatedRun else { return false }
            let panel = NSOpenPanel()
            panel.allowedContentTypes = [.png, .jpeg, .heic, .webP]
            panel.message = "Choose a picture of your character"
            guard panel.runModal() == .OK, let url = panel.url else { return false }
            return self.importArtwork(url)
        case .selectPortrait(let name):
            guard self.mode != nil, self.draft.portraits.contains(name) else { return false }
            self.draft.selectedPortrait = name
            chars.selectPortrait(name, for: self.draft.id)
            self.refresh()
        case .deletePortrait(let name):
            guard self.mode != nil, self.draft.portraits.contains(name) else { return false }
            let id = self.draft.id
            chars.alerts.alert("Delete this portrait?", message: "The picture moves to the Trash.", actions: [
                .destructive("Delete") { [weak self] in
                    chars.deletePortrait(name, for: id)
                    guard let self, self.draft.id == id else { return }
                    self.draft.portraits.removeAll { $0 == name }
                    if self.draft.selectedPortrait == name { self.draft.selectedPortrait = self.draft.portraits.last }
                    self.write { self.refresh() }
                },
                .cancel(),
            ])
        case .makeVoiceSample:
            return self.makeVoiceSample()
        case .useVoiceSample(let name):
            guard self.mode != nil, self.draft.voiceSamples.contains(name) else { return false }
            self.draft.selectedVoiceSample = name
            chars.selectVoiceSample(name, for: self.draft.id)
            self.refresh()
        case .deleteVoiceSample(let name):
            guard self.mode != nil, self.draft.voiceSamples.contains(name) else { return false }
            let id = self.draft.id
            chars.alerts.alert("Delete this voice sample?", message: "The recording moves to the Trash.", actions: [
                .destructive("Delete") { [weak self] in
                    chars.deleteVoiceSample(name, for: id)
                    guard let self, self.draft.id == id else { return }
                    self.draft.voiceSamples.removeAll { $0 == name }
                    if self.draft.selectedVoiceSample == name { self.draft.selectedVoiceSample = self.draft.voiceSamples.last }
                    self.write { self.refresh() }
                },
                .cancel(),
            ])
        case .makeTrainingPictures:
            guard self.form.trainingState == "ready", self.form.canMakePictures else { return false }
            let who = self.draft, count = chars.trainingSet(who.id).pictures.isEmpty ? CharacterTraining.pictureCount : 10
            self.showGate(CostGate(estimate: chars.trainingPicturesCost(who, count: count)) {
                chars.runTraining(who.id) { progress in try await chars.makeTrainingPictures(who, count: count, progress: progress) }
            })
        case .redrawTrainingPicture(let file):
            guard self.form.trainingState == "ready", !self.form.trainingRunning,
                  chars.trainingSet(self.draft.id).pictures.contains(where: { $0.file == file }) else { return false }
            let who = self.draft
            self.showGate(CostGate(estimate: chars.trainingPicturesCost(who, count: 1, redraw: true)) {
                chars.runTraining(who.id) { progress in try await chars.redrawTrainingPicture(who, file: file, progress: progress) }
            })
        case .toggleTrainingPicture(let file):
            guard self.form.trainingState == "ready", !self.form.trainingRunning,
                  let p = chars.trainingSet(self.draft.id).pictures.first(where: { $0.file == file }) else { return false }
            chars.setTrainingPicked(self.draft.id, file: file, picked: !p.picked)
            self.refreshTraining()
        case .trainLoRA:
            guard self.form.trainingState == "ready", self.form.canTrain else { return false }
            let who = self.draft, picked = chars.trainingSet(who.id).picked.count
            self.showGate(CostGate(estimate: chars.trainingLoRACost(who, picked: picked)) {
                chars.runTraining(who.id) { progress in _ = try await chars.trainLoRA(who, progress: progress) }
            })
        case .cancelTraining:
            guard let task = chars.trainingTasks[self.draft.id] else { return false }
            task.cancel()
        case .runGate:
            guard let gate = self.gate else { return false }
            let plan = gate.estimate.plans.isEmpty ? nil : self.store.gate.gate.chosen
            self.gate = nil
            self.form.gateShown = false
            self.store.gate.gate.shown = false
            if let plan { gate.choose(plan) }
            gate.run()
            self.refreshTraining()
        case .cancelGate:
            guard self.gate != nil else { return false }
            self.gate = nil
            self.form.gateShown = false
            self.store.gate.gate.shown = false

        // The creator
        case .step(let i):
            guard self.mode == .creator, CharacterCreator.stepTitles.indices.contains(i), self.form.canSave || i == 0 else { return false }
            self.form.step = i
            self.refresh()
        case .next:
            guard self.mode == .creator, self.form.canSave, self.form.step < CharacterCreator.stepTitles.count - 1 else { return false }
            self.form.step += 1
            self.refresh()
        case .back:
            guard self.mode == .creator, self.form.step > 0 else { return false }
            self.form.step -= 1
            self.refresh()
        case .surprise:
            guard self.mode == .creator, self.writing == nil else { return false }
            self.draft = CharacterSurprise.roll(self.draft)
            self.rolledName = true
            self.form.writeFailed = false
            self.form.writeNote = "A random \(self.draft.gender), \(self.draft.age). Write Details adds their story and first message."
            self.saveProblems = []
            self.fillForm()
            self.rebuildTraits()
            self.refresh()
        case .writeDetails:
            return self.writeDetails()
        case .stopWriting:
            guard let writing = self.writing else { return false }
            writing.cancel()

        // The memory sheet
        case .cancelMemory:
            guard self.memoryRefID != nil else { return false }
            self.closeMemory(clearing: true)
        case .saveMemory:
            guard let id = self.memoryID else { return false }
            self.readMemory()
            // The memory pass may have written since this opened: keep its cost and counter.
            var m = self.memoryDraft
            let fresh = chars.characterStore.memory(id)
            m.spentUSD = fresh.spentUSD
            m.turnsSinceUpdate = fresh.turnsSinceUpdate
            m.album = fresh.album
            try? chars.characterStore.saveMemory(m, for: id)
            self.closeMemory(clearing: true)
        case .addFact:
            guard self.memoryRefID != nil else { return false }
            let t = self.memory.newFact.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty else { return false }
            self.memoryDraft.facts.append(CharacterMemory.Fact(text: t))
            self.memory.newFact = ""
            self.refreshFacts()
        case .forgetFact(let id):
            guard self.memoryDraft.facts.contains(where: { "fact:" + $0.id.uuidString == id }) else { return false }
            self.memoryDraft.facts.removeAll { "fact:" + $0.id.uuidString == id }
            self.refreshFacts()
        case .openAlbumItem(let id):
            guard let cid = self.memoryID, let item = self.memoryDraft.album.first(where: { "album:" + $0.id.uuidString == id }) else { return false }
            if !ServerConnection.isAutomatedRun {
                NSWorkspace.shared.open(chars.characterStore.albumFolder(cid).appendingPathComponent(item.file))
            }
        case .reuseAlbumItem(let id):
            guard let cid = self.memoryID, let item = self.memoryDraft.album.first(where: { "album:" + $0.id.uuidString == id }),
                  item.kind == .photo || item.kind == .video else { return false }
            chars.host.reuseAlbumLook(item, characterID: cid)

        case .answerAlert(let i):
            guard self.alertActions.indices.contains(i) else { return false }
            let action = self.alertActions[i]
            self.alertActions = []
            self.sheets.alertShown = false
            action.action()
        }
        return true
    }

    private func save(chat: Bool) -> Bool {
        guard let chars, let mode else { return false }
        var saved = self.draft
        saved.name = saved.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let result = chars.saveCharacter(saved)
        guard result.isEmpty else {
            self.saveProblems = result
            self.refresh()
            return false
        }
        if mode == .creator { self.saved = true }
        self.closeForm(clearing: true)
        if chat {
            chars.showCharacterGallery = false
            chars.host.chat(withCharacter: saved.id)
        }
        self.mirror()
        return true
    }

    private func makePortraits() -> Bool {
        guard let chars, self.mode != nil, self.portraitTask == nil, chars.gpuServer != nil else { return false }
        let snapshot = self.draft
        self.photosProblem = ""
        self.photosProgress = "Starting…"
        self.portraitTask = Task { [weak self] in
            do {
                _ = try await chars.generatePortraits(for: snapshot, count: 4, progress: { [weak self] p in
                    guard let self else { return }
                    self.photosProgress = p
                    self.write { self.refresh() }
                }, added: { [weak self] name in self?.addPortrait(name, to: snapshot.id) })
            } catch {
                if !Task.isCancelled, !(error is CancellationError) { self?.photosProblem = Self.describe(error) }
            }
            guard let self else { return }
            self.portraitTask = nil
            self.write { self.refresh() }
        }
        self.refresh()
        return true
    }

    private func addPortrait(_ name: String, to id: UUID) {
        guard self.mode != nil, self.draft.id == id else { return }
        if !self.draft.portraits.contains(name) { self.draft.portraits.append(name) }
        if self.draft.selectedPortrait == nil { self.draft.selectedPortrait = name }
        self.write { self.refresh() }
    }

    /// What Import Artwork… does with the picture chosen: it asks first, then copies it in as a portrait.
    @discardableResult package func importArtwork(_ url: URL) -> Bool {
        guard let chars, self.mode != nil, self.portraitTask == nil, FileManager.default.fileExists(atPath: url.path) else { return false }
        let id = self.draft.id
        chars.alerts.alert("Import this picture?", message: "Only use artwork of a fictional adult — not a photo of a real person.", actions: [
            AlertAction(label: "Import") { [weak self] in
                guard let self else { return }
                self.photosProblem = ""
                do {
                    let name = try chars.importPortrait(url, for: id)
                    self.addPortrait(name, to: id)
                } catch {
                    self.photosProblem = Self.describe(error)
                    self.write { self.refresh() }
                }
            },
            .cancel(),
        ])
        return true
    }

    private func makeVoiceSample() -> Bool {
        guard let chars, self.mode != nil, !self.voiceRunning, chars.gpuServer != nil else { return false }
        self.voiceRunning = true
        self.voiceProblem = ""
        let snapshot = self.draft
        Task { [weak self] in
            do {
                let made = try await chars.makeVoiceSample(for: snapshot)
                if let self, self.mode != nil, self.draft.id == snapshot.id {
                    if !self.draft.voiceSamples.contains(made.name) { self.draft.voiceSamples.append(made.name) }
                    if self.draft.selectedVoiceSample == nil { self.draft.selectedVoiceSample = made.name }
                }
            } catch {
                self?.voiceProblem = Self.describe(error)
            }
            guard let self else { return }
            self.voiceRunning = false
            self.write { self.refresh() }
        }
        self.refresh()
        return true
    }

    private func writeDetails() -> Bool {
        guard let chars, self.mode == .creator, self.writing == nil, chars.hasChatModel else { return false }
        self.form.writeFailed = false
        self.form.writeNote = ""
        self.form.writingPhase = ""
        let snapshot = self.draft
        let rename = self.rolledName || snapshot.name.trimmingCharacters(in: .whitespaces).isEmpty
        self.form.writing = true
        self.writing = Task { [weak self] in
            do {
                let (details, cost) = try await chars.host.writeDetails(snapshot, newName: rename) { [weak self] phase in
                    self?.write { self?.form.writingPhase = phase }
                }
                guard !Task.isCancelled, let self, self.mode == .creator else { return }
                self.draft = details.apply(to: self.draft, name: rename)
                if rename { self.rolledName = false }
                self.write {
                    self.form.writeNote = "Written by your chat model" + (cost > 0 ? " for \(CostEstimate.format(cost))." : ".")
                        + " Edit anything on the steps."
                    self.fillForm()
                    self.rebuildTraits()
                }
            } catch {
                if !Task.isCancelled, !(error is CancellationError), let self {
                    self.write {
                        self.form.writeNote = String(describing: error)
                        self.form.writeFailed = true
                    }
                }
            }
            guard let self else { return }
            self.writing = nil
            self.write {
                self.form.writing = false
                self.refresh()
            }
        }
        self.refresh()
        return true
    }

    private func showGate(_ gate: CostGate) {
        self.gate = gate
        SheetsBridge.fill(self.store.gate.gate, with: gate)
        self.form.gateShown = true
    }

    static func describe(_ error: Error) -> String {
        String(describing: error)
    }

    // MARK: Alerts in a sheet

    /// A character sheet that can show an alert is up.
    var alertHost: Bool { self.mode != nil || self.memoryRefID != nil }

    fileprivate func showAlert(_ title: String, message: String?, actions: [AlertAction]) {
        let all = actions.isEmpty ? [AlertAction(label: "OK", role: .cancel)] : actions
        self.alertActions = all
        self.write {
            self.sheets.alertTitle = title
            self.sheets.alertMessage = message ?? ""
            self.sheets.alertButtons = all.enumerated().map { i, a in
                CharacterAlertButton(id: i, label: a.label, role: a.role == .cancel ? "cancel" : a.role == .destructive ? "destructive" : "")
            }
            self.sheets.alertShown = true
        }
    }

    /// The alert a sheet shows, for automation: its title, message and buttons.
    package var pendingAlert: (title: String, message: String, buttons: [String])? {
        guard !self.alertActions.isEmpty else { return nil }
        return (self.sheets.alertTitle, self.sheets.alertMessage, self.alertActions.map(\.label))
    }

    // MARK: The Studio agent's anchors

    /// `training-make` and `training-train`, as the SwiftUI editor's were: read when asked, from the sheet's frames.
    private func updateAnchors() {
        var names: Set<String> = []
        if self.mode == .editor, self.form.trainingState == "ready" {
            names.insert("training-make")
            self.anchor("training-make") { [weak self] in self?.sheets.trainingMakeFrame }
            if self.form.hasPictures {
                names.insert("training-train")
                self.anchor("training-train") { [weak self] in self?.sheets.trainingTrainFrame }
            }
        }
        for gone in self.anchorNames.subtracting(names) { EditorAnchors.remove(gone) }
        self.anchorNames = names
    }

    /// A frame in the topmost sheet over the window, on the screen.
    private func anchor(_ name: String, _ frame: @escaping @MainActor () -> SIMD4<Float>?) {
        func sheet() -> NSWindow? {
            var w = EditorBridge.canvasView?.window
            while let s = w?.attachedSheet { w = s }
            return w === EditorBridge.canvasView?.window ? nil : w
        }
        EditorAnchors.set(name, frame: {
            MainActor.assumeIsolated {
                guard let f = frame(), f.z > 0, f.w > 0, let window = sheet(), let view = window.contentView else { return nil }
                let y = view.isFlipped ? CGFloat(f.y) : view.bounds.height - CGFloat(f.y + f.w)
                return window.convertToScreen(view.convert(CGRect(x: CGFloat(f.x), y: y, width: CGFloat(f.z), height: CGFloat(f.w)), to: nil))
            }
        }, window: { MainActor.assumeIsolated { sheet() } })
    }
}

/// `AlertPresenting` for the characters model: in the character sheet that is up (the window under a sheet takes no
/// input), else the window's presenter.
@MainActor
final class CharacterSheetAlerts: AlertPresenting {
    private weak var bridge: CharactersBridge?
    private weak var fallback: (any AlertPresenting)?

    init(bridge: CharactersBridge, fallback: any AlertPresenting) {
        self.bridge = bridge
        self.fallback = fallback
    }

    func alert(_ title: String, message: String?, actions: [AlertAction]) {
        if let bridge, bridge.alertHost {
            bridge.showAlert(title, message: message, actions: actions)
        } else {
            self.fallback?.alert(title, message: message, actions: actions)
        }
    }

    func confirm(_ title: String, message: String?, actions: [AlertAction]) {
        var all = actions
        if !all.contains(where: { $0.role == .cancel }) { all.append(.cancel()) }
        if let bridge, bridge.alertHost {
            bridge.showAlert(title, message: message, actions: all)
        } else {
            self.fallback?.confirm(title, message: message, actions: actions)
        }
    }
}
