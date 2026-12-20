import AppKit
import Foundation
import MetalGraphicsLib
import MGChat
import MGSurfaces
import ReactiveUI

/// The persona, look, photos, LoRA, voice and chat settings of one character, new or saved, on the library's `Form`.
/// It edits a copy: Save writes it (behind the age guard), Cancel drops it, and a new character's portraits and voices
/// go with it. Delete asks first.
@Component
public final class CharacterEditor: SingleChildElement {
    @Bindable let form: CharacterFormModel
    @Bindable let sheets: CharacterSheetsModel
    let store: CharactersStore
    @State var slot: [ModelsRowID] = [ModelsRowID("slot")]

    public init(store: CharactersStore = .shared) {
        self.form = store.form
        self.sheets = store.sheets
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(self.form.title).font(Theme.current.typography.title3).lineLimit(1)
                Spacer()
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
            Divider()
            Form {
                Section("Persona", footer: "Greeting: their first message in a new chat. Leave empty to start yourself.") {
                    TextField("Name", text: $form.name, prompt: "Name")
                    Stepper("Age: \(self.form.age)", value: $form.age, in: 18 ... 99).help("Characters are adults: 18 or older")
                    TextField("Gender", text: $form.gender, prompt: "woman, man, non-binary…")
                    VList(alignment: .leading, spacing: 0, items: self.slot) { _ in CharacterTraitList.make(self.store, "basics") }
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Backstory").font(Theme.current.typography.body)
                        TextEditor(text: $form.backstory).lineWrapping(.soft).label("Backstory").frame(height: 62)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Greeting").font(Theme.current.typography.body)
                        TextEditor(text: $form.greeting).lineWrapping(.soft).label("Greeting").frame(height: 62)
                    }
                }
                Section("Look") {
                    VList(alignment: .leading, spacing: 0, items: self.slot) { _ in CharacterTraitList.make(self.store, "look") }
                    VStack(alignment: .leading, spacing: 6) {
                        Text("More look details").font(Theme.current.typography.body)
                        TextEditor(text: $form.look).lineWrapping(.soft).label("More look details").frame(height: 52)
                    }
                }
                Section("Personality") {
                    VList(alignment: .leading, spacing: 0, items: self.slot) { _ in CharacterTraitList.make(self.store, "personality") }
                    VStack(alignment: .leading, spacing: 6) {
                        Text("More about them").font(Theme.current.typography.body)
                        TextEditor(text: $form.personality).lineWrapping(.soft).label("More about them").frame(height: 52)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Speaking style").font(Theme.current.typography.body)
                        TextEditor(text: $form.speakingStyle).lineWrapping(.soft).label("Speaking style").frame(height: 62)
                    }
                }
                Section("Habits and interests") {
                    VList(alignment: .leading, spacing: 0, items: self.slot) { _ in CharacterTraitList.make(self.store, "habits") }
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Things they love").font(Theme.current.typography.body)
                        TextEditor(text: $form.likes).lineWrapping(.soft).label("Things they love").frame(height: 52)
                    }
                }
                Section("Profile photo", footer: self.form.photosFooter) {
                    VList(alignment: .leading, spacing: 0, items: self.slot) { _ in CharacterPhotoRows(store: self.store, thumbSize: 96) }
                }
                Section("Photos", footer: "LoRAs shape the look of their photos. The cost limit applies to all characters.") {
                    Picker("Image model", selection: $form.family) {
                        Text("SDXL").tag("sdxl")
                        Text("Chroma").tag("chroma")
                        Text("MiniMax").tag("minimax")
                    }
                    .pickerStyle(.segmented)
                    .help("SDXL is quick, keeps the portrait's face closely and has many fine-tunes; Chroma (Flux-based) follows descriptions and outfits more closely, but holds the face more loosely and costs about 10× more per photo; MiniMax H3 Image is the most detailed and realistic and keeps the face by editing the portrait, but runs on a B200 (no fine-tunes; H3 LoRAs work, video ones may not fit stills)")
                    Picker("Style", selection: $form.style) {
                        Text("Photoreal").tag("photoreal")
                        Text("Anime").tag("anime")
                    }
                    .pickerStyle(.segmented)
                    .help("Photoreal looks like a camera picture; anime like a drawing")
                    if self.form.takesLibraryModels {
                        LabeledContent("Model") {
                            Menu(self.form.variantTitle, items: self.variantItems).help(self.form.variantHelp)
                        }
                    }
                    if self.form.takesLoRAs {
                        VList(alignment: .leading, spacing: 0, items: self.slot) { _ in
                            CharacterRows(store: self.store, list: "loras") { id in CharacterEditor.loraRow(self.store, id) }
                        }
                    }
                    if self.form.addLoRAShown {
                        Button("Add LoRA") { self.store.request(.addLoRA) }
                            .buttonStyle(.bordered)
                            .disabled(!self.form.canAddLoRA)
                            .help(self.form.addLoRAHelp)
                    }
                    HStack(spacing: 10) {
                        Slider("Ask before media over", value: $form.autoUSD, in: 0.01 ... 0.50, step: 0.01)
                            .help("Photos and voice messages that cost more than this wait for your OK in the chat (videos always do)")
                        Text(self.form.autoUSDText).foregroundColor(.secondaryLabel).frame(width: 44, alignment: .trailing)
                    }
                }
                Section("Character LoRA", footer: "A LoRA trained on 15–30 pictures of them keeps their face, hair and body the same in every photo; clothes, places and poses stay free.") {
                    VList(alignment: .leading, spacing: 0, items: self.slot) { _ in CharacterTrainingRows(store: self.store) }
                }
                Section("Voice", footer: self.form.voiceFooter) {
                    VList(alignment: .leading, spacing: 0, items: self.slot) { _ in CharacterVoiceRows(store: self.store) }
                }
                Section("Chat", footer: "Videos and video messages always wait for your OK before they're made.") {
                    HStack(spacing: 10) {
                        Slider("Temperature", value: $form.temperature, in: 0.3 ... 1.5)
                            .help("Higher is more varied and surprising, lower is steadier")
                        Text(CharacterEditor.decimal(self.form.temperature)).foregroundColor(.secondaryLabel).frame(width: 40, alignment: .trailing)
                    }
                    HStack(spacing: 10) {
                        Slider("Top-p", value: $form.topP, in: 0.5 ... 1.0)
                            .help("How much of the likely words the model picks from")
                        Text(CharacterEditor.decimal(self.form.topP)).foregroundColor(.secondaryLabel).frame(width: 40, alignment: .trailing)
                    }
                    Stepper("Media on their own per day: \(self.form.initiative)", value: $form.initiative, in: 0 ... 10)
                        .help("How many photos, videos or voice messages they send unasked each day")
                    LabeledContent("Texts you first") {
                        Menu(self.form.checkInTitle, items: self.checkInItems)
                            .help("When you open your chat after this long away, they send a message first (it uses the chat's model)")
                    }
                    LabeledContent("Sends") {
                        HStack(spacing: 12) {
                            Toggle("Photos", isOn: $form.sendsPhotos)
                            Toggle("Videos", isOn: $form.sendsVideos)
                            Toggle("Voice messages", isOn: $form.sendsVoice)
                            Toggle("Video messages", isOn: $form.sendsTalk)
                        }
                        .help("What they can send in chats: videos and video messages always wait for your OK")
                    }
                    if self.form.photosHaveModes {
                        Picker("Photos", selection: $form.fastPhotos) {
                            Text("Fast").tag(true)
                            Text("Quality").tag(false)
                        }
                        .pickerStyle(.segmented)
                        .help("Fast: Chroma Flash (16 steps), for trying looks; Quality: 40 steps with guidance, for keepers")
                    }
                    Picker("Videos", selection: $form.videoSpeed) {
                        Text("Fastest").tag("fastest")
                        Text("Fast").tag("fast")
                        Text("Quality").tag("quality")
                    }
                    .pickerStyle(.segmented)
                    .help("Videos and motion videos. Fastest: AnyFlow 2.0 (4 steps, the default), the cheapest; Fast: H3 Turbo (8 steps); Quality: the full model (49 steps), several times the GPU time, for the final clip")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            VStack(alignment: .leading, spacing: 10) {
                if !self.form.problems.isEmpty {
                    Text(self.form.problems).font(Theme.current.typography.footnote).foregroundColor(.destructive)
                }
                HStack(spacing: 8) {
                    if self.form.deletable {
                        Button("Delete", role: .destructive) { self.store.request(.delete) }
                            .buttonStyle(.bordered)
                            .help("Delete this character; their chats stay")
                    }
                    Spacer()
                    Button("Cancel") { self.store.request(.cancelEdit) }
                        .buttonStyle(.bordered)
                        .help("Close without saving")
                    Button("Save") { self.store.request(.save(chat: false)) }
                        .buttonStyle(.bordered)
                        .disabled(!self.form.canSave)
                        .help("Save the character")
                    Button("Save & Chat") { self.store.request(.save(chat: true)) }
                        .buttonStyle(.borderedProminent)
                        .disabled(!self.form.canSave)
                        .help("Save, then open a chat with them")
                }
            }
            .padding(14)
        }
        .frame(width: 560, height: 680)
        .sheet(isPresented: $form.gateShown) { CostGatePanel(store: self.store.gate) }
        .alert(self.sheets.alertTitle, isPresented: $sheets.alertShown) {
            CharacterEditor.alertButtons(self.store)
        } message: {
            Text(self.sheets.alertMessage)
        }
    }

    static func decimal(_ value: Double) -> String { String(format: "%.2f", value) }

    /// The base model and the family's fine-tunes, the chosen one checked.
    func variantItems() -> [UIElement] {
        let store = self.store
        return self.form.variantChoices.map { c in MenuItem(c.title, checked: c.checked) { store.request(.setVariant(c.id)) } }
    }

    func checkInItems() -> [UIElement] {
        let store = self.store
        return self.form.checkInChoices.map { c in
            MenuItem(c.title, checked: c.checked) { store.request(.setCheckIn(Int(c.id) ?? 0)) }
        }
    }

    static func loraRow(_ store: CharactersStore, _ id: String) -> UIElement {
        guard let item: LoRAItem = store.item(id) else { return EmptyElement() }
        return CharacterLoRARow(store: store, item: item)
    }

    /// The alert a sheet shows: model code's buttons, by their place.
    static func alertButtons(_ store: CharactersStore) -> [UIElement] {
        store.sheets.alertButtons.map { b in
            Button(b.label, role: b.role == "destructive" ? .destructive : b.role == "cancel" ? .cancel : nil) {
                store.request(.answerAlert(b.id))
            }
        }
    }
}

/// One of the character's LoRAs: which (a menu of the family's), how strongly, and Remove.
@Component
public final class CharacterLoRARow: SingleChildElement {
    @Bindable let item: LoRAItem
    @Bindable let form: CharacterFormModel
    let store: CharactersStore

    public init(store: CharactersStore, item: LoRAItem) {
        self.item = item
        self.form = store.form
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        HStack(spacing: 8) {
            Menu(self.item.title, items: self.choices).help(self.item.help).frame(width: 170)
            Slider("Strength", value: $item.strength, in: -1 ... 2, step: 0.05)
                .frame(width: 100)
                .help("How strongly it shapes the picture, −1 to 2")
            Text(self.item.strengthText).foregroundColor(.secondaryLabel).frame(width: 38, alignment: .trailing)
            Spacer()
            Button(action: self.remove) { Image(nsImage: ChatIcons.symbol("trash")).renderingMode(.template) }
                .buttonStyle(.borderless)
                .accessibilityLabel("Remove LoRA")
                .help("Remove this LoRA")
        }
    }

    func choices() -> [UIElement] {
        let store = self.store, index = self.item.index, current = self.item.title
        return self.form.loraChoices.map { c in
            MenuItem(c.title, checked: c.title == current) { store.request(.setLoRA(index, c.id)) }
        }
    }

    func remove() { self.store.request(.removeLoRA(self.item.index)) }
}

/// The profile photo: the portraits (the chosen one ringed), Make 4 Photos and Import Artwork…, and the work while
/// it runs. The editor's Profile photo section and the creator's photo step.
@Component
public final class CharacterPhotoRows: SingleChildElement {
    @Bindable let form: CharacterFormModel
    let store: CharactersStore
    let thumbSize: Float
    @State var slot: [ModelsRowID] = [ModelsRowID("slot")]

    public init(store: CharactersStore, thumbSize: Float) {
        self.form = store.form
        self.store = store
        self.thumbSize = thumbSize
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 10) {
            if self.form.portraitsEmpty {
                Text("No portraits yet.").foregroundColor(.secondaryLabel)
            } else {
                ScrollView(.horizontal) {
                    VList(alignment: .leading, spacing: 0, items: self.slot) { _ in
                        CharacterRowsAcross(store: self.store, list: "portraits", spacing: 10) { id in
                            CharacterPhotoRows.thumb(self.store, id, self.thumbSize)
                        }
                    }
                    .padding(.vertical, 4)
                }
                .frame(maxWidth: .infinity, minHeight: self.thumbSize + 8, maxHeight: self.thumbSize + 8)
            }
            HStack(spacing: 8) {
                Button(self.form.makePhotosTitle) { self.store.request(.makePortraits) }
                    .buttonStyle(.bordered)
                    .disabled(!self.form.canMakePhotos)
                    .help(self.form.makePhotosHelp)
                Button("Import Artwork…") { self.store.request(.importArtwork) }
                    .buttonStyle(.bordered)
                    .disabled(self.form.photosRunning)
                    .help("Use a picture of a fictional adult as a portrait")
                if self.form.photosRunning {
                    AnimatedIcon(.spinner, trigger: .none, loop: true).foregroundColor(.secondaryLabel).iconSize(12)
                    Text(self.form.photosProgress).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel).lineLimit(1)
                    Spacer()
                    Button("Cancel") { self.store.request(.cancelPortraits) }
                        .buttonStyle(.bordered)
                        .accessibilityLabel("Cancel Portraits")
                        .help("Stop making portraits (finished ones are kept)")
                }
            }
            if !self.form.photosProblem.isEmpty {
                Text(self.form.photosProblem).font(Theme.current.typography.footnote).foregroundColor(.destructive)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    static func thumb(_ store: CharactersStore, _ id: String, _ size: Float) -> UIElement {
        guard let item: PortraitItem = store.item(id) else { return EmptyElement() }
        return PortraitThumb(store: store, item: item, size: size)
    }
}

/// One portrait candidate: the chosen one has an accent ring and a Profile badge; a trash button shows on hover.
@Component
public final class PortraitThumb: SingleChildElement {
    @Bindable let item: PortraitItem
    let store: CharactersStore
    let size: Float
    @State var hovered: Bool = false

    public init(store: CharactersStore, item: PortraitItem, size: Float) {
        self.item = item
        self.store = store
        self.size = size
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        ZStack(alignment: .topTrailing) {
            Button(action: self.select) {
                ZStack(alignment: .bottomLeading) {
                    Image(nsImage: self.item.image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: self.size, height: self.size)
                        .background(.fill)
                        .clipShape(.rect(cornerRadius: Theme.current.radii.md))
                        .border(self.item.selected ? .accent : .clear, width: 3, in: .rect(cornerRadius: Theme.current.radii.md))
                    if self.item.selected {
                        Text("Profile")
                            .font(Theme.current.typography.footnote)
                            .foregroundColor(.accentForeground)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.accent, in: .capsule)
                            .padding(6)
                    }
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(self.item.selected ? "Portrait, chosen as the profile photo" : "Portrait")
            .help(self.item.selected ? "Their profile photo and face in photos" : "Use this portrait as their profile photo and face")
            if self.hovered {
                Button(action: self.delete) { Image(nsImage: ChatIcons.symbol("trash")).renderingMode(.template) }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Delete Portrait")
                    .help("Delete this portrait")
                    .padding(4)
                    .glass(.tooltip, in: .circle)
                    .padding(4)
            }
        }
        .onHover { inside, _ in self.hovered = inside }
    }

    func select() { self.store.request(.selectPortrait(self.item.name)) }
    func delete() { self.store.request(.deletePortrait(self.item.name)) }
}

/// The voice: its option chips, a description, the speech model, the
/// samples (played with the library's `MediaPlayer`; the chosen one is cloned), and Make a Voice Sample.
@Component
public final class CharacterVoiceRows: SingleChildElement {
    @Bindable let form: CharacterFormModel
    let store: CharactersStore
    @State var slot: [ModelsRowID] = [ModelsRowID("slot")]

    public init(store: CharactersStore) {
        self.form = store.form
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 10) {
            VList(alignment: .leading, spacing: 0, items: self.slot) { _ in CharacterTraitList.make(self.store, "voice") }
            TextField("More about the voice", text: $form.voice, prompt: "soft, with a smile in it")
            Picker("Speech model", selection: $form.voiceEngine) {
                Text("Qwen3-TTS").tag("qwen3-tts")
                Text("Breeze 2").tag("breeze-tts")
            }
            .pickerStyle(.segmented)
            .help("Qwen3-TTS speaks 10 languages; Breeze TTS 2 speaks English and Chinese more expressively (non-commercial use only)")
            if !self.form.samplesEmpty {
                VList(alignment: .leading, spacing: 0, items: self.slot) { _ in
                    CharacterRows(store: self.store, list: "samples") { id in CharacterVoiceRows.sample(self.store, id) }
                }
            }
            HStack(spacing: 8) {
                Button(self.form.makeVoiceTitle) { self.store.request(.makeVoiceSample) }
                    .buttonStyle(.bordered)
                    .disabled(!self.form.canMakeVoice)
                    .help(self.form.makeVoiceHelp)
                if self.form.voiceRunning {
                    AnimatedIcon(.spinner, trigger: .none, loop: true).foregroundColor(.secondaryLabel).iconSize(12)
                    Text("Designing the voice…").font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
                }
                Spacer()
            }
            if !self.form.voiceProblem.isEmpty {
                Text(self.form.voiceProblem).font(Theme.current.typography.footnote).foregroundColor(.destructive)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    static func sample(_ store: CharactersStore, _ id: String) -> UIElement {
        guard let item: VoiceSampleItem = store.item(id) else { return EmptyElement() }
        return VoiceSampleRow(store: store, item: item)
    }
}

/// A voice sample: its player, Chosen (or Use), and Delete.
@Component
public final class VoiceSampleRow: SingleChildElement {
    @Bindable let item: VoiceSampleItem
    let store: CharactersStore

    public init(store: CharactersStore, item: VoiceSampleItem) {
        self.item = item
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        HStack(spacing: 8) {
            MediaPlayer(self.item.label, url: self.item.url).frame(width: 300, height: 36)
            if self.item.chosen {
                Text("Chosen")
                    .font(Theme.current.typography.footnote)
                    .foregroundColor(.accentForeground)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.accent, in: .capsule)
            } else {
                Button("Use") { self.use() }
                    .buttonStyle(.bordered)
                    .accessibilityLabel("Use \(self.item.label)")
                    .help("Clone this voice for their messages")
            }
            Spacer()
            Button(action: self.delete) { Image(nsImage: ChatIcons.symbol("trash")).renderingMode(.template) }
                .buttonStyle(.borderless)
                .accessibilityLabel("Delete Voice Sample")
                .help("Delete this voice sample")
        }
    }

    func use() { self.store.request(.useVoiceSample(self.item.name)) }
    func delete() { self.store.request(.deleteVoiceSample(self.item.name)) }
}

/// The character LoRA: training pictures drawn with their face (pick the ones to train on), Make Training Pictures,
/// Train LoRA; each paid step shows its cost sheet first.
@Component
public final class CharacterTrainingRows: SingleChildElement {
    @Bindable let form: CharacterFormModel
    @Bindable let sheets: CharacterSheetsModel
    let store: CharactersStore
    @State var slot: [ModelsRowID] = [ModelsRowID("slot")]

    public init(store: CharactersStore) {
        self.form = store.form
        self.sheets = store.sheets
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 10) {
            if self.form.trainingState == "unsaved" {
                Text("Save the character first.").foregroundColor(.secondaryLabel)
            }
            if self.form.trainingState == "unsupported" {
                Text("LoRA training is for SDXL and MiniMax characters.").foregroundColor(.secondaryLabel)
            }
            if self.form.trainingState == "ready" {
                VStack(alignment: .leading, spacing: 10) {
                    if self.form.hasPictures {
                        VList(alignment: .leading, spacing: 0, items: self.slot) { _ in
                            CharacterRows(store: self.store, list: "training") { row in
                                CharacterCellRow(cells: CharacterCellRow.cells(of: row), spacing: 8) { id in
                                    CharacterTrainingRows.picture(self.store, id)
                                }
                            }
                        }
                    }
                    HStack(spacing: 8) {
                        Button(self.form.makePicturesTitle) { self.store.request(.makeTrainingPictures) }
                            .buttonStyle(.bordered)
                            .disabled(!self.form.canMakePictures)
                            .help(self.form.makePicturesHelp)
                            .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.makePlaced)
                        if self.form.hasPictures {
                            Button("Train LoRA") { self.store.request(.trainLoRA) }
                                .buttonStyle(.borderedProminent)
                                .disabled(!self.form.canTrain)
                                .help(self.form.trainHelp)
                                .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.trainPlaced)
                        }
                        if self.form.trainingRunning {
                            AnimatedIcon(.spinner, trigger: .none, loop: true).foregroundColor(.secondaryLabel).iconSize(12)
                            Button("Cancel") { self.store.request(.cancelTraining) }
                                .buttonStyle(.bordered)
                                .accessibilityLabel("Cancel Training")
                                .help("Stop the training step")
                        }
                        Spacer()
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        if !self.form.trainingStatus.isEmpty {
                            Text(self.form.trainingStatus).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
                        }
                        Text(self.form.trainingSummary).font(Theme.current.typography.footnote).foregroundColor(.tertiaryLabel)
                        if !self.form.trainingError.isEmpty {
                            Text(self.form.trainingError).font(Theme.current.typography.footnote).foregroundColor(.destructive)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    func makePlaced(_ frame: SIMD4<Float>) { self.sheets.trainingMakeFrame = frame }
    func trainPlaced(_ frame: SIMD4<Float>) { self.sheets.trainingTrainFrame = frame }

    static func picture(_ store: CharactersStore, _ id: String) -> UIElement {
        guard let item: TrainingPictureItem = store.item(id) else { return EmptyElement() }
        return TrainingThumb(store: store, item: item)
    }
}

/// A training picture: a click leaves it out or takes it back; Redraw shows on hover.
@Component
public final class TrainingThumb: SingleChildElement {
    @Bindable let item: TrainingPictureItem
    @Bindable let form: CharacterFormModel
    let store: CharactersStore
    @State var hovered: Bool = false

    public init(store: CharactersStore, item: TrainingPictureItem) {
        self.item = item
        self.form = store.form
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        ZStack(alignment: .topTrailing) {
            Button(action: self.toggle) {
                Image(nsImage: self.item.image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 84, height: 84)
                    .background(.fill)
                    .clipShape(.rect(cornerRadius: Theme.current.radii.md))
                    .opacity(self.item.picked ? 1 : 0.4)
                    .border(self.item.picked ? .accent : .clear, width: 2, in: .rect(cornerRadius: Theme.current.radii.md))
            }
            .buttonStyle(.plain)
            .disabled(self.form.trainingRunning)
            .accessibilityLabel(self.item.picked ? "Training picture, picked" : "Training picture, left out")
            .help(self.item.picked ? "Trained on: click to leave it out" : "Left out: click to train on it")
            if self.hovered && !self.form.trainingRunning {
                Button(action: self.redraw) { Image(nsImage: ChatIcons.symbol("arrow.clockwise")).renderingMode(.template) }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Redraw Picture")
                    .help("Draw this picture again")
                    .padding(4)
                    .glass(.tooltip, in: .circle)
                    .padding(4)
            }
        }
        .onHover { inside, _ in self.hovered = inside }
    }

    func toggle() { self.store.request(.toggleTrainingPicture(self.item.file)) }
    func redraw() { self.store.request(.redrawTrainingPicture(self.item.file)) }
}
