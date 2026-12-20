import AppKit
import Foundation
import MetalGraphicsLib
import MGSurfaces
import ReactiveUI

// The writing stages' pages: Idea, Story, Script and Shot List. Each page is its title and buttons over its
// scrolling column (`MoviePageScroll`); what the fields write goes back to the bridge, the buttons ask main.

/// Idea: what the film is about, how it looks and how long it runs. The model develops the story from it.
@Component
public final class MovieIdeaPage: SingleChildElement {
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
                    if self.ws.hasStory {
                        Button("Go to Story") { self.store.request(.goToStory) }.buttonStyle(.bordered)
                    }
                    Button(self.ws.writeStory.title) { self.store.request(.press("writeStory")) }
                        .buttonStyle(.borderedProminent)
                        .disabled(!self.ws.writeStory.enabled)
                        .help(self.ws.writeStory.help)
                        .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.writePlaced)
                }
                .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, MovieMetrics.pageInset)
            .padding(.top, 18)
            .padding(.bottom, 14)
            Divider()
            VList(spacing: 0, items: self.slot) { _ in MoviePageScroll(store: self.store, content: MovieIdeaFields(store: self.store)) }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    func writePlaced(_ frame: SIMD4<Float>) { self.store.place("movie-write-story", frame) }

    public override func onUnmount(_ context: UIContext) { self.store.place("movie-write-story", nil) }
}

/// The Idea page's fields: title, idea, style, shape, length, budget and the model that writes.
@Component
public final class MovieIdeaFields: SingleChildElement {
    @Bindable let ws: MovieWorkspaceModel
    let store: MoviesStore

    public init(store: MoviesStore) {
        self.ws = store.workspace
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Title").font(Theme.current.typography.subheadline).foregroundColor(.secondaryLabel)
                TextField("", text: $ws.title, prompt: "Untitled Movie").accessibilityLabel("Title").frame(width: 420)
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text("Idea").font(Theme.current.typography.subheadline).foregroundColor(.secondaryLabel)
                    Text("a logline, a paragraph, or a full treatment").font(Theme.current.typography.footnote).foregroundColor(.tertiaryLabel)
                }
                TextEditor(text: $ws.idea).lineWrapping(.soft).label("Idea").frame(height: 120)
                    .padding(6)
                    .background(.fill, in: .rect(cornerRadius: Theme.current.radii.md))
                    .frame(maxWidth: .infinity)
                    .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.ideaPlaced)
            }
            HStack(alignment: .top, spacing: 28) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Style").font(Theme.current.typography.subheadline).foregroundColor(.secondaryLabel)
                    Menu(self.ws.styleTitle, items: self.styleItems).frame(width: MovieMetrics.fieldWidth, alignment: .leading)
                        .help("How the film looks: every keyframe and clip is made in it")
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("Shape").font(Theme.current.typography.subheadline).foregroundColor(.secondaryLabel)
                    Picker("", selection: $ws.aspect) {
                        Text("16:9").tag("wide")
                        Text("9:16").tag("vertical")
                        Text("1:1").tag("square")
                    }
                    .pickerStyle(.segmented)
                    .accessibilityLabel("Shape")
                    .frame(width: 240)
                }
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text("Length").font(Theme.current.typography.subheadline).foregroundColor(.secondaryLabel)
                        Text(self.ws.lengthText).font(Theme.current.typography.footnote).foregroundColor(.tertiaryLabel)
                    }
                    Slider("", value: $ws.length, in: 30 ... 1200, step: 15).accessibilityLabel("Length")
                        .frame(width: MovieMetrics.fieldWidth)
                        .help("15 s steps up to 5 minutes, then whole minutes up to 20")
                        .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.lengthPlaced)
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text("Budget").font(Theme.current.typography.subheadline).foregroundColor(.secondaryLabel)
                    Text("cost sheets warn before a run would pass it").font(Theme.current.typography.footnote).foregroundColor(.tertiaryLabel)
                }
                HStack(spacing: 10) {
                    Text("$").foregroundColor(.secondaryLabel)
                    TextField("", text: $ws.budget, prompt: "none").accessibilityLabel("Budget")
                        .frame(width: 90)
                        .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.budgetPlaced)
                    Text(self.ws.estimateText)
                        .font(Theme.current.typography.footnote)
                        .foregroundColor(self.ws.estimateOver ? .warning : .secondaryLabel)
                        .help(self.ws.estimateHelp)
                }
            }
            Text(self.ws.styleBrief).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text("Writes with").font(Theme.current.typography.subheadline).foregroundColor(.secondaryLabel)
                    Text("a chat model on your GPU server").font(Theme.current.typography.footnote).foregroundColor(.tertiaryLabel)
                }
                if self.ws.llmEmpty {
                    Text("No chat models: add one in Servers › your GPU server › Models.")
                        .font(Theme.current.typography.callout)
                        .foregroundColor(.secondaryLabel)
                } else {
                    Menu(self.ws.llmTitle, items: self.llmItems)
                        .frame(maxWidth: 460, alignment: .leading)
                        .help("The chat model that writes the story, the script and the shot list")
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    func ideaPlaced(_ frame: SIMD4<Float>) { self.store.place("movie-idea", frame) }
    func lengthPlaced(_ frame: SIMD4<Float>) { self.store.place("movie-length", frame) }
    func budgetPlaced(_ frame: SIMD4<Float>) { self.store.place("movie-budget", frame) }

    public override func onUnmount(_ context: UIContext) {
        for name in ["movie-idea", "movie-length", "movie-budget"] { self.store.place(name, nil) }
    }

    func styleItems() -> [UIElement] {
        let ws = self.ws
        return ws.styleChoices.map { c in
            let id = c.id
            return MenuItem(c.title, checked: c.checked) { ws.style = id }
        }
    }

    func llmItems() -> [UIElement] {
        let ws = self.ws
        return ws.llmChoices.map { c in
            let id = c.id
            return MenuItem(c.title, checked: c.checked) { ws.llm = id }
        }
    }
}

/// Story: the bible (premise, tone, the score's theme, the characters with what drives them, the places) and the
/// outline (acts → sequences → scenes, each with its beat and seconds). Approved, the script is written from it a
/// scene at a time.
@Component
public final class MovieStoryPage: SingleChildElement {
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
                    Button(self.ws.rewriteStory.title) { self.store.request(.press("rewriteStory")) }
                        .buttonStyle(.bordered)
                        .disabled(!self.ws.rewriteStory.enabled)
                        .help(self.ws.rewriteStory.help)
                    Button(self.ws.approveStory.title) { self.store.request(.press("approveStory")) }
                        .buttonStyle(.borderedProminent)
                        .disabled(!self.ws.approveStory.enabled)
                        .help(self.ws.approveStory.help)
                        .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.approvePlaced)
                }
                .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, MovieMetrics.pageInset)
            .padding(.top, 18)
            .padding(.bottom, 14)
            Divider()
            VList(spacing: 0, items: self.slot) { _ in MoviePageScroll(store: self.store, content: MovieStoryFields(store: self.store)) }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    func approvePlaced(_ frame: SIMD4<Float>) { self.store.place("movie-approve-story", frame) }

    public override func onUnmount(_ context: UIContext) { self.store.place("movie-approve-story", nil) }
}

/// The Story page's column: premise, tone and theme, the characters, the places and the outline.
@Component
public final class MovieStoryFields: SingleChildElement {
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
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text("Premise").font(Theme.current.typography.subheadline).foregroundColor(.secondaryLabel)
                    Text("the whole story: setup, escalation, crisis, climax, resolution").font(Theme.current.typography.footnote).foregroundColor(.tertiaryLabel)
                }
                TextEditor(text: $ws.premise).lineWrapping(.soft).label("Premise").frame(height: 100)
                    .frame(maxWidth: .infinity)
                    .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.premisePlaced)
            }
            HStack(alignment: .top, spacing: 20) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Tone").font(Theme.current.typography.subheadline).foregroundColor(.secondaryLabel)
                    TextEditor(text: $ws.tone).lineWrapping(.soft).label("Tone").frame(height: 52).frame(maxWidth: .infinity)
                }
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text("Main theme").font(Theme.current.typography.subheadline).foregroundColor(.secondaryLabel)
                        Text("for the score").font(Theme.current.typography.footnote).foregroundColor(.tertiaryLabel)
                    }
                    TextEditor(text: $ws.theme).lineWrapping(.soft).label("Main theme").frame(height: 52).frame(maxWidth: .infinity)
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text("Characters").font(Theme.current.typography.subheadline).foregroundColor(.secondaryLabel)
                    Text("what they want and what stops them drives every scene; look and voice keep them the same")
                        .font(Theme.current.typography.footnote).foregroundColor(.tertiaryLabel)
                }
                VList(alignment: .leading, spacing: 0, items: self.slot) { _ in
                    MovieRows(store: self.store, list: "characters", spacing: 8) { id in MovieStoryFields.character(self.store, id) }
                }
                HStack(spacing: 14) {
                    Button(action: { self.store.request(.addCharacter) }) {
                        HStack(spacing: 5) {
                            Image(icon: .plus).foregroundColor(.accent)
                            Text("Add Character")
                        }
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Add Character")
                    Button(action: { self.store.request(.addNarrator) }) {
                        HStack(spacing: 5) {
                            Image(nsImage: MovieIcons.symbol("text.bubble")).renderingMode(.template).foregroundColor(.accent)
                            Text("Add Narrator")
                        }
                    }
                    .buttonStyle(.borderless)
                    .disabled(!self.ws.narratorAddable)
                    .accessibilityLabel("Add Narrator")
                    .help("A voice heard over the picture, never seen")
                    Spacer()
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text("Places").font(Theme.current.typography.subheadline).foregroundColor(.secondaryLabel)
                    Text("a fixed look keeps a place the same in every scene there").font(Theme.current.typography.footnote).foregroundColor(.tertiaryLabel)
                }
                VList(alignment: .leading, spacing: 0, items: self.slot) { _ in
                    MovieRows(store: self.store, list: "places", spacing: 8) { id in MovieStoryFields.place(self.store, id) }
                }
                HStack(spacing: 14) {
                    Button(action: { self.store.request(.addPlace) }) {
                        HStack(spacing: 5) {
                            Image(icon: .plus).foregroundColor(.accent)
                            Text("Add Place")
                        }
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Add Place")
                    Spacer()
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text("Outline").font(Theme.current.typography.subheadline).foregroundColor(.secondaryLabel)
                    Text("acts, sequences and scenes; each scene's beat and length").font(Theme.current.typography.footnote).foregroundColor(.tertiaryLabel)
                }
                VList(alignment: .leading, spacing: 0, items: self.slot) { _ in
                    MovieRows(store: self.store, list: "sequences", spacing: 14) { id in MovieStoryFields.sequence(self.store, id) }
                }
                .frame(maxWidth: .infinity)
                .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.outlinePlaced)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    func premisePlaced(_ frame: SIMD4<Float>) { self.store.place("movie-premise", frame) }
    func outlinePlaced(_ frame: SIMD4<Float>) { self.store.place("movie-outline", frame) }

    public override func onUnmount(_ context: UIContext) {
        self.store.place("movie-premise", nil)
        self.store.place("movie-outline", nil)
    }

    static func character(_ store: MoviesStore, _ id: String) -> UIElement {
        guard let item: MovieCharacterItem = store.item(id) else { return EmptyElement() }
        return MovieBibleCard(store: store, item: item)
    }

    static func place(_ store: MoviesStore, _ id: String) -> UIElement {
        guard let item: MoviePlaceItem = store.item(id) else { return EmptyElement() }
        return MoviePlaceRow(store: store, item: item)
    }

    static func sequence(_ store: MoviesStore, _ id: String) -> UIElement {
        guard let item: MovieSequenceItem = store.item(id) else { return EmptyElement() }
        return MovieOutlineSequence(store: store, item: item)
    }
}

/// A character in the story bible: name and role, what drives them, their look, voice and motif.
@Component
public final class MovieBibleCard: SingleChildElement {
    @Bindable let item: MovieCharacterItem
    let store: MoviesStore
    private var frame: SIMD4<Float>?

    public init(store: MoviesStore, item: MovieCharacterItem) {
        self.item = item
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                TextField("", text: $item.name, prompt: "Name").accessibilityLabel("Name").font(Theme.current.typography.headline).frame(width: 160)
                TextField("", text: $item.role, prompt: "Role").accessibilityLabel("Role").font(Theme.current.typography.footnote).frame(width: 140)
                if self.item.narrator {
                    Text("narrator · heard only").font(Theme.current.typography.footnote).foregroundColor(.tertiaryLabel)
                }
                Spacer()
                Button(action: { self.store.request(.removeCharacter(self.item.id)) }) {
                    Image(nsImage: MovieIcons.symbol("trash")).renderingMode(.template).foregroundColor(.secondaryLabel)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Remove " + self.item.name)
                .help("Remove " + self.item.name)
            }
            HStack(spacing: 10) {
                Text("Wants").font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel).frame(width: 64, alignment: .trailing)
                TextField("", text: $item.goal, prompt: "What they want").accessibilityLabel("Wants").font(Theme.current.typography.callout).frame(maxWidth: .infinity)
            }
            HStack(spacing: 10) {
                Text("Flaw").font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel).frame(width: 64, alignment: .trailing)
                TextField("", text: $item.flaw, prompt: "What stands in their way from inside").accessibilityLabel("Flaw").font(Theme.current.typography.callout).frame(maxWidth: .infinity)
            }
            HStack(spacing: 10) {
                Text("Arc").font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel).frame(width: 64, alignment: .trailing)
                TextField("", text: $item.arc, prompt: "How they change").accessibilityLabel("Arc").font(Theme.current.typography.callout).frame(maxWidth: .infinity)
            }
            HStack(spacing: 10) {
                Text("Relations").font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel).frame(width: 64, alignment: .trailing)
                TextField("", text: $item.relationships, prompt: "Who they are to the others").accessibilityLabel("Relations").font(Theme.current.typography.callout).frame(maxWidth: .infinity)
            }
            if !self.item.narrator {
                HStack(spacing: 10) {
                    Text("Look").font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel).frame(width: 64, alignment: .trailing)
                    TextField("", text: $item.look, prompt: "Age, face, hair, build, clothes").accessibilityLabel("Look").font(Theme.current.typography.callout).frame(maxWidth: .infinity)
                }
            }
            HStack(spacing: 10) {
                Text("Voice").font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel).frame(width: 64, alignment: .trailing)
                TextField("", text: $item.voice, prompt: "Gender, age, pitch, texture, accent, way of speaking").accessibilityLabel("Voice").font(Theme.current.typography.callout).frame(maxWidth: .infinity)
            }
            HStack(spacing: 10) {
                Text("Motif").font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel).frame(width: 64, alignment: .trailing)
                TextField("", text: $item.motif, prompt: "Their musical motif").accessibilityLabel("Motif").font(Theme.current.typography.callout).frame(maxWidth: .infinity)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.fill, in: .rect(cornerRadius: Theme.current.radii.md))
        .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.placed)
    }

    /// `movie-character-bible` (each card; the last laid out wins).
    func placed(_ frame: SIMD4<Float>) {
        self.frame = frame
        self.store.place("movie-character-bible", frame)
    }

    public override func onUnmount(_ context: UIContext) {
        if let frame { self.store.unplace("movie-character-bible", frame) }
        self.frame = nil
    }
}

/// A place in the story bible: its name and its fixed look.
@Component
public final class MoviePlaceRow: SingleChildElement {
    @Bindable let item: MoviePlaceItem
    let store: MoviesStore

    public init(store: MoviesStore, item: MoviePlaceItem) {
        self.item = item
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        HStack(alignment: .top, spacing: 10) {
            TextField("", text: $item.name, prompt: "Name").accessibilityLabel("Place name").font(Theme.current.typography.headline).frame(width: 220)
            TextField("", text: $item.look, prompt: "Look: architecture, materials, light, colours, weather").accessibilityLabel("Place look")
                .font(Theme.current.typography.callout)
                .frame(maxWidth: .infinity)
            Button(action: { self.store.request(.removePlace(self.item.id)) }) {
                Image(nsImage: MovieIcons.symbol("trash")).renderingMode(.template).foregroundColor(.secondaryLabel)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Remove " + self.item.name)
            .help("Remove " + self.item.name)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.fill, in: .rect(cornerRadius: Theme.current.radii.md))
    }
}

/// A sequence of the outline: its act and number, title and time, what it does, and its scenes.
@Component
public final class MovieOutlineSequence: SingleChildElement {
    @Bindable let item: MovieSequenceItem
    let store: MoviesStore
    @State var slot: [ModelsRowID] = [ModelsRowID("slot")]

    public init(store: MoviesStore, item: MovieSequenceItem) {
        self.item = item
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Text(self.item.header).font(Theme.current.typography.footnote).foregroundColor(.tertiaryLabel)
                TextField("", text: $item.title, prompt: "Sequence title").accessibilityLabel("Sequence title").font(Theme.current.typography.headline)
                    .frame(maxWidth: .infinity)
                Text(self.item.total).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
            }
            TextField("", text: $item.summary, prompt: "What this sequence does").accessibilityLabel("Sequence summary")
                .font(Theme.current.typography.callout)
                .frame(maxWidth: .infinity)
            VList(alignment: .leading, spacing: 0, items: self.slot) { _ in
                MovieRows(store: self.store, list: self.item.id + ".scenes", spacing: 4) { id in MovieOutlineSequence.scene(self.store, id) }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.card, in: .rect(cornerRadius: Theme.current.radii.lg))
        .border(.separator, width: 1, in: .rect(cornerRadius: Theme.current.radii.lg))
    }

    static func scene(_ store: MoviesStore, _ id: String) -> UIElement {
        guard let item: MovieSceneItem = store.item(id) else { return EmptyElement() }
        return MovieOutlineScene(store: store, item: item)
    }
}

/// A scene of the outline: its heading, place and seconds on screen, its beat and who is in it.
@Component
public final class MovieOutlineScene: SingleChildElement {
    @Bindable let item: MovieSceneItem
    let store: MoviesStore

    public init(store: MoviesStore, item: MovieSceneItem) {
        self.item = item
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(self.item.code).font(Theme.current.typography.mono).foregroundColor(.tertiaryLabel)
                TextField("", text: $item.heading, prompt: "INT. PLACE – TIME").accessibilityLabel("Scene heading").font(Theme.current.typography.subheadline)
                    .frame(maxWidth: .infinity)
                if !self.item.locationChoices.isEmpty {
                    Menu(self.item.locationTitle, items: self.locationItems)
                        .frame(width: 150, alignment: .leading)
                        .help("Where it happens: its look goes into every keyframe")
                }
                Text(self.item.secondsText).font(Theme.current.typography.footnote).lineLimit(1)
                Stepper("", value: $item.seconds, in: 4 ... 600, step: 5)
                    .accessibilityLabel("Scene length")
                    .help("How long the scene runs on screen")
            }
            TextField("", text: $item.beat, prompt: "Beat: what they want / what opposes them / how it turns").accessibilityLabel("Scene beat")
                .font(Theme.current.typography.callout)
                .frame(maxWidth: .infinity)
            if !self.item.cast.isEmpty {
                Text(self.item.cast).font(Theme.current.typography.footnote).foregroundColor(.tertiaryLabel)
            }
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    func locationItems() -> [UIElement] {
        let item = self.item
        return item.locationChoices.map { c in
            let id = c.id
            return MenuItem(c.title, checked: c.checked) { item.location = id }
        }
    }
}

/// Script: every scene written from the outline, with its dialogue; a film in several sequences has each sequence's
/// title, Rewrite Sequence and its editor's notes over its first scene.
@Component
public final class MovieScriptPage: SingleChildElement {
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
                    Toggle("Critique pass", isOn: $ws.critique)
                        .help("After the scenes, an editor reads each sequence and revises its dialogue, pacing and continuity (one more request per sequence)")
                    Button(self.ws.writeScript.title) { self.store.request(.press("writeScript")) }
                        .buttonStyle(self.ws.writeScript.prominent ? .borderedProminent : .bordered)
                        .disabled(!self.ws.writeScript.enabled)
                        .help(self.ws.writeScript.help)
                        .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.writePlaced)
                    Button(self.ws.approveScript.title) { self.store.request(.press("approveScript")) }
                        .buttonStyle(.borderedProminent)
                        .disabled(!self.ws.approveScript.enabled)
                        .help(self.ws.approveScript.help)
                        .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.approvePlaced)
                }
                .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, MovieMetrics.pageInset)
            .padding(.top, 18)
            .padding(.bottom, 14)
            Divider()
            VList(spacing: 0, items: self.slot) { _ in MoviePageScroll(store: self.store, content: MovieScriptFields(store: self.store)) }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    func writePlaced(_ frame: SIMD4<Float>) { self.store.place("movie-write-script", frame) }
    func approvePlaced(_ frame: SIMD4<Float>) { self.store.place("movie-approve-script", frame) }

    public override func onUnmount(_ context: UIContext) {
        self.store.place("movie-write-script", nil)
        self.store.place("movie-approve-script", nil)
    }
}

/// The Script page's column: the logline, each scene (under its sequence's header), Add Scene.
@Component
public final class MovieScriptFields: SingleChildElement {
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
            VStack(alignment: .leading, spacing: 6) {
                Text("Logline").font(Theme.current.typography.subheadline).foregroundColor(.secondaryLabel)
                TextField("", text: $ws.logline, prompt: "One sentence").accessibilityLabel("Logline").frame(maxWidth: .infinity)
            }
            VList(alignment: .leading, spacing: 0, items: self.slot) { _ in
                MovieRows(store: self.store, list: "script", spacing: 22) { id in MovieScriptFields.row(self.store, id) }
            }
            .frame(maxWidth: .infinity)
            Button(action: { self.store.request(.addScene) }) {
                HStack(spacing: 5) {
                    Image(icon: .plus).foregroundColor(.accent)
                    Text("Add Scene")
                }
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Add Scene")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// A sequence's header (`seq:<id>`) or a scene's editor (`scene:<id>`).
    static func row(_ store: MoviesStore, _ id: String) -> UIElement {
        if let item: MovieSequenceItem = store.item(id) { return MovieSequenceHeader(store: store, item: item) }
        if let item: MovieSceneItem = store.item(id) { return MovieSceneEditor(store: store, item: item) }
        return EmptyElement()
    }
}

/// A sequence's title over its first scene, Rewrite Sequence, and the editor's notes on it.
@Component
public final class MovieSequenceHeader: SingleChildElement {
    @Bindable let item: MovieSequenceItem
    @Bindable let ws: MovieWorkspaceModel
    let store: MoviesStore
    private var frame: SIMD4<Float>?

    public init(store: MoviesStore, item: MovieSequenceItem) {
        self.item = item
        self.ws = store.workspace
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Text(self.item.header).font(Theme.current.typography.footnote).foregroundColor(.tertiaryLabel)
                TextField("", text: $item.title, prompt: "Sequence title").accessibilityLabel("Sequence title").font(Theme.current.typography.headline)
                    .frame(maxWidth: .infinity)
                Button("Rewrite Sequence…") { self.store.request(.rewriteSequence(self.item.id.dropFirstColon)) }
                    .buttonStyle(.borderless)
                    .disabled(self.ws.busy)
                    .help("Writes this sequence's scenes again, then its critique (you see the cost first)")
            }
            if !self.item.notes.isEmpty {
                DisclosureGroup("Editor's notes", isExpanded: $item.notesOpen) {
                    Text(self.item.notes).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.notesPlaced)
            }
        }
        .padding(.top, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    func notesPlaced(_ frame: SIMD4<Float>) {
        self.frame = frame
        self.store.place("movie-critique-notes", frame)
    }

    public override func onUnmount(_ context: UIContext) {
        if let frame { self.store.unplace("movie-critique-notes", frame) }
        self.frame = nil
    }
}

/// A scene in the script: its heading and sequence, Rewrite and Remove, its beat, summary and action, its lines
/// (who, what, how) and the music's mood.
@Component
public final class MovieSceneEditor: SingleChildElement {
    @Bindable let item: MovieSceneItem
    @Bindable let ws: MovieWorkspaceModel
    let store: MoviesStore
    @State var slot: [ModelsRowID] = [ModelsRowID("slot")]

    public init(store: MoviesStore, item: MovieSceneItem) {
        self.item = item
        self.ws = store.workspace
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Text(self.item.code).font(Theme.current.typography.mono).foregroundColor(.tertiaryLabel)
                TextField("", text: $item.heading, prompt: "INT. PLACE – TIME").accessibilityLabel("Scene heading").font(Theme.current.typography.headline)
                    .frame(maxWidth: .infinity)
                if !self.item.sequenceChoices.isEmpty {
                    Menu(self.item.sequenceTitle, items: self.sequenceItems)
                        .frame(width: 130, alignment: .leading)
                        .help("The sequence this scene is made in")
                }
                Button(action: { self.store.request(.rewriteScene(self.item.id.dropFirstColon)) }) {
                    Image(nsImage: MovieIcons.symbol("arrow.clockwise")).renderingMode(.template).foregroundColor(.secondaryLabel)
                }
                .buttonStyle(.borderless)
                .disabled(self.ws.busy)
                .accessibilityLabel("Rewrite Scene")
                .help(self.item.written ? "Write this scene again (you see the cost first)" : "Write this scene (you see the cost first)")
                Button(action: { self.store.request(.removeScene(self.item.id.dropFirstColon)) }) {
                    Image(nsImage: MovieIcons.symbol("trash")).renderingMode(.template).foregroundColor(.secondaryLabel)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Remove Scene")
                .help("Remove this scene")
            }
            if !self.item.beat.isEmpty {
                Text(self.item.beat).font(Theme.current.typography.footnote).foregroundColor(.tertiaryLabel)
                    .help("The scene's beat, from the outline (Story)")
            }
            if !self.item.written {
                Text("Not written yet").font(Theme.current.typography.footnote).foregroundColor(.warning)
            }
            TextField("", text: $item.summary, prompt: "Summary").accessibilityLabel("Scene summary").foregroundColor(.secondaryLabel).frame(maxWidth: .infinity)
            TextEditor(text: $item.action).lineWrapping(.soft).label("Action").frame(height: 64).frame(maxWidth: .infinity)
            VList(alignment: .leading, spacing: 0, items: self.slot) { _ in
                MovieRows(store: self.store, list: self.item.id + ".lines", spacing: 6) { id in MovieSceneEditor.line(self.store, id) }
            }
            HStack(spacing: 14) {
                Button(action: { self.store.request(.addLine(self.item.id.dropFirstColon)) }) {
                    HStack(spacing: 5) {
                        Image(nsImage: MovieIcons.symbol("text.bubble")).renderingMode(.template).foregroundColor(.accent)
                        Text("Add Line")
                    }
                }
                .buttonStyle(.borderless)
                .disabled(!self.ws.canAddLine)
                .accessibilityLabel("Add Line")
                Spacer()
            }
            HStack(spacing: 6) {
                Image(nsImage: MovieIcons.symbol("music.note")).renderingMode(.template).foregroundColor(.tertiaryLabel)
                    .help("The score for this scene")
                TextField("", text: $item.mood, prompt: "Music mood: genre, tempo, instruments").accessibilityLabel("Music mood")
                    .font(Theme.current.typography.footnote)
                    .frame(maxWidth: .infinity)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.card, in: .rect(cornerRadius: Theme.current.radii.lg))
        .border(.separator, width: 1, in: .rect(cornerRadius: Theme.current.radii.lg))
    }

    func sequenceItems() -> [UIElement] {
        let item = self.item
        return item.sequenceChoices.map { c in
            let id = c.id
            return MenuItem(c.title, checked: c.checked) { item.sequence = id }
        }
    }

    static func line(_ store: MoviesStore, _ id: String) -> UIElement {
        guard let item: MovieLineItem = store.item(id) else { return EmptyElement() }
        return MovieSceneLine(store: store, item: item)
    }
}

/// A line of a scene: who says it, the words, how.
@Component
public final class MovieSceneLine: SingleChildElement {
    @Bindable let item: MovieLineItem
    let store: MoviesStore

    public init(store: MoviesStore, item: MovieLineItem) {
        self.item = item
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        HStack(alignment: .top, spacing: 8) {
            Menu(self.item.characterTitle, items: self.characterItems).frame(width: 140, alignment: .leading)
                .help("Who says it")
            TextField("", text: $item.text, prompt: "Line").accessibilityLabel("Line").frame(maxWidth: .infinity)
            TextField("", text: $item.delivery, prompt: "how").accessibilityLabel("Delivery").foregroundColor(.secondaryLabel).frame(width: 130)
            Button(action: { self.store.request(.removeLine(self.item.scene, self.item.id.lastColonPart)) }) {
                Image(nsImage: MovieIcons.symbol("minus.circle")).renderingMode(.template).foregroundColor(.secondaryLabel)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Remove Line")
            .help("Remove this line")
        }
    }

    func characterItems() -> [UIElement] {
        let item = self.item
        return item.characterChoices.map { c in
            let id = c.id
            return MenuItem(c.title, checked: c.checked) { item.character = id }
        }
    }
}

/// Shot List: each scene broken into shots, each becoming one clip (a keyframe still, animated for its duration).
@Component
public final class MovieShotsPage: SingleChildElement {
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
                    Button(self.ws.writeShots.title) { self.store.request(.press("writeShots")) }
                        .buttonStyle(self.ws.writeShots.prominent ? .borderedProminent : .bordered)
                        .disabled(!self.ws.writeShots.enabled)
                        .help(self.ws.writeShots.help)
                        .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.writePlaced)
                    if self.ws.approveShots.shown {
                        Button(self.ws.approveShots.title) { self.store.request(.press("approveShots")) }
                            .buttonStyle(.borderedProminent)
                            .disabled(!self.ws.approveShots.enabled)
                            .help(self.ws.approveShots.help)
                            .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.approvePlaced)
                    }
                }
                .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, MovieMetrics.pageInset)
            .padding(.top, 18)
            .padding(.bottom, 14)
            Divider()
            VList(spacing: 0, items: self.slot) { _ in MoviePageScroll(store: self.store, content: MovieShotsFields(store: self.store)) }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    func writePlaced(_ frame: SIMD4<Float>) { self.store.place("movie-write-shots", frame) }
    func approvePlaced(_ frame: SIMD4<Float>) { self.store.place("movie-approve-shots", frame) }

    public override func onUnmount(_ context: UIContext) {
        self.store.place("movie-write-shots", nil)
        self.store.place("movie-approve-shots", nil)
    }
}

/// The Shot List page's column: an empty state, or each scene's shots in a grid of cards.
@Component
public final class MovieShotsFields: SingleChildElement {
    @Bindable let ws: MovieWorkspaceModel
    let store: MoviesStore
    @State var slot: [ModelsRowID] = [ModelsRowID("slot")]

    public init(store: MoviesStore) {
        self.ws = store.workspace
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 26) {
            if self.ws.shotsEmpty {
                VStack(spacing: 8) {
                    Image(nsImage: MovieIcons.symbol("rectangle.split.3x3", size: 26)).renderingMode(.template).foregroundColor(.tertiaryLabel)
                    Text("No shots yet").font(Theme.current.typography.headline)
                    Text("Write the shot list: the model breaks each scene into shots, one request per scene.")
                        .font(Theme.current.typography.callout)
                        .foregroundColor(.secondaryLabel)
                }
                .frame(maxWidth: .infinity, minHeight: 240)
            }
            VList(alignment: .leading, spacing: 0, items: self.slot) { _ in
                MovieRows(store: self.store, list: "groups", spacing: 26) { id in MovieShotsFields.group(self.store, id) }
            }
            .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    static func group(_ store: MoviesStore, _ id: String) -> UIElement {
        guard let item: MovieGroupItem = store.item(id) else { return EmptyElement() }
        return MovieShotGroup(store: store, item: item)
    }
}

/// A scene's shots: its heading, count and time, Rewrite Scene, what the checks still found, and the cards.
@Component
public final class MovieShotGroup: SingleChildElement {
    @Bindable let item: MovieGroupItem
    @Bindable let ws: MovieWorkspaceModel
    let store: MoviesStore
    @State var slot: [ModelsRowID] = [ModelsRowID("slot")]
    private var noteFrame: SIMD4<Float>?

    public init(store: MoviesStore, item: MovieGroupItem) {
        self.item = item
        self.ws = store.workspace
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Text(self.item.heading).font(Theme.current.typography.headline)
                Text(self.item.detail).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
                Spacer()
                Button("Rewrite Scene…") { self.store.request(.rewriteSceneShots(self.item.id.dropFirstColon)) }
                    .buttonStyle(.borderless)
                    .disabled(self.ws.busy)
                    .help("Breaks this scene down again (one request)")
            }
            if !self.item.note.isEmpty {
                HStack(alignment: .top, spacing: 6) {
                    Image(nsImage: MovieIcons.symbol("exclamationmark.triangle")).renderingMode(.template).foregroundColor(.warning)
                    Text(self.item.note).font(Theme.current.typography.footnote).foregroundColor(.warning)
                }
                .help("Still so after asking the model again: fix it here, or rewrite the scene")
                .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.notePlaced)
            }
            VList(alignment: .leading, spacing: 0, items: self.slot) { _ in
                MovieRows(store: self.store, list: self.item.id + ".rows", spacing: MovieMetrics.cardSpacing) { row in
                    CharacterCellRow(cells: CharacterCellRow.cells(of: row), spacing: MovieMetrics.cardSpacing) { id in
                        MovieShotGroup.card(self.store, id)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    func notePlaced(_ frame: SIMD4<Float>) {
        self.noteFrame = frame
        self.store.place("movie-shot-note", frame)
    }

    public override func onUnmount(_ context: UIContext) {
        if let noteFrame { self.store.unplace("movie-shot-note", noteFrame) }
        self.noteFrame = nil
    }

    static func card(_ store: MoviesStore, _ id: String) -> UIElement {
        guard let item: MovieShotItem = store.item("shot:" + id) else { return EmptyElement() }
        return MovieShotCard(store: store, item: item)
    }
}

/// A shot on the shot list: its number, framing, coverage and camera; Earlier, Later and Remove; its keyframe once
/// made; the keyframe and motion prompts, its lines, sound effects, length, how it starts, lip-sync and whether it
/// continues the shot before.
@Component
public final class MovieShotCard: SingleChildElement {
    @Bindable let item: MovieShotItem
    @Bindable let ws: MovieWorkspaceModel
    let store: MoviesStore
    @State var slot: [ModelsRowID] = [ModelsRowID("slot")]
    private var frame: SIMD4<Float>?

    public init(store: MoviesStore, item: MovieShotItem) {
        self.item = item
        self.ws = store.workspace
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("\(self.item.number)").font(Theme.current.typography.headline).foregroundColor(.accent)
                    .frame(minWidth: 22, minHeight: 22)
                    .background(.accent.withAlpha(0.15), in: .circle)
                TextField("", text: $item.framing, prompt: "framing").accessibilityLabel("Framing").font(Theme.current.typography.footnote).frame(width: 96)
                if !self.item.coverage.isEmpty {
                    Text(self.item.coverage).font(Theme.current.typography.footnote).foregroundColor(.tertiaryLabel)
                        .help("Its part in the scene's coverage")
                }
                TextField("", text: $item.camera, prompt: "camera").accessibilityLabel("Camera").font(Theme.current.typography.footnote).frame(maxWidth: .infinity)
                Button(action: { self.store.request(.moveShot(self.item.id, -1)) }) {
                    Image(icon: .chevronLeft).foregroundColor(.secondaryLabel).frame(width: 12, height: 12)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Earlier")
                .help("Earlier")
                Button(action: { self.store.request(.moveShot(self.item.id, 1)) }) {
                    Image(icon: .chevronRight).foregroundColor(.secondaryLabel).frame(width: 12, height: 12)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Later")
                .help("Later")
                Button(action: { self.store.request(.removeShot(self.item.id)) }) {
                    Image(nsImage: MovieIcons.symbol("trash")).renderingMode(.template).foregroundColor(.secondaryLabel)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Remove Shot")
                .help("Remove this shot")
            }
            ZStack {
                if self.item.hasImage {
                    Image(nsImage: self.item.image).resizable().scaledToFill()
                        .frame(maxWidth: .infinity)
                        .frame(height: self.ws.shotThumbHeight)
                } else {
                    VStack(spacing: 4) {
                        Image(nsImage: MovieIcons.symbol("photo", size: 18)).renderingMode(.template).foregroundColor(.tertiaryLabel)
                        Text(self.item.durationText).font(Theme.current.typography.footnote).foregroundColor(.tertiaryLabel)
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: self.ws.shotThumbHeight)
            .background(.fill)
            .clipShape(.rect(cornerRadius: Theme.current.radii.sm))
            VStack(alignment: .leading, spacing: 6) {
                Text("Keyframe").font(Theme.current.typography.subheadline).foregroundColor(.secondaryLabel)
                TextEditor(text: $item.keyframePrompt).lineWrapping(.soft).label("Keyframe").frame(height: 54).frame(maxWidth: .infinity)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("Motion").font(Theme.current.typography.subheadline).foregroundColor(.secondaryLabel)
                TextField("", text: $item.motionPrompt, prompt: "What moves").accessibilityLabel("Motion").font(Theme.current.typography.callout).frame(maxWidth: .infinity)
            }
            if self.item.hasDialogue {
                VList(alignment: .leading, spacing: 0, items: self.slot) { _ in
                    MovieRows(store: self.store, list: "shot:" + self.item.id + ".lines", spacing: 6) { id in MovieShotCard.line(self.store, id) }
                }
            }
            TextField("", text: $item.sfx, prompt: "Sound effects").accessibilityLabel("Sound effects")
                .font(Theme.current.typography.footnote)
                .foregroundColor(.secondaryLabel)
                .frame(maxWidth: .infinity)
            HStack(spacing: 12) {
                HStack(spacing: 4) {
                    Text("Length").font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
                    Slider("", value: $item.duration, in: 1 ... self.item.durationMax, step: 0.5).accessibilityLabel("Length").frame(width: 90)
                    Text(self.item.durationText).font(Theme.current.typography.footnote).frame(width: 38, alignment: .leading)
                }
                Spacer()
                Menu(self.item.transitionTitle, items: self.transitionItems).frame(width: 110, alignment: .leading)
                    .help("How this shot starts")
            }
            HStack(spacing: 16) {
                Toggle("Lip-sync", isOn: $item.talking)
                    .disabled(!self.item.hasDialogue)
                    .help(self.item.hasDialogue ? "The speaker is on screen: their lips move with the voice" : "No lines in this shot")
                Toggle("Continues previous", isOn: $item.continuesPrevious)
                    .help("Starts from the previous shot's last frame (same moment, no cut in time)")
            }
            .font(Theme.current.typography.footnote)
        }
        .padding(12)
        .frame(width: self.ws.cardWidth, alignment: .leading)
        .background(.card, in: .rect(cornerRadius: Theme.current.radii.lg))
        .border(.separator, width: 1, in: .rect(cornerRadius: Theme.current.radii.lg))
        .id("movie-shot:" + self.item.id)
        .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.placed)
    }

    /// `movie-shot-card` (each card; the last laid out wins) and `movie-shot:<id>`.
    func placed(_ frame: SIMD4<Float>) {
        self.frame = frame
        self.store.place("movie-shot-card", frame)
        self.store.place("movie-shot:" + self.item.id, frame)
    }

    public override func onUnmount(_ context: UIContext) {
        if let frame { self.store.unplace("movie-shot-card", frame) }
        self.store.place("movie-shot:" + self.item.id, nil)
        self.frame = nil
    }

    func transitionItems() -> [UIElement] {
        let item = self.item
        return item.transitionChoices.map { c in
            let id = c.id
            return MenuItem(c.title, checked: c.checked) { item.transition = id }
        }
    }

    static func line(_ store: MoviesStore, _ id: String) -> UIElement {
        guard let item: MovieShotLineItem = store.item(id) else { return EmptyElement() }
        return MovieShotLine(store: store, item: item)
    }
}

/// A line on a shot card: who says it and the words, how it's heard, and (first line) a J cut or (last line) an
/// L cut.
@Component
public final class MovieShotLine: SingleChildElement {
    @Bindable let item: MovieShotLineItem
    let store: MoviesStore
    private var frame: SIMD4<Float>?

    public init(store: MoviesStore, item: MovieShotLineItem) {
        self.item = item
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 3) {
            Text(self.item.speaker + "  ").font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
                + Text(self.item.text).font(Theme.current.typography.callout)
            HStack(spacing: 10) {
                Menu(self.item.modeTitle, items: self.modeItems)
                    .frame(width: 110, alignment: .leading)
                    .help("On screen: the speaker's lips follow it. Off screen or voice-over: heard over the picture")
                    .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.modePlaced)
                if self.item.first {
                    Text(self.item.leadText).font(Theme.current.typography.footnote).lineLimit(1)
                    Stepper("", value: $item.lead, in: 0 ... 3, step: 0.5)
                        .accessibilityLabel("J cut")
                        .help("A J cut: the line starts this long before the shot, over the end of the one before")
                }
                if self.item.last {
                    Toggle("L cut", isOn: $item.carry)
                        .help("An L cut: the line runs on over the next shot in the scene (its listener's reaction)")
                }
            }
        }
    }

    /// `movie-line-mode` (each line's; the last laid out wins).
    func modePlaced(_ frame: SIMD4<Float>) {
        self.frame = frame
        self.store.place("movie-line-mode", frame)
    }

    public override func onUnmount(_ context: UIContext) {
        if let frame { self.store.unplace("movie-line-mode", frame) }
        self.frame = nil
    }

    func modeItems() -> [UIElement] {
        let item = self.item
        return item.modeChoices.map { c in
            let id = c.id
            return MenuItem(c.title, checked: c.checked) { item.mode = id }
        }
    }
}

extension String {
    /// What follows the first ":" ("scene:s3" → "s3"); the whole string when there is none.
    var dropFirstColon: String {
        guard let i = self.firstIndex(of: ":") else { return self }
        return String(self[self.index(after: i)...])
    }

    /// What follows the last ":" ("line:s3:<id>" → "<id>").
    var lastColonPart: String {
        guard let i = self.lastIndex(of: ":") else { return self }
        return String(self[self.index(after: i)...])
    }
}
