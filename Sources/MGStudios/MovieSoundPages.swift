import AppKit
import Foundation
import MetalGraphicsLib
import MGSurfaces
import ReactiveUI

// The sound stages' pages: Voices and Sound, and the strip of sound takes they use. Each page is its title and
// buttons over its scrolling column (`MoviePageScroll`); what the fields write goes back to the bridge, the buttons
// ask main.

/// Voices: a voice for each character who speaks (designed from their voice description), then every line spoken in
/// it. Talking shots are animated from these lines next, so their lips follow the words.
@Component
public final class MovieVoicesPage: SingleChildElement {
    @Bindable let ws: MovieWorkspaceModel
    let store: MoviesStore
    @State var slot: [ModelsRowID] = [ModelsRowID("slot")]

    public init(store: MoviesStore) {
        self.ws = store.workspace
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(self.ws.pageTitle).font(Theme.current.typography.title2)
                    Text(self.ws.pageSubtitle).font(Theme.current.typography.callout).foregroundColor(.secondaryLabel)
                }
                Spacer()
                HStack(spacing: 8) {
                    Menu(self.ws.voiceEngineTitle, items: self.engineItems)
                        .help("Qwen3-TTS: 10 languages; a line keeps its character's voice but not its delivery. Breeze TTS "
                            + "2: English and Chinese, says each line as its delivery directs; for research and "
                            + "non-commercial use only. Either can speak in a voice the other made.")
                        .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.enginePlaced)
                    Button(self.ws.makeVoices.title) { self.store.request(.press("makeVoices")) }
                        .buttonStyle(self.ws.makeVoices.prominent ? .borderedProminent : .bordered)
                        .disabled(!self.ws.makeVoices.enabled)
                        .help(self.ws.makeVoices.help)
                        .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.makePlaced)
                    if self.ws.speakLines.shown {
                        Button(self.ws.speakLines.title) { self.store.request(.press("speakLines")) }
                            .buttonStyle(self.ws.speakLines.prominent ? .borderedProminent : .bordered)
                            .disabled(!self.ws.speakLines.enabled)
                            .help(self.ws.speakLines.help)
                            .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.speakPlaced)
                    }
                    Button("Edit Template") { self.store.request(.editTemplate("voice")) }
                        .buttonStyle(.borderless)
                        .help("Opens the graph voices are designed with as a workflow; this movie uses your edited copy")
                        .contextMenu(self.templateEntries)
                    Button(self.ws.approveVoices.title) { self.store.request(.press("approveVoices")) }
                        .buttonStyle(.borderedProminent)
                        .disabled(!self.ws.approveVoices.enabled)
                        .help(self.ws.approveVoices.help)
                        .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.approvePlaced)
                }
                .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, MovieMetrics.pageInset)
            .padding(.top, 18)
            .padding(.bottom, 14)
            Divider()
            VList(spacing: 0, items: self.slot) { _ in MoviePageScroll(store: self.store, content: MovieVoicesContent(store: self.store)) }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    func enginePlaced(_ frame: SIMD4<Float>) { self.store.place("movie-voice-engine", frame) }
    func makePlaced(_ frame: SIMD4<Float>) { self.store.place("movie-make-voices", frame) }
    func speakPlaced(_ frame: SIMD4<Float>) { self.store.place("movie-speak-lines", frame) }
    func approvePlaced(_ frame: SIMD4<Float>) { self.store.place("movie-approve-voices", frame) }

    public override func onUnmount(_ context: UIContext) {
        for name in ["movie-voice-engine", "movie-make-voices", "movie-speak-lines", "movie-approve-voices"] { self.store.place(name, nil) }
    }

    func engineItems() -> [UIElement] {
        let ws = self.ws
        return ws.voiceEngineChoices.map { c in
            let id = c.id
            return MenuItem(c.title, checked: c.checked, disabled: ws.busy) { ws.voiceEngine = id }
        }
    }

    func templateEntries() -> [UIElement] {
        let store = self.store
        return [MenuItem("Edit Line Template") { store.request(.editTemplate("line")) }]
    }
}

/// The Voices page's column: the cast who speak, then each shot's lines.
@Component
public final class MovieVoicesContent: SingleChildElement {
    @Bindable let ws: MovieWorkspaceModel
    let store: MoviesStore
    @State var slot: [ModelsRowID] = [ModelsRowID("slot")]

    public init(store: MoviesStore) {
        self.ws = store.workspace
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 22) {
            if self.ws.voicesEmpty {
                VStack(spacing: 8) {
                    Image(nsImage: MovieIcons.symbol("waveform", size: 22)).renderingMode(.template).foregroundColor(.tertiaryLabel)
                    Text("No dialogue").font(Theme.current.typography.headline)
                    Text("No shot has lines. Add them on the Shot List page, or approve and go on.")
                        .font(Theme.current.typography.callout)
                        .foregroundColor(.secondaryLabel)
                }
                .frame(maxWidth: .infinity, minHeight: 200)
            } else {
                Text("CAST").font(Theme.current.typography.footnote).foregroundColor(.tertiaryLabel)
                VList(alignment: .leading, spacing: 0, items: self.slot) { _ in
                    MovieRows(store: self.store, list: "voices", spacing: 16) { id in MovieVoicesContent.voice(self.store, id) }
                }
                Text("LINES").font(Theme.current.typography.footnote).foregroundColor(.tertiaryLabel).padding(.top, 6)
                VList(alignment: .leading, spacing: 0, items: self.slot) { _ in
                    MovieRows(store: self.store, list: "lines", spacing: 16) { id in MovieVoicesContent.lines(self.store, id) }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    static func voice(_ store: MoviesStore, _ id: String) -> UIElement {
        guard let item: MovieCharacterItem = store.item(id) else { return EmptyElement() }
        return MovieVoiceCard(store: store, item: item)
    }

    static func lines(_ store: MoviesStore, _ id: String) -> UIElement {
        guard let item: MovieShotItem = store.item(id) else { return EmptyElement() }
        return MovieShotLinesCard(store: store, item: item)
    }
}

/// A speaking character's voice: its description and its takes (one chosen).
@Component
public final class MovieVoiceCard: SingleChildElement {
    @Bindable let item: MovieCharacterItem
    @Bindable let ws: MovieWorkspaceModel
    let store: MoviesStore
    @State var slot: [ModelsRowID] = [ModelsRowID("slot")]
    private var frame: SIMD4<Float> = .zero

    public init(store: MoviesStore, item: MovieCharacterItem) {
        self.item = item
        self.ws = store.workspace
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Text(self.item.name).font(Theme.current.typography.headline)
                Spacer()
                Button(self.item.makeTitle) { self.store.request(.makeVoice(self.item.id)) }
                    .buttonStyle(.bordered)
                    .disabled(self.ws.busy)
                    .help("A voice for \(self.item.name) from the description (you see the cost first)")
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text("Voice").font(Theme.current.typography.subheadline).foregroundColor(.secondaryLabel)
                    Text("edit, then make another take").font(Theme.current.typography.footnote).foregroundColor(.tertiaryLabel)
                }
                TextEditor(text: $item.voice).lineWrapping(.soft).label("Voice").frame(height: 44).frame(maxWidth: .infinity)
            }
            if self.item.hasTakes {
                VList(alignment: .leading, spacing: 0, items: self.slot) { _ in
                    MovieSoundTakeStrip(store: self.store, list: "voice:" + self.item.id + ".takes")
                }
            } else {
                Text("No voice yet").font(Theme.current.typography.footnote).foregroundColor(.tertiaryLabel)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.card, in: .rect(cornerRadius: Theme.current.radii.lg))
        .border(.separator, width: 1, in: .rect(cornerRadius: Theme.current.radii.lg))
        .id("movie-voice:" + self.item.id)
        .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.placed)
    }

    func placed(_ frame: SIMD4<Float>) {
        self.frame = frame
        self.store.place("movie-voice:" + self.item.id, frame)
        self.store.place("movie-voice-card", frame)
    }

    public override func onUnmount(_ context: UIContext) {
        self.store.place("movie-voice:" + self.item.id, nil)
        self.store.unplace("movie-voice-card", self.frame)
    }
}

/// A shot's lines: its number, framing and length, lip-sync and whether its lines fit, then each line with its takes.
@Component
public final class MovieShotLinesCard: SingleChildElement {
    @Bindable let item: MovieShotItem
    @Bindable let ws: MovieWorkspaceModel
    let store: MoviesStore
    @State var slot: [ModelsRowID] = [ModelsRowID("slot")]
    private var frame: SIMD4<Float> = .zero

    public init(store: MoviesStore, item: MovieShotItem) {
        self.item = item
        self.ws = store.workspace
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("\(self.item.number)")
                    .font(Theme.current.typography.footnote)
                    .foregroundColor(.accent)
                    .frame(minWidth: 22, minHeight: 22)
                    .background(.accent.withAlpha(0.15), in: .circle)
                Text(self.item.info).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
                if self.item.talking {
                    HStack(spacing: 4) {
                        Image(nsImage: MovieIcons.symbol("mouth")).renderingMode(.template).foregroundColor(.accent)
                        Text("Lip-sync").font(Theme.current.typography.footnote).foregroundColor(.accent)
                    }
                    .help(self.item.lipSyncBadgeHelp)
                }
                if !self.item.needs.isEmpty {
                    HStack(spacing: 4) {
                        Image(nsImage: MovieIcons.symbol("exclamationmark.triangle")).renderingMode(.template).foregroundColor(.warning)
                        Text(self.item.needs).font(Theme.current.typography.footnote).foregroundColor(.warning)
                    }
                }
                Spacer(minLength: 2)
                Button(action: { self.store.request(.speakShot(self.item.id)) }) {
                    Image(nsImage: MovieIcons.symbol("arrow.clockwise")).renderingMode(.template)
                }
                .buttonStyle(.borderless)
                .disabled(self.ws.busy)
                .accessibilityLabel("Speak Again")
                .help("Speak this shot's lines again (you see the cost first)")
            }
            VList(alignment: .leading, spacing: 0, items: self.slot) { _ in
                MovieRows(store: self.store, list: "shot:" + self.item.id + ".lines", spacing: 8) { id in
                    MovieShotLinesCard.line(self.store, id)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.card, in: .rect(cornerRadius: Theme.current.radii.lg))
        .border(.separator, width: 1, in: .rect(cornerRadius: Theme.current.radii.lg))
        .id("movie-lines:" + self.item.id)
        .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.placed)
    }

    func placed(_ frame: SIMD4<Float>) {
        self.frame = frame
        self.store.place("movie-lines:" + self.item.id, frame)
        self.store.place("movie-lines-card", frame)
    }

    public override func onUnmount(_ context: UIContext) {
        self.store.place("movie-lines:" + self.item.id, nil)
        self.store.unplace("movie-lines-card", self.frame)
    }

    static func line(_ store: MoviesStore, _ id: String) -> UIElement {
        guard let item: MovieShotLineItem = store.item(id) else { return EmptyElement() }
        return MovieSpokenLine(store: store, item: item)
    }
}

/// A line in a shot's lines card: who says it, the words, how, its marks, and its takes.
@Component
public final class MovieSpokenLine: SingleChildElement {
    @Bindable let item: MovieShotLineItem
    let store: MoviesStore
    @State var slot: [ModelsRowID] = [ModelsRowID("slot")]

    public init(store: MoviesStore, item: MovieShotLineItem) {
        self.item = item
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .top, spacing: 6) {
                Text(self.item.speaker).font(Theme.current.typography.subheadline)
                Text(self.item.text).font(Theme.current.typography.callout)
                if !self.item.delivery.isEmpty {
                    Text("(" + self.item.delivery + ")").font(Theme.current.typography.footnote).foregroundColor(.tertiaryLabel)
                }
                if !self.item.marks.isEmpty {
                    Text(self.item.marks).font(Theme.current.typography.footnote).foregroundColor(.accent).help(self.item.marksHelp)
                }
            }
            if self.item.hasTakes {
                VList(alignment: .leading, spacing: 0, items: self.slot) { _ in
                    MovieSoundTakeStrip(store: self.store, list: "line:" + self.item.shot + ":" + self.item.id + ".takes")
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: Sound

/// Sound: each shot's effects (from its sound prompt, as long as the shot) and each scene's music, plus how loud each
/// kind plays in the film.
@Component
public final class MovieSoundPage: SingleChildElement {
    @Bindable let ws: MovieWorkspaceModel
    let store: MoviesStore
    @State var slot: [ModelsRowID] = [ModelsRowID("slot")]

    public init(store: MoviesStore) {
        self.ws = store.workspace
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(self.ws.pageTitle).font(Theme.current.typography.title2)
                    Text(self.ws.pageSubtitle).font(Theme.current.typography.callout).foregroundColor(.secondaryLabel)
                }
                Spacer()
                HStack(spacing: 8) {
                    if self.ws.makeEffects.shown {
                        Button(self.ws.makeEffects.title) { self.store.request(.press("makeEffects")) }
                            .buttonStyle(self.ws.makeEffects.prominent ? .borderedProminent : .bordered)
                            .disabled(!self.ws.makeEffects.enabled)
                            .help(self.ws.makeEffects.help)
                            .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.effectsPlaced)
                    }
                    Button(self.ws.makeMusic.title) { self.store.request(.press("makeMusic")) }
                        .buttonStyle(self.ws.makeMusic.prominent ? .borderedProminent : .bordered)
                        .disabled(!self.ws.makeMusic.enabled)
                        .help(self.ws.makeMusic.help)
                        .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.musicPlaced)
                    Button(self.ws.approveSound.title) { self.store.request(.press("approveSound")) }
                        .buttonStyle(.borderedProminent)
                        .disabled(!self.ws.approveSound.enabled)
                        .help(self.ws.approveSound.help)
                        .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.approvePlaced)
                }
                .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, MovieMetrics.pageInset)
            .padding(.top, 18)
            .padding(.bottom, 14)
            Divider()
            VList(spacing: 0, items: self.slot) { _ in MoviePageScroll(store: self.store, content: MovieSoundContent(store: self.store)) }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    func effectsPlaced(_ frame: SIMD4<Float>) { self.store.place("movie-make-effects", frame) }
    func musicPlaced(_ frame: SIMD4<Float>) { self.store.place("movie-make-music", frame) }
    func approvePlaced(_ frame: SIMD4<Float>) { self.store.place("movie-approve-sound", frame) }

    public override func onUnmount(_ context: UIContext) {
        for name in ["movie-make-effects", "movie-make-music", "movie-approve-sound"] { self.store.place(name, nil) }
    }
}

/// The Sound page's column: the mix, the music, then the effects.
@Component
public final class MovieSoundContent: SingleChildElement {
    @Bindable let ws: MovieWorkspaceModel
    let store: MoviesStore
    @State var slot: [ModelsRowID] = [ModelsRowID("slot")]

    public init(store: MoviesStore) {
        self.ws = store.workspace
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 22) {
            VStack(alignment: .leading, spacing: 8) {
                Text("MIX").font(Theme.current.typography.footnote).foregroundColor(.tertiaryLabel)
                HStack(spacing: 12) {
                    Slider("Dialogue", value: $ws.mixDialogue, in: 0 ... 1).frame(width: 340)
                    Text(MovieSoundContent.percent(self.ws.mixDialogue)).font(Theme.current.typography.footnote)
                        .foregroundColor(.secondaryLabel).frame(width: 44, alignment: .trailing)
                }
                .help("How loud the lines play")
                HStack(spacing: 12) {
                    Slider("Effects", value: $ws.mixEffects, in: 0 ... 1).frame(width: 340)
                    Text(MovieSoundContent.percent(self.ws.mixEffects)).font(Theme.current.typography.footnote)
                        .foregroundColor(.secondaryLabel).frame(width: 44, alignment: .trailing)
                }
                .help("How loud each shot's sound effects play")
                HStack(spacing: 12) {
                    Slider("Music", value: $ws.mixMusic, in: 0 ... 1).frame(width: 340)
                    Text(MovieSoundContent.percent(self.ws.mixMusic)).font(Theme.current.typography.footnote)
                        .foregroundColor(.secondaryLabel).frame(width: 44, alignment: .trailing)
                }
                .help("How loud the music plays when no one speaks")
                HStack(spacing: 12) {
                    Slider("Under dialogue", value: $ws.mixDuck, in: 0 ... 1).frame(width: 340)
                    Text(MovieSoundContent.percent(self.ws.mixDuck)).font(Theme.current.typography.footnote)
                        .foregroundColor(.secondaryLabel).frame(width: 44, alignment: .trailing)
                }
                .help("The music's level while someone speaks, as a share of its own (it dips and comes back)")
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.card, in: .rect(cornerRadius: Theme.current.radii.lg))
            .border(.separator, width: 1, in: .rect(cornerRadius: Theme.current.radii.lg))
            Text("MUSIC").font(Theme.current.typography.footnote).foregroundColor(.tertiaryLabel)
            VList(alignment: .leading, spacing: 0, items: self.slot) { _ in
                MovieRows(store: self.store, list: "music", spacing: 16) { id in MovieSoundContent.cue(self.store, id) }
            }
            Text("EFFECTS").font(Theme.current.typography.footnote).foregroundColor(.tertiaryLabel).padding(.top, 6)
            VList(alignment: .leading, spacing: 0, items: self.slot) { _ in
                MovieRows(store: self.store, list: "effects", spacing: 16) { id in MovieSoundContent.effects(self.store, id) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// "80 %".
    static func percent(_ v: Double) -> String { "\(Int((v * 100).rounded())) %" }

    static func cue(_ store: MoviesStore, _ id: String) -> UIElement {
        guard let item: MovieMusicItem = store.item(id) else { return EmptyElement() }
        return MovieMusicCard(store: store, item: item)
    }

    static func effects(_ store: MoviesStore, _ id: String) -> UIElement {
        guard let item: MovieShotItem = store.item(id) else { return EmptyElement() }
        return MovieEffectsCard(store: store, item: item)
    }
}

/// A scene's music: its heading and length, its style, and its takes.
@Component
public final class MovieMusicCard: SingleChildElement {
    @Bindable let item: MovieMusicItem
    @Bindable let ws: MovieWorkspaceModel
    let store: MoviesStore
    @State var slot: [ModelsRowID] = [ModelsRowID("slot")]
    private var frame: SIMD4<Float> = .zero

    public init(store: MoviesStore, item: MovieMusicItem) {
        self.item = item
        self.ws = store.workspace
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(self.item.heading).font(Theme.current.typography.headline)
                Text(self.item.seconds).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
                Spacer()
                Button(self.item.makeTitle) { self.store.request(.makeCue(self.item.id)) }
                    .buttonStyle(.bordered)
                    .disabled(self.ws.busy)
                    .help("Music for this scene (you see the cost first)")
            }
            TextEditor(text: $item.prompt).lineWrapping(.soft).label("Music style").frame(height: 44).frame(maxWidth: .infinity)
            if self.item.hasTakes {
                VList(alignment: .leading, spacing: 0, items: self.slot) { _ in
                    MovieSoundTakeStrip(store: self.store, list: "music:" + self.item.id + ".takes")
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.card, in: .rect(cornerRadius: Theme.current.radii.lg))
        .border(.separator, width: 1, in: .rect(cornerRadius: Theme.current.radii.lg))
        .id("movie-music:" + self.item.id)
        .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.placed)
    }

    func placed(_ frame: SIMD4<Float>) {
        self.frame = frame
        self.store.place("movie-music:" + self.item.id, frame)
        self.store.place("movie-music-card", frame)
    }

    public override func onUnmount(_ context: UIContext) {
        self.store.place("movie-music:" + self.item.id, nil)
        self.store.unplace("movie-music-card", self.frame)
    }
}

/// A shot's sound effects: what it sounds like, its length, and its takes.
@Component
public final class MovieEffectsCard: SingleChildElement {
    @Bindable let item: MovieShotItem
    @Bindable let ws: MovieWorkspaceModel
    let store: MoviesStore
    @State var slot: [ModelsRowID] = [ModelsRowID("slot")]
    private var frame: SIMD4<Float> = .zero

    public init(store: MoviesStore, item: MovieShotItem) {
        self.item = item
        self.ws = store.workspace
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("\(self.item.number)")
                    .font(Theme.current.typography.footnote)
                    .foregroundColor(.accent)
                    .frame(minWidth: 22, minHeight: 22)
                    .background(.accent.withAlpha(0.15), in: .circle)
                TextField("", text: $item.sfx, prompt: "What it sounds like (rain on a tin roof, distant thunder)")
                    .accessibilityLabel("Sound effects")
                    .frame(maxWidth: .infinity)
                Text(self.item.durationText).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
                Button(action: { self.store.request(.makeShotEffects(self.item.id)) }) {
                    Image(nsImage: MovieIcons.symbol("arrow.clockwise")).renderingMode(.template)
                }
                .buttonStyle(.borderless)
                .disabled(self.ws.busy || !self.item.canEffects)
                .accessibilityLabel("Make Effects")
                .help(self.item.effectsHelp)
            }
            if self.item.hasSounds {
                VList(alignment: .leading, spacing: 0, items: self.slot) { _ in
                    MovieSoundTakeStrip(store: self.store, list: "effects:" + self.item.id + ".takes")
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.card, in: .rect(cornerRadius: Theme.current.radii.lg))
        .border(.separator, width: 1, in: .rect(cornerRadius: Theme.current.radii.lg))
        .id("movie-effects:" + self.item.id)
        .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.placed)
    }

    func placed(_ frame: SIMD4<Float>) {
        self.frame = frame
        self.store.place("movie-effects:" + self.item.id, frame)
        self.store.place("movie-effects-card", frame)
    }

    public override func onUnmount(_ context: UIContext) {
        self.store.place("movie-effects:" + self.item.id, nil)
        self.store.unplace("movie-effects-card", self.frame)
    }
}

// MARK: Sound takes

/// A row of sound takes: each with its player (the library's `MediaPlayer`: its waveform seeks, Space plays or
/// pauses), "Take N" to choose it and a button to open it in the viewer; its menu chooses, opens, reveals or moves it
/// to the Trash. One take plays at a time; under the viewer none does.
@Component
public final class MovieSoundTakeStrip: SingleChildElement {
    let store: MoviesStore
    let list: String
    @State var slot: [ModelsRowID] = [ModelsRowID("slot")]

    public init(store: MoviesStore, list: String) {
        self.store = store
        self.list = list
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        ScrollView(.horizontal, showsIndicators: false) {
            VList(alignment: .leading, spacing: 0, items: self.slot) { _ in
                MovieRowsAcross(store: self.store, list: self.list, spacing: 8) { id in MovieSoundTakeStrip.cell(self.store, id) }
            }
            .padding(2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    static func cell(_ store: MoviesStore, _ id: String) -> UIElement {
        guard let item: MovieTakeItem = store.item(id) else { return EmptyElement() }
        return MovieSoundTakeCell(store: store, item: item)
    }
}

/// One sound take in its capsule: the chosen one tinted in the accent.
@Component
public final class MovieSoundTakeCell: SingleChildElement {
    @Bindable let item: MovieTakeItem
    @Bindable let ws: MovieWorkspaceModel
    @Bindable let viewer: ViewerModel
    let store: MoviesStore
    @State var slot: [ModelsRowID] = [ModelsRowID("slot")]

    public init(store: MoviesStore, item: MovieTakeItem) {
        self.item = item
        self.ws = store.workspace
        self.viewer = ResultsStore.shared.viewer
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        HStack(spacing: 6) {
            if self.viewer.shown {
                EmptyElement().frame(width: MovieSoundTakeCell.playerWidth, height: MovieSoundTakeCell.playerHeight)
            } else {
                VList(spacing: 0, items: self.slot) { _ in MovieSoundTakeCell.player(self.item) }
                    .frame(width: MovieSoundTakeCell.playerWidth, height: MovieSoundTakeCell.playerHeight)
            }
            Button(action: { self.select() }) {
                HStack(spacing: 4) {
                    Text(self.item.label).font(Theme.current.typography.footnote)
                    if self.item.selected {
                        Image(nsImage: MovieIcons.symbol("checkmark.circle.fill")).renderingMode(.template).foregroundColor(.accent)
                    }
                }
            }
            .buttonStyle(.plain)
            .disabled(self.ws.busy)
            .help(self.item.help)
            Button(action: { self.open() }) {
                Image(nsImage: MovieIcons.symbol("arrow.up.left.and.arrow.down.right", size: 10)).renderingMode(.template)
                    .foregroundColor(.secondaryLabel)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Open in Viewer")
            .help("Open in the viewer")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(self.item.selected ? .accent.withAlpha(0.12) : .fill, in: .capsule)
        .border(self.item.selected ? .accent : .separator, width: self.item.selected ? 1.5 : 1, in: .capsule)
        .contextMenu(self.menuEntries)
    }

    static let playerWidth: Float = 220
    static let playerHeight: Float = 28

    /// The take's compact player; starting it pauses whichever take played before.
    static func player(_ item: MovieTakeItem) -> UIElement {
        let player = MediaPlayer(item.label, url: item.url, kind: .audio)
        player.onStateChange = { p in MovieSoundPlaying.started(p) }
        return player
    }

    func select() {
        guard !self.ws.busy else { return }
        self.store.request(.selectTake(self.item.owner, self.item.id))
    }

    func open() { self.store.request(.openTake(self.item.owner, self.item.id)) }

    func menuEntries() -> [UIElement] {
        let store = self.store, owner = self.item.owner, id = self.item.id
        return [
            MenuItem("Choose", disabled: self.ws.busy) { store.request(.selectTake(owner, id)) },
            MenuItem("Open in Viewer") { store.request(.openTake(owner, id)) },
            MenuItem("Reveal in Finder") { store.request(.revealTake(owner, id)) },
            MenuSeparator(),
            MenuItem("Move to Trash", role: .destructive) { store.request(.deleteTake(owner, id)) },
        ]
    }
}

/// The sound take that plays: one at a time, as the SwiftUI pages' shared player did. Its players live in one window
/// (the main one), on its thread.
enum MovieSoundPlaying {
    nonisolated(unsafe) private static weak var current: MediaPlayer?

    static func started(_ player: MediaPlayer) {
        guard player.isPlaying else { return }
        if let other = self.current, other !== player, other.isPlaying { other.pause() }
        self.current = player
    }
}
