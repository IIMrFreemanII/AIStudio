import AppKit
import Foundation
import MetalGraphicsLib
import MGSurfaces
import ReactiveUI

// The video stages' pages: Shots (every shot animated into a clip) and Edit (the clips cut together on a timeline,
// played, exported). Each page is its title and buttons over its scrolling column (`MoviePageScroll`); what the fields
// write goes back to the bridge, the buttons ask main. Native views (the clips' players, the edit's preview) are left
// out while the viewer covers the window: AppKit draws them over the tree.

/// Shots: every shot animated from its keyframe (a continuing shot from the clip before's last frame); a few takes
/// each, one chosen.
@Component
public final class MovieClipsPage: SingleChildElement {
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
                    Button(self.ws.makeClips.title) { self.store.request(.press("makeClips")) }
                        .buttonStyle(self.ws.makeClips.prominent ? .borderedProminent : .bordered)
                        .disabled(!self.ws.makeClips.enabled)
                        .help(self.ws.makeClips.help)
                        .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.makePlaced)
                    Button(self.ws.approveClips.title) { self.store.request(.press("approveClips")) }
                        .buttonStyle(.borderedProminent)
                        .disabled(!self.ws.approveClips.enabled)
                        .help(self.ws.approveClips.help)
                        .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.approvePlaced)
                }
                .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, MovieMetrics.pageInset)
            .padding(.top, 18)
            .padding(.bottom, 10)
            // How the clips are made: the engine, its mode, lip-sync, the final render and the template.
            HStack(spacing: 10) {
                Menu(self.ws.videoEngineTitle, items: self.engineItems)
                    .help("Wan 2.2: silent clips; the lines, effects and lip-sync come from the other stages. MiniMax H3: each clip with its own sound (its lines in the characters' voices, effects, ambience), on a B200; its licence excludes the US, EU, UK and Korea without MiniMax's own licence.")
                    .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.enginePlaced)
                if self.ws.videoEngine == "minimax-h3" {
                    Picker("Clips", selection: $ws.clipSpeed) {
                        Text("Fastest").tag("fastest")
                        Text("Fast").tag("fast")
                        Text("Quality").tag("quality")
                    }
                    .pickerStyle(.segmented)
                    .disabled(self.ws.busy)
                    .help(self.ws.clipSpeedHelp)
                    .frame(width: 300)
                    .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.modePlaced)
                } else {
                    Picker("Clips", selection: $ws.clipSpeed) {
                        Text("Fast").tag("fast")
                        Text("Quality").tag("quality")
                    }
                    .pickerStyle(.segmented)
                    .disabled(self.ws.busy)
                    .help(self.ws.clipSpeedHelp)
                    .frame(width: 220)
                    .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.modePlaced)
                }
                if self.ws.lipSyncShown {
                    ToggleChip("Lip-sync", isOn: $ws.lipSync)
                        .help("Talking shots with spoken lines are animated from their voices, lips in sync (slower and dearer); off: like every other shot")
                        .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.lipPlaced)
                    if self.ws.lipSync {
                        Menu(self.ws.lipSyncEngineTitle, items: self.lipSyncItems)
                            .help("Wan 2.2 S2V: from the keyframe, 40 steps. LongCat Avatar: from the keyframe, 8 steps, one or two speakers")
                            .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.lipEnginePlaced)
                    }
                }
                Spacer()
                Button(self.ws.finalRender.title) { self.store.request(.press("finalRender")) }
                    .buttonStyle(.bordered)
                    .disabled(!self.ws.finalRender.enabled)
                    .help(self.ws.finalRender.help)
                    .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.finalPlaced)
                Button("Edit Template") { self.store.request(.editTemplate("clip")) }
                    .buttonStyle(.borderless)
                    .help("Opens the graph clips are made with as a workflow (right-click: the talking shots'); this movie uses your edited copy")
                    .contextMenu(self.templateItems)
            }
            .padding(.horizontal, MovieMetrics.pageInset)
            .padding(.bottom, 12)
            .frame(maxWidth: .infinity)
            Divider()
            VList(spacing: 0, items: self.slot) { _ in MoviePageScroll(store: self.store, content: MovieClipsContent(store: self.store)) }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    static let anchors = ["movie-make-clips", "movie-video-engine", "movie-clip-mode", "movie-final-render", "movie-lip-sync",
                          "movie-lip-sync-engine", "movie-approve-clips"]

    func makePlaced(_ frame: SIMD4<Float>) { self.store.place("movie-make-clips", frame) }
    func enginePlaced(_ frame: SIMD4<Float>) { self.store.place("movie-video-engine", frame) }
    func modePlaced(_ frame: SIMD4<Float>) { self.store.place("movie-clip-mode", frame) }
    func finalPlaced(_ frame: SIMD4<Float>) { self.store.place("movie-final-render", frame) }
    func lipPlaced(_ frame: SIMD4<Float>) { self.store.place("movie-lip-sync", frame) }
    func lipEnginePlaced(_ frame: SIMD4<Float>) { self.store.place("movie-lip-sync-engine", frame) }
    func approvePlaced(_ frame: SIMD4<Float>) { self.store.place("movie-approve-clips", frame) }

    public override func onUnmount(_ context: UIContext) {
        for name in Self.anchors { self.store.place(name, nil) }
    }

    func engineItems() -> [UIElement] {
        let ws = self.ws
        return ws.videoEngineChoices.map { c in
            let id = c.id
            return MenuItem(c.title, checked: c.checked, disabled: ws.busy) { ws.videoEngine = id }
        }
    }

    func lipSyncItems() -> [UIElement] {
        let ws = self.ws
        return ws.lipSyncEngineChoices.map { c in
            let id = c.id
            return MenuItem(c.title, checked: c.checked, disabled: ws.busy) { ws.lipSyncEngine = id }
        }
    }

    func templateItems() -> [UIElement] {
        let store = self.store
        return [MenuItem("Edit Talking-Shot Template") { store.request(.editTemplate("talking")) }]
    }
}

/// The Shots page's column: each scene's clips in a grid.
@Component
public final class MovieClipsContent: SingleChildElement {
    let store: MoviesStore
    @State var slot: [ModelsRowID] = [ModelsRowID("slot")]

    public init(store: MoviesStore) {
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 26) {
            VList(alignment: .leading, spacing: 0, items: self.slot) { _ in
                MovieRows(store: self.store, list: "groups", spacing: 26) { id in MovieClipsContent.group(self.store, id) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    static func group(_ store: MoviesStore, _ id: String) -> UIElement {
        guard let item: MovieGroupItem = store.item(id) else { return EmptyElement() }
        return MovieClipGroup(store: store, item: item)
    }
}

/// A scene's clips: its heading over a grid of cards.
@Component
public final class MovieClipGroup: SingleChildElement {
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
                        MovieClipGroup.card(self.store, id)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    static func card(_ store: MoviesStore, _ id: String) -> UIElement {
        guard let item: MovieShotItem = store.item(id) else { return EmptyElement() }
        return MovieClipCard(store: store, item: item)
    }
}

/// A shot's clip card: its number, framing and length, the mode it was made in, the chosen clip (a poster with a
/// play button; it plays inline once clicked), its other takes, its motion prompt, and how it starts.
@Component
public final class MovieClipCard: SingleChildElement {
    @Bindable let item: MovieShotItem
    @Bindable let ws: MovieWorkspaceModel
    @Bindable let viewer: ViewerModel
    let store: MoviesStore
    @State var slot: [ModelsRowID] = [ModelsRowID("slot")]
    private var frame: SIMD4<Float> = .zero

    public init(store: MoviesStore, item: MovieShotItem) {
        self.item = item
        self.ws = store.workspace
        self.viewer = ResultsStore.shared.viewer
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
                if !self.item.mode.isEmpty {
                    Text(self.item.mode)
                        .font(Theme.current.typography.footnote)
                        .foregroundColor(self.item.mode == "Quality" ? .accent : .secondaryLabel)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(self.item.mode == "Quality" ? .accent.withAlpha(0.15) : .fill, in: .capsule)
                        .help(self.item.modeHelp)
                }
                Spacer(minLength: 2)
                if self.item.qualityShown {
                    Button("Quality") { self.store.request(.qualityClip(self.item.id)) }
                        .buttonStyle(.borderless)
                        .disabled(self.ws.busy)
                        .help("Make this clip again in Quality with the same seed (you see the cost first); the new take becomes the chosen one")
                }
                Button(action: { self.store.request(.retakeClip(self.item.id)) }) {
                    Image(nsImage: MovieIcons.symbol("arrow.clockwise")).renderingMode(.template)
                }
                .buttonStyle(.borderless)
                .disabled(self.ws.busy)
                .accessibilityLabel("Retake Clip")
                .help(self.item.retakeHelp)
            }
            if self.item.playing && !self.item.clip.isEmpty && !self.viewer.shown {
                VList(spacing: 0, items: self.slot) { _ in
                    MediaPlayer("Shot \(self.item.number) clip", url: URL(fileURLWithPath: self.item.clip), kind: .video, autoplay: true)
                }
                .frame(width: self.ws.cardWidth - 24, height: self.ws.clipHeight)
                .clipShape(.rect(cornerRadius: Theme.current.radii.sm))
            } else {
                ZStack(alignment: .topTrailing) {
                    ZStack {
                        if self.item.hasPoster {
                            Image(nsImage: self.item.poster)
                                .resizable()
                                .scaledToFill()
                                .frame(width: self.ws.cardWidth - 24, height: self.ws.clipHeight)
                        } else {
                            Image(nsImage: MovieIcons.symbol("film", size: 18)).renderingMode(.template).foregroundColor(.tertiaryLabel)
                        }
                        if !self.item.clip.isEmpty {
                            Button(action: { self.play() }) {
                                Image(nsImage: MovieIcons.symbol("play.circle.fill", size: 30)).renderingMode(.template)
                                    .foregroundColor(.accentForeground)
                                    .frame(width: 44, height: 44)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Play Clip")
                            .help("Play this clip")
                        }
                        if self.item.clip.isEmpty {
                            VStack(spacing: 0) {
                                Spacer()
                                HStack(spacing: 0) {
                                    Text("No clip yet")
                                        .font(Theme.current.typography.footnote)
                                        .foregroundColor(.accentForeground)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 4)
                                        .background(.scrim, in: .capsule)
                                    Spacer()
                                }
                            }
                            .padding(8)
                        }
                    }
                    .frame(width: self.ws.cardWidth - 24, height: self.ws.clipHeight)
                    .background(.fill)
                    .clipShape(.rect(cornerRadius: Theme.current.radii.sm))
                    if !self.item.clip.isEmpty {
                        Button(action: { self.store.request(.viewClips(self.item.id)) }) {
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
                }
            }
            if self.item.clipTakes {
                VList(alignment: .leading, spacing: 0, items: self.slot) { _ in
                    MovieTakeStrip(store: self.store, list: "clip:" + self.item.id + ".takes", height: 54)
                }
            }
            TextEditor(text: $item.motionPrompt).lineWrapping(.soft).label("Motion prompt").frame(height: 54).frame(maxWidth: .infinity)
            HStack(spacing: 6) {
                Image(nsImage: MovieIcons.symbol(self.item.fromClip ? "film.stack" : "photo")).renderingMode(.template)
                    .foregroundColor(.tertiaryLabel)
                Text(self.item.starts).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
                if !self.item.lipSync.isEmpty {
                    Text(self.item.lipSync).font(Theme.current.typography.footnote).foregroundColor(.tertiaryLabel)
                        .help(self.item.lipSyncHelp)
                }
            }
            .help(self.item.startsHelp)
        }
        .padding(12)
        .frame(width: self.ws.cardWidth, alignment: .leading)
        .background(.card, in: .rect(cornerRadius: Theme.current.radii.lg))
        .border(.separator, width: 1, in: .rect(cornerRadius: Theme.current.radii.lg))
        .id("movie-clip:" + self.item.id)
        .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.placed)
    }

    /// Plays inline: the poster gives way to the player.
    func play() { self.store.request(.playClip(self.item.id)) }

    func placed(_ frame: SIMD4<Float>) {
        self.frame = frame
        self.store.place("movie-clip:" + self.item.id, frame)
        self.store.place("movie-clip-card", frame)
    }

    public override func onUnmount(_ context: UIContext) {
        self.store.place("movie-clip:" + self.item.id, nil)
        self.store.unplace("movie-clip-card", self.frame)
    }
}

/// Edit: the clips cut together on a timeline (reorder, trim, transitions), played live, and exported as an MP4.
@Component
public final class MovieEditPage: SingleChildElement {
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
                    Picker("Codec", selection: $ws.codec) {
                        Text("H.264").tag("h264")
                        Text("HEVC").tag("hevc")
                    }
                    .pickerStyle(.segmented)
                    .help("H.264 plays everywhere; HEVC is smaller")
                    if self.ws.exportSequenceShown {
                        Menu("Export Sequence", items: self.sequenceItems)
                            .help("Writes one sequence as its own MP4, to review it before the rest is done")
                            .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.sequencePlaced)
                    }
                    Menu("4K", items: self.fourKItems)
                        .help("Upscales each chosen clip to 4K on the GPU server (paid; copies are kept for the next time), then writes the film as an HEVC MP4")
                        .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.fourKPlaced)
                    Button(self.ws.export.title) { self.store.request(.export) }
                        .buttonStyle(.borderedProminent)
                        .disabled(!self.ws.export.enabled)
                        .help(self.ws.export.help)
                        .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.exportPlaced)
                    if !self.ws.lastExport.isEmpty {
                        Button(action: { self.store.request(.revealExport) }) {
                            Image(icon: .folder).frame(width: 16, height: 16)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Show Export")
                        .help("Show \(self.ws.lastExport) in Finder")
                    }
                    Button(self.ws.approveEdit.title) { self.store.request(.press("approveEdit")) }
                        .buttonStyle(.bordered)
                        .disabled(!self.ws.approveEdit.enabled)
                        .help(self.ws.approveEdit.help)
                }
                .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, MovieMetrics.pageInset)
            .padding(.top, 18)
            .padding(.bottom, 14)
            Divider()
            VList(spacing: 0, items: self.slot) { _ in MoviePageScroll(store: self.store, content: MovieEditContent(store: self.store)) }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    func sequencePlaced(_ frame: SIMD4<Float>) { self.store.place("movie-export-sequence", frame) }
    func fourKPlaced(_ frame: SIMD4<Float>) { self.store.place("movie-export-4k", frame) }
    func exportPlaced(_ frame: SIMD4<Float>) { self.store.place("movie-export", frame) }

    public override func onUnmount(_ context: UIContext) {
        for name in ["movie-export-sequence", "movie-export-4k", "movie-export"] { self.store.place(name, nil) }
    }

    /// One sequence on its own.
    func sequenceItems() -> [UIElement] {
        let store = self.store
        var out: [UIElement] = [MenuSectionHeader("One sequence on its own")]
        for c in self.ws.exportSequences {
            let id = c.id
            out.append(MenuItem(c.title, disabled: !c.enabled) { store.request(.exportSequence(id)) })
        }
        return out
    }

    func fourKItems() -> [UIElement] {
        let store = self.store, off = !self.ws.export4K
        return [
            MenuSectionHeader("The film at 4K from SeedVR2 copies of the clips (a cost sheet first)"),
            MenuItem("Export in 4K (Quality)…", disabled: off) { store.request(.export4K(false)) },
            MenuItem("Export in 4K (Fast)…", disabled: off) { store.request(.export4K(true)) },
        ]
    }
}

/// The Edit page's column: the preview, the transport and the export's subtitle options, the timeline, and the
/// selected clip's inspector.
@Component
public final class MovieEditContent: SingleChildElement {
    @Bindable let ws: MovieWorkspaceModel
    @Bindable let viewer: ViewerModel
    let store: MoviesStore
    @State var slot: [ModelsRowID] = [ModelsRowID("slot")]

    public init(store: MoviesStore) {
        self.ws = store.workspace
        self.viewer = ResultsStore.shared.viewer
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 14) {
            ZStack {
                if self.ws.previewReady && !self.viewer.shown {
                    NativeView(self.store.editPreview).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: self.ws.previewHeight)
            .background(.scrim, in: .rect(cornerRadius: Theme.current.radii.md))
            .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.playerPlaced)
            if !self.ws.buildError.isEmpty {
                HStack(spacing: 6) {
                    Image(nsImage: MovieIcons.symbol("exclamationmark.triangle")).renderingMode(.template).foregroundColor(.warning)
                    Text(self.ws.buildError).font(Theme.current.typography.callout).foregroundColor(.warning)
                }
            }
            if self.ws.timelineShown {
                HStack(spacing: 10) {
                    Button(action: { self.store.request(.togglePlay) }) {
                        Image(icon: self.ws.playing ? .pause : .play).frame(width: 14, height: 14)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Play Film")
                    .help("Play or pause the film")
                    Text(self.ws.clock).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
                    if !self.ws.missing.isEmpty {
                        Text(self.ws.missing).font(Theme.current.typography.footnote).foregroundColor(.warning)
                    }
                    Spacer()
                    ToggleChip("Burn In Subtitles", isOn: $ws.burnSubtitles)
                        .help("Draws the lines into the exported picture, two rows at most; an .srt file is written beside the MP4 either way")
                        .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.burnPlaced)
                    ToggleChip("Speaker Names in .srt", isOn: $ws.speakerNames)
                        .help("Starts each line in the .srt with who says it (MARA: …)")
                        .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.speakersPlaced)
                    Slider("Zoom", value: $ws.zoom, in: 30 ... 240)
                        .frame(width: 200)
                        .help("Timeline zoom")
                }
                VList(spacing: 0, items: self.slot) { _ in MovieTimelinePanel(store: self.store) }
                VList(spacing: 0, items: self.slot) { _ in
                    MovieRows(store: self.store, list: "inspector", spacing: 0) { id in MovieClipInspector(store: self.store, key: id) }
                }
            } else {
                if self.ws.buildError.isEmpty {
                    AnimatedIcon(.spinner, trigger: .none, loop: true).foregroundColor(.secondaryLabel).iconSize(14)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    func playerPlaced(_ frame: SIMD4<Float>) { self.store.place("movie-edit-player", frame) }
    func burnPlaced(_ frame: SIMD4<Float>) { self.store.place("movie-burn-subtitles", frame) }
    func speakersPlaced(_ frame: SIMD4<Float>) { self.store.place("movie-speaker-names", frame) }

    public override func onUnmount(_ context: UIContext) {
        for name in ["movie-edit-player", "movie-burn-subtitles", "movie-speaker-names"] { self.store.place(name, nil) }
    }
}

/// The selected clip's settings under the timeline: how it starts and its trims. Built again when another clip is
/// selected or its trims' room changes: its row's id is `"inspector:<shot>|<start room>|<end room>"`.
@Component
public final class MovieClipInspector: SingleChildElement {
    @Bindable let ws: MovieWorkspaceModel
    let store: MoviesStore
    let startRoom: Double
    let endRoom: Double

    public init(store: MoviesStore, key: String) {
        self.ws = store.workspace
        self.store = store
        let parts = key.split(separator: "|").map(String.init)
        self.startRoom = parts.count > 1 ? max(Double(parts[1]) ?? 0.01, 0.01) : 1
        self.endRoom = parts.count > 2 ? max(Double(parts[2]) ?? 0.01, 0.01) : 1
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        HStack(spacing: 16) {
            Text(self.ws.inspectorTitle).font(Theme.current.typography.headline)
            Text("Starts with").foregroundColor(.secondaryLabel)
            Menu(self.ws.transitionTitle, items: self.transitionItems).help("How this shot starts")
            Slider("Trim start", value: $ws.trimStart, in: 0 ... self.startRoom, step: 0.05)
                .frame(width: 240)
                .help("Seconds cut off the clip's start")
            Slider("Trim end", value: $ws.trimEnd, in: 0 ... self.endRoom, step: 0.05)
                .frame(width: 240)
                .help("Seconds cut off the clip's end")
            Text(self.ws.playsText).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
            Spacer()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.card, in: .rect(cornerRadius: Theme.current.radii.md))
        .border(.separator, width: 1, in: .rect(cornerRadius: Theme.current.radii.md))
        .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.placed)
    }

    func placed(_ frame: SIMD4<Float>) { self.store.place("movie-clip-inspector", frame) }

    public override func onUnmount(_ context: UIContext) { self.store.place("movie-clip-inspector", nil) }

    func transitionItems() -> [UIElement] {
        let ws = self.ws
        return ws.transitionChoices.map { c in
            let id = c.id
            return MenuItem(c.title, checked: c.checked) { ws.transition = id }
        }
    }
}
