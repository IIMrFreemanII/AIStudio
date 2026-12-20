import AppKit
import Foundation
import MetalGraphicsLib
import MGSurfaces
import ReactiveUI

// The picture stages' pages: Cast (& Places) and Keyframes, and the strip of picture takes every picture stage uses.
// Each page is its title and buttons over its scrolling column (`MoviePageScroll`); what the fields write goes back
// to the bridge, the buttons ask main.

/// Cast: each character's reference sheet (a few takes, one chosen), and an empty plate of each place: the pictures
/// every keyframe of them is made from.
@Component
public final class MovieCastPage: SingleChildElement {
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
                    Button(self.ws.makeSheets.title) { self.store.request(.press("makeSheets")) }
                        .buttonStyle(self.ws.makeSheets.prominent ? .borderedProminent : .bordered)
                        .disabled(!self.ws.makeSheets.enabled)
                        .help(self.ws.makeSheets.help)
                        .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.makePlaced)
                    Picker("Pictures", selection: $ws.fastPictures) {
                        Text("Fast").tag(true)
                        Text("Quality").tag(false)
                    }
                    .pickerStyle(.segmented)
                    .disabled(self.ws.busy)
                    .help(MovieArtText.fastHelp)
                    .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.fastPlaced)
                    Button("Edit Template") { self.store.request(.editTemplate("sheet")) }
                        .buttonStyle(.borderless)
                        .help("Opens the graph sheets are made with as a workflow; this movie uses your edited copy")
                    Button(self.ws.approveCast.title) { self.store.request(.press("approveCast")) }
                        .buttonStyle(.borderedProminent)
                        .disabled(!self.ws.approveCast.enabled)
                        .help(self.ws.approveCast.help)
                        .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.approvePlaced)
                }
                .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, MovieMetrics.pageInset)
            .padding(.top, 18)
            .padding(.bottom, 14)
            Divider()
            VList(spacing: 0, items: self.slot) { _ in MoviePageScroll(store: self.store, content: MovieCastContent(store: self.store)) }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    func makePlaced(_ frame: SIMD4<Float>) { self.store.place("movie-make-sheets", frame) }
    func fastPlaced(_ frame: SIMD4<Float>) { self.store.place("movie-fast-pictures", frame) }
    func approvePlaced(_ frame: SIMD4<Float>) { self.store.place("movie-approve-cast", frame) }

    public override func onUnmount(_ context: UIContext) {
        for name in ["movie-make-sheets", "movie-fast-pictures", "movie-approve-cast"] { self.store.place(name, nil) }
    }
}

/// The Cast page's column: a card per character seen on screen, then the places.
@Component
public final class MovieCastContent: SingleChildElement {
    @Bindable let ws: MovieWorkspaceModel
    let store: MoviesStore
    @State var slot: [ModelsRowID] = [ModelsRowID("slot")]

    public init(store: MoviesStore) {
        self.ws = store.workspace
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 16) {
            if self.ws.castEmpty {
                VStack(spacing: 8) {
                    Image(nsImage: MovieIcons.symbol("person.2", size: 22)).renderingMode(.template).foregroundColor(.tertiaryLabel)
                    Text("No characters").font(Theme.current.typography.headline)
                    Text("The script has no cast. Add characters on the Script page.")
                        .font(Theme.current.typography.callout)
                        .foregroundColor(.secondaryLabel)
                }
                .frame(maxWidth: .infinity, minHeight: 240)
            }
            VList(alignment: .leading, spacing: 0, items: self.slot) { _ in
                MovieRows(store: self.store, list: "cast", spacing: 16) { id in MovieCastContent.cast(self.store, id) }
            }
            if self.ws.hasPlaces {
                Text("PLACES").font(Theme.current.typography.footnote).foregroundColor(.tertiaryLabel).padding(.top, 6)
                VList(alignment: .leading, spacing: 0, items: self.slot) { _ in
                    MovieRows(store: self.store, list: "places", spacing: 16) { id in MovieCastContent.place(self.store, id) }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    static func cast(_ store: MoviesStore, _ id: String) -> UIElement {
        guard let item: MovieCharacterItem = store.item(id) else { return EmptyElement() }
        return MovieCastCard(store: store, item: item)
    }

    static func place(_ store: MoviesStore, _ id: String) -> UIElement {
        guard let item: MoviePlaceItem = store.item(id) else { return EmptyElement() }
        return MoviePlaceCard(store: store, item: item)
    }
}

/// A character's sheet card: their look, and their sheets (one chosen).
@Component
public final class MovieCastCard: SingleChildElement {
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
                Text(self.item.detail).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
                Spacer()
                Button(self.item.makeTitle) { self.store.request(.makeSheet(self.item.id)) }
                    .buttonStyle(.bordered)
                    .disabled(self.ws.busy)
                    .help("One more reference sheet for \(self.item.name) (you see the cost first)")
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text("Look").font(Theme.current.typography.subheadline).foregroundColor(.secondaryLabel)
                    Text("edit, then make another take").font(Theme.current.typography.footnote).foregroundColor(.tertiaryLabel)
                }
                TextEditor(text: $item.look).lineWrapping(.soft).label("Look").frame(height: 54).frame(maxWidth: .infinity)
            }
            if self.item.hasTakes {
                VList(alignment: .leading, spacing: 0, items: self.slot) { _ in
                    MovieTakeStrip(store: self.store, list: "char:" + self.item.id + ".takes", height: 150)
                }
            } else {
                HStack(spacing: 6) {
                    Image(nsImage: MovieIcons.symbol("person.crop.rectangle")).renderingMode(.template).foregroundColor(.tertiaryLabel)
                    Text("No sheet yet").font(Theme.current.typography.footnote).foregroundColor(.tertiaryLabel)
                }
                .frame(maxWidth: .infinity, minHeight: 120, maxHeight: 120)
                .background(.fill, in: .rect(cornerRadius: Theme.current.radii.sm))
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.card, in: .rect(cornerRadius: Theme.current.radii.lg))
        .border(.separator, width: 1, in: .rect(cornerRadius: Theme.current.radii.lg))
        .id("movie-cast:" + self.item.id)
        .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.placed)
    }

    func placed(_ frame: SIMD4<Float>) {
        self.frame = frame
        self.store.place("movie-cast:" + self.item.id, frame)
        self.store.place("movie-cast-card", frame)
    }

    public override func onUnmount(_ context: UIContext) {
        self.store.place("movie-cast:" + self.item.id, nil)
        self.store.unplace("movie-cast-card", self.frame)
    }
}

/// A place's plate card: its look, and its plates (the place itself, empty), one chosen.
@Component
public final class MoviePlaceCard: SingleChildElement {
    @Bindable let item: MoviePlaceItem
    @Bindable let ws: MovieWorkspaceModel
    let store: MoviesStore
    @State var slot: [ModelsRowID] = [ModelsRowID("slot")]
    private var frame: SIMD4<Float> = .zero

    public init(store: MoviesStore, item: MoviePlaceItem) {
        self.item = item
        self.ws = store.workspace
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Text(self.item.name).font(Theme.current.typography.headline)
                Text(self.item.detail).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
                Spacer()
                Button(self.item.makeTitle) { self.store.request(.makePlate(self.item.id)) }
                    .buttonStyle(.bordered)
                    .disabled(self.ws.busy)
                    .help("An empty picture of \(self.item.name) every keyframe there is made from (you see the cost first)")
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text("Look").font(Theme.current.typography.subheadline).foregroundColor(.secondaryLabel)
                    Text("edit, then make another take").font(Theme.current.typography.footnote).foregroundColor(.tertiaryLabel)
                }
                TextEditor(text: $item.look).lineWrapping(.soft).label("Place look").frame(height: 54).frame(maxWidth: .infinity)
            }
            if self.item.hasTakes {
                VList(alignment: .leading, spacing: 0, items: self.slot) { _ in
                    MovieTakeStrip(store: self.store, list: "place:" + self.item.id + ".takes", height: 120)
                }
            } else {
                HStack(spacing: 6) {
                    Image(nsImage: MovieIcons.symbol("photo")).renderingMode(.template).foregroundColor(.tertiaryLabel)
                    Text("No plate yet").font(Theme.current.typography.footnote).foregroundColor(.tertiaryLabel)
                }
                .frame(maxWidth: .infinity, minHeight: 120, maxHeight: 120)
                .background(.fill, in: .rect(cornerRadius: Theme.current.radii.sm))
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.card, in: .rect(cornerRadius: Theme.current.radii.lg))
        .border(.separator, width: 1, in: .rect(cornerRadius: Theme.current.radii.lg))
        .id("movie-place:" + self.item.id)
        .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.placed)
    }

    func placed(_ frame: SIMD4<Float>) {
        self.frame = frame
        self.store.place("movie-place:" + self.item.id, frame)
        self.store.place("movie-place-card", frame)
    }

    public override func onUnmount(_ context: UIContext) {
        self.store.place("movie-place:" + self.item.id, nil)
        self.store.unplace("movie-place-card", self.frame)
    }
}

// MARK: Keyframes

/// Keyframes: the first frame of every shot, made from the cast's sheets; a few takes each, one chosen.
@Component
public final class MovieKeyframesPage: SingleChildElement {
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
                    Button(self.ws.makeKeyframes.title) { self.store.request(.press("makeKeyframes")) }
                        .buttonStyle(self.ws.makeKeyframes.prominent ? .borderedProminent : .bordered)
                        .disabled(!self.ws.makeKeyframes.enabled)
                        .help(self.ws.makeKeyframes.help)
                        .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.makePlaced)
                    Picker("Pictures", selection: $ws.fastPictures) {
                        Text("Fast").tag(true)
                        Text("Quality").tag(false)
                    }
                    .pickerStyle(.segmented)
                    .disabled(self.ws.busy)
                    .help(MovieArtText.fastHelp)
                    .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.fastPlaced)
                    Button("Edit Template") { self.store.request(.editTemplate("keyframe")) }
                        .buttonStyle(.borderless)
                        .help("Opens the graph keyframes with characters are made with as a workflow; this movie uses your edited copy")
                    Button(self.ws.approveKeyframes.title) { self.store.request(.press("approveKeyframes")) }
                        .buttonStyle(.borderedProminent)
                        .disabled(!self.ws.approveKeyframes.enabled)
                        .help(self.ws.approveKeyframes.help)
                        .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.approvePlaced)
                }
                .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, MovieMetrics.pageInset)
            .padding(.top, 18)
            .padding(.bottom, 14)
            Divider()
            VList(spacing: 0, items: self.slot) { _ in
                MoviePageScroll(store: self.store, content: MovieRows(store: self.store, list: "groups", spacing: 26) { id in
                    MovieKeyframesPage.group(self.store, id)
                })
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    func makePlaced(_ frame: SIMD4<Float>) { self.store.place("movie-make-keyframes", frame) }
    func fastPlaced(_ frame: SIMD4<Float>) { self.store.place("movie-fast-pictures", frame) }
    func approvePlaced(_ frame: SIMD4<Float>) { self.store.place("movie-approve-keyframes", frame) }

    public override func onUnmount(_ context: UIContext) {
        for name in ["movie-make-keyframes", "movie-fast-pictures", "movie-approve-keyframes"] { self.store.place(name, nil) }
    }

    static func group(_ store: MoviesStore, _ id: String) -> UIElement {
        guard let item: MovieGroupItem = store.item(id) else { return EmptyElement() }
        return MovieKeyframeGroup(store: store, item: item)
    }
}

/// A scene's keyframes: its heading over a grid of cards.
@Component
public final class MovieKeyframeGroup: SingleChildElement {
    @Bindable let item: MovieGroupItem
    let store: MoviesStore
    @State var slot: [ModelsRowID] = [ModelsRowID("slot")]

    public init(store: MoviesStore, item: MovieGroupItem) {
        self.item = item
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 10) {
            Text(self.item.heading).font(Theme.current.typography.headline)
            VList(alignment: .leading, spacing: 0, items: self.slot) { _ in
                MovieRows(store: self.store, list: self.item.id + ".rows", spacing: MovieMetrics.cardSpacing) { row in
                    CharacterCellRow(cells: CharacterCellRow.cells(of: row), spacing: MovieMetrics.cardSpacing) { id in
                        MovieKeyframeGroup.card(self.store, id)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    static func card(_ store: MoviesStore, _ id: String) -> UIElement {
        guard let item: MovieShotItem = store.item(id) else { return EmptyElement() }
        return MovieKeyframeCard(store: store, item: item)
    }
}

/// A shot's keyframe card: its number, framing and length, the chosen keyframe (double-click opens the viewer), its
/// other takes, its prompt, and what it is made from.
@Component
public final class MovieKeyframeCard: SingleChildElement {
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
                Text(self.item.info).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel).lineLimit(1)
                Spacer(minLength: 2)
                Button(action: { self.store.request(.retakeKeyframe(self.item.id)) }) {
                    Image(nsImage: MovieIcons.symbol("arrow.clockwise")).renderingMode(.template)
                }
                .buttonStyle(.borderless)
                .disabled(self.ws.busy)
                .accessibilityLabel("Retake Keyframe")
                .help(self.item.retakeHelp)
            }
            if self.item.hasImage {
                ZStack(alignment: .topTrailing) {
                    Image(nsImage: self.item.image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: self.ws.cardWidth - 24, height: (self.ws.cardWidth - 24) / self.ws.keyframeAspect)
                        .background(.fill)
                        .clipShape(.rect(cornerRadius: Theme.current.radii.sm))
                        .onTapGesture(count: 2) { self.view() }
                    Button(action: { self.view() }) {
                        Image(nsImage: MovieIcons.symbol("arrow.up.left.and.arrow.down.right", size: 10, weight: .semibold)).renderingMode(.template)
                            .foregroundColor(.label)
                            .frame(width: 22, height: 22)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Open in Viewer")
                    .help("Open in the viewer")
                    .glass(.tooltip, in: .circle)
                    .padding(6)
                }
            } else {
                ZStack {
                    Image(nsImage: MovieIcons.symbol("photo", size: 18)).renderingMode(.template).foregroundColor(.tertiaryLabel)
                }
                .frame(width: self.ws.cardWidth - 24, height: (self.ws.cardWidth - 24) / self.ws.keyframeAspect)
                .background(.fill, in: .rect(cornerRadius: Theme.current.radii.sm))
            }
            if self.item.keyframeTakes {
                VList(alignment: .leading, spacing: 0, items: self.slot) { _ in
                    MovieTakeStrip(store: self.store, list: "keyframe:" + self.item.id + ".takes", height: 54)
                }
            }
            TextEditor(text: $item.keyframePrompt).lineWrapping(.soft).label("Keyframe prompt").frame(height: 66).frame(maxWidth: .infinity)
            HStack(spacing: 6) {
                Image(nsImage: MovieIcons.symbol(self.item.hasRefs ? "person.crop.rectangle.stack" : "text.below.photo")).renderingMode(.template)
                    .foregroundColor(.tertiaryLabel)
                Text(self.item.refs).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
            }
            .help(self.item.refsHelp)
        }
        .padding(12)
        .frame(width: self.ws.cardWidth, alignment: .leading)
        .background(.card, in: .rect(cornerRadius: Theme.current.radii.lg))
        .border(.separator, width: 1, in: .rect(cornerRadius: Theme.current.radii.lg))
        .id("movie-keyframe:" + self.item.id)
        .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.placed)
    }

    func view() { self.store.request(.viewKeyframes(self.item.id)) }

    func placed(_ frame: SIMD4<Float>) {
        self.frame = frame
        self.store.place("movie-keyframe:" + self.item.id, frame)
        self.store.place("movie-keyframe-card", frame)
    }

    public override func onUnmount(_ context: UIContext) {
        self.store.place("movie-keyframe:" + self.item.id, nil)
        self.store.unplace("movie-keyframe-card", self.frame)
    }
}

// MARK: Takes

/// A row of picture takes (sheets, plates, keyframes, clips): click one to choose it; double-click opens it in the
/// viewer; its menu chooses, opens, reveals or moves it to the Trash. The store list `list` holds its takes
/// (`MovieTakeItem`s).
@Component
public final class MovieTakeStrip: SingleChildElement {
    let store: MoviesStore
    let list: String
    let height: Float
    @State var slot: [ModelsRowID] = [ModelsRowID("slot")]

    public init(store: MoviesStore, list: String, height: Float) {
        self.store = store
        self.list = list
        self.height = height
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        ScrollView(.horizontal, showsIndicators: false) {
            VList(alignment: .leading, spacing: 0, items: self.slot) { _ in
                MovieRowsAcross(store: self.store, list: self.list, spacing: 8) { id in MovieTakeStrip.cell(self.store, id, self.height) }
            }
            .padding(2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    static func cell(_ store: MoviesStore, _ id: String, _ height: Float) -> UIElement {
        guard let item: MovieTakeItem = store.item(id) else { return EmptyElement() }
        return MovieTakeCell(store: store, item: item, height: height)
    }
}

/// One picture take: the chosen one ringed in the accent with a check.
@Component
public final class MovieTakeCell: SingleChildElement {
    @Bindable let item: MovieTakeItem
    @Bindable let ws: MovieWorkspaceModel
    let store: MoviesStore
    let height: Float

    public init(store: MoviesStore, item: MovieTakeItem, height: Float) {
        self.item = item
        self.ws = store.workspace
        self.store = store
        self.height = height
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        ZStack(alignment: .topTrailing) {
            Image(nsImage: self.item.image)
                .resizable()
                .scaledToFill()
                .frame(width: MovieTakeCell.width(self.item.image, self.height), height: self.height)
                .background(.fill)
                .clipShape(.rect(cornerRadius: Theme.current.radii.sm))
                .border(self.item.selected ? .accent : .separator, width: self.item.selected ? 2.5 : 1, in: .rect(cornerRadius: Theme.current.radii.sm))
            if self.item.selected {
                Image(nsImage: MovieIcons.symbol("checkmark.circle.fill", size: 12)).renderingMode(.template)
                    .foregroundColor(.accent)
                    .padding(4)
            }
        }
        .opacity(self.ws.busy ? 0.6 : 1)
        .onTapGesture(count: 2) { self.open() }
        .onTapGesture { self.select() }
        .help(self.item.help)
        .contextMenu(self.menuEntries)
    }

    /// As wide as the picture's shape at `height` (16:9 until it has loaded).
    static func width(_ image: NSImage, _ height: Float) -> Float {
        let s = image.size
        guard s.width > 0, s.height > 0 else { return height * 16 / 9 }
        return height * Float(s.width / s.height)
    }

    func select() {
        guard !self.ws.busy else { return }
        self.store.request(.selectTake(self.item.owner, self.item.id))
    }

    func open() {
        guard self.item.opens else { return }
        self.store.request(.openTake(self.item.owner, self.item.id))
    }

    func menuEntries() -> [UIElement] {
        let store = self.store, owner = self.item.owner, id = self.item.id
        var out: [UIElement] = [MenuItem("Choose", disabled: self.ws.busy) { store.request(.selectTake(owner, id)) }]
        if self.item.opens { out.append(MenuItem("Open in Viewer") { store.request(.openTake(owner, id)) }) }
        out.append(MenuItem("Reveal in Finder") { store.request(.revealTake(owner, id)) })
        out.append(MenuSeparator())
        out.append(MenuItem("Move to Trash", role: .destructive) { store.request(.deleteTake(owner, id)) })
        return out
    }
}

/// The picture stages' shared words.
enum MovieArtText {
    static let fastHelp = "Fast: Qwen's Lightning mode for sheets, plates and keyframes: 8 steps without guidance, about 6× cheaper "
        + "(10× for keyframes with the cast), but the negative prompt is ignored, so text or extra people "
        + "can slip in. Quality: the full models (50 and 40 steps with guidance)"
}
