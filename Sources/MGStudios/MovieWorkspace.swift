import AppKit
import Foundation
import MetalGraphicsLib
import MGSurfaces
import ReactiveUI

/// A movie in the window's centre, drawn by MetalGraphics (docs/metalgraphics-migration-plan.md, phase 5.7): the
/// stages on the left (each unlocks when the one before is approved), the stage's page on the right, what's running
/// on top of it, and the cost sheet its work waits on.
@Component
public final class MovieWorkspace: SingleChildElement {
    @Bindable let ws: MovieWorkspaceModel
    let store: MoviesStore
    @State var slot: [ModelsRowID] = [ModelsRowID("slot")]

    public init(store: MoviesStore = .shared) {
        self.ws = store.workspace
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        HStack(spacing: 0) {
            VList(spacing: 0, items: self.slot) { _ in MovieStageRail(store: self.store) }
                .frame(width: MovieMetrics.railWidth)
                .frame(maxHeight: .infinity)
                .background(.groupedBackground)
            Divider()
            VStack(spacing: 0) {
                if self.ws.jobShown {
                    HStack(spacing: 10) {
                        AnimatedIcon(.spinner, trigger: .none, loop: true).foregroundColor(.accent).iconSize(14)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(self.ws.jobTitle).font(Theme.current.typography.headline)
                            if !self.ws.jobLines.isEmpty {
                                Text(self.ws.jobLines).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
                            }
                        }
                        if self.ws.jobHasProgress {
                            ProgressView(value: self.ws.jobProgress, total: 1).frame(width: 160)
                        }
                        Spacer()
                        Button("Stop") { self.store.request(.stopJob) }
                            .buttonStyle(.bordered)
                            .help("Stop and keep what's done so far")
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity)
                    .background(.accent.withAlpha(0.08))
                    .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.jobPlaced)
                    Divider()
                }
                if !self.ws.error.isEmpty {
                    HStack(alignment: .top, spacing: 8) {
                        Image(nsImage: MovieIcons.symbol("exclamationmark.triangle.fill")).renderingMode(.template)
                            .foregroundColor(.warning)
                        Text(self.ws.error).font(Theme.current.typography.callout)
                        Spacer()
                        Button(action: { self.store.request(.dismissError) }) {
                            Image(icon: .xmark).frame(width: 14, height: 14)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Dismiss")
                        .help("Dismiss")
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity)
                    .background(.warning.withAlpha(0.10))
                    .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.errorPlaced)
                    Divider()
                }
                if self.ws.sequenceBarShown {
                    HStack(spacing: 10) {
                        Image(nsImage: MovieIcons.symbol("square.stack")).renderingMode(.template).foregroundColor(.secondaryLabel)
                        Menu(self.ws.sequenceTitle, items: self.sequenceItems)
                            .help("Which sequence this page shows and makes, or the whole film")
                            .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.sequencePlaced)
                        Text(self.ws.sequenceInfo).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
                        Text(self.ws.sequenceState).font(Theme.current.typography.footnote).foregroundColor(.tertiaryLabel)
                        Spacer()
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity)
                    .background(.groupedBackground)
                    Divider()
                }
                ZStack(alignment: .topLeading) {
                    if self.ws.stage == "idea" { VList(spacing: 0, items: self.slot) { _ in MovieIdeaPage(store: self.store) } }
                    if self.ws.stage == "story" { VList(spacing: 0, items: self.slot) { _ in MovieStoryPage(store: self.store) } }
                    if self.ws.stage == "script" { VList(spacing: 0, items: self.slot) { _ in MovieScriptPage(store: self.store) } }
                    if self.ws.stage == "shots" { VList(spacing: 0, items: self.slot) { _ in MovieShotsPage(store: self.store) } }
                    if self.ws.stage == "cast" { VList(spacing: 0, items: self.slot) { _ in MovieCastPage(store: self.store) } }
                    if self.ws.stage == "keyframes" { VList(spacing: 0, items: self.slot) { _ in MovieKeyframesPage(store: self.store) } }
                    if self.ws.stage == "voices" { VList(spacing: 0, items: self.slot) { _ in MovieVoicesPage(store: self.store) } }
                    if self.ws.stage == "sound" { VList(spacing: 0, items: self.slot) { _ in MovieSoundPage(store: self.store) } }
                    if self.ws.stage == "video" { VList(spacing: 0, items: self.slot) { _ in MovieClipsPage(store: self.store) } }
                    if self.ws.stage == "edit" { VList(spacing: 0, items: self.slot) { _ in MovieEditPage(store: self.store) } }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.contentBackground)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.placed)
        .sheet(isPresented: $ws.gateShown) { CostGatePanel(store: self.store.gate) }
    }

    func placed(_ frame: SIMD4<Float>) { self.store.place("movie-view", frame) }
    func jobPlaced(_ frame: SIMD4<Float>) { self.store.place("movie-job", frame) }
    func errorPlaced(_ frame: SIMD4<Float>) { self.store.place("movie-error", frame) }
    func sequencePlaced(_ frame: SIMD4<Float>) { self.store.place("movie-sequence-picker", frame) }

    public override func onUnmount(_ context: UIContext) {
        for name in ["movie-view", "movie-job", "movie-error", "movie-sequence-picker"] { self.store.place(name, nil) }
    }

    /// The whole film, then each sequence.
    func sequenceItems() -> [UIElement] {
        let store = self.store
        return self.ws.sequenceChoices.map { c in
            let id = c.id
            return MenuItem(c.title, checked: c.checked) { store.request(.sequence(id)) }
        }
    }
}

/// The stages, and what the movie is: its shots and runtime, its sequences, its aim and what it has cost.
@Component
public final class MovieStageRail: SingleChildElement {
    @Bindable let ws: MovieWorkspaceModel
    let store: MoviesStore
    @State var slot: [ModelsRowID] = [ModelsRowID("slot")]

    public init(store: MoviesStore) {
        self.ws = store.workspace
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 2) {
            Text("STAGES")
                .font(Theme.current.typography.footnote)
                .foregroundColor(.tertiaryLabel)
                .padding(.horizontal, 12)
                .padding(.top, 14)
                .padding(.bottom, 6)
            VList(alignment: .leading, spacing: 0, items: self.slot) { _ in
                MovieRows(store: self.store, list: "stages", spacing: 2) { id in MovieStageRail.row(self.store, id) }
            }
            Spacer()
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Image(nsImage: MovieIcons.symbol("film")).renderingMode(.template).foregroundColor(.secondaryLabel)
                    Text(self.ws.summaryShots).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
                }
                if !self.ws.summarySequences.isEmpty {
                    HStack(spacing: 6) {
                        Image(nsImage: MovieIcons.symbol("square.stack")).renderingMode(.template).foregroundColor(.secondaryLabel)
                        Text(self.ws.summarySequences).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
                    }
                }
                HStack(spacing: 6) {
                    Image(nsImage: MovieIcons.symbol("target")).renderingMode(.template).foregroundColor(.secondaryLabel)
                    Text(self.ws.summaryAim).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
                }
                HStack(spacing: 6) {
                    Image(nsImage: MovieIcons.symbol("dollarsign.circle")).renderingMode(.template)
                        .foregroundColor(self.ws.spentOver ? .warning : .secondaryLabel)
                    Text(self.ws.summarySpent).font(Theme.current.typography.footnote)
                        .foregroundColor(self.ws.spentOver ? .warning : .secondaryLabel)
                }
                .help(self.ws.spentHelp)
            }
            .padding(12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    static func row(_ store: MoviesStore, _ id: String) -> UIElement {
        guard let item: MovieStageItem = store.item(id) else { return EmptyElement() }
        return MovieStageRow(store: store, item: item)
    }
}

/// One stage: its symbol and title, then approved, "soon", or locked; a dot per sequence for a film in several.
@Component
public final class MovieStageRow: SingleChildElement {
    @Bindable let item: MovieStageItem
    let store: MoviesStore
    @State var slot: [ModelsRowID] = [ModelsRowID("slot")]

    public init(store: MoviesStore, item: MovieStageItem) {
        self.item = item
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        ListRow(selected: self.item.selected, height: MovieMetrics.stageRowHeight, margin: 6, spacing: 8, action: { self.tapped() }) {
            Image(nsImage: self.item.image).renderingMode(.template)
                .foregroundColor(self.item.selected ? .accent : self.item.unlocked ? .label : .tertiaryLabel)
                .frame(width: 18, height: 16)
            Text(self.item.title).foregroundColor(self.item.unlocked ? .label : .tertiaryLabel).lineLimit(1)
            Spacer(minLength: 4)
            if !self.item.dots.isEmpty {
                VList(spacing: 0, items: self.slot) { _ in MovieStageDots(item: self.item) }
                    .help(self.item.dotsHelp)
            }
            if self.item.approved {
                Image(nsImage: MovieIcons.symbol("checkmark.circle.fill")).renderingMode(.template).foregroundColor(.success)
            }
            if !self.item.approved && self.item.later {
                Text("soon").font(Theme.current.typography.footnote).foregroundColor(.tertiaryLabel)
            }
            if !self.item.approved && !self.item.later && !self.item.unlocked {
                Image(nsImage: MovieIcons.symbol("lock", size: 10)).renderingMode(.template).foregroundColor(.tertiaryLabel)
            }
        }
        .help(self.item.help)
        .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) }, action: self.placed)
    }

    func tapped() {
        guard self.item.unlocked else { return }
        self.store.request(.stage(self.item.id))
    }

    /// `movie-stage-<stage>`.
    func placed(_ frame: SIMD4<Float>) { self.store.place("movie-stage-" + self.item.id, frame) }

    public override func onUnmount(_ context: UIContext) { self.store.place("movie-stage-" + self.item.id, nil) }
}

/// A dot per sequence: green once the stage is approved in it.
@Component
public final class MovieStageDots: SingleChildElement {
    let item: MovieStageItem
    @State var dots: [ModelsRowID] = []

    public init(item: MovieStageItem) {
        self.item = item
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        HList(spacing: 2, items: self.dots) { dot in
            EmptyElement().frame(width: 4, height: 4)
                .background(dot.id.hasSuffix("+") ? .success : .tertiaryLabel.withAlpha(0.5), in: .circle)
        }
    }

    public override func onMount(_ context: UIContext) {
        self.item.__observers(named: "dots").add(self, token: 0)
        self.refresh()
    }

    public override func onUnmount(_ context: UIContext) { self.item.__observers(named: "dots").remove(self) }
    public override func __modelDidChange(_ token: Int, _ animated: Bool) { self.refresh() }

    private func refresh() {
        let rows = self.item.dots.prefix(12).enumerated().map { ModelsRowID("\($0.offset)" + ($0.element ? "+" : "-")) }
        if rows != self.dots { self.dots = rows }
    }
}

/// A stage page's scrolling column, inside a reader that scrolls to a card the Studio agent is going to
/// (`MoviesStore.scroll(to:)`), and that tells the store how wide the page is (the card grids lay out from it).
@Component
public final class MoviePageScroll: SingleChildElement {
    let store: MoviesStore
    let proxy = ScrollViewProxy()
    let reader: ScrollViewReader
    @State var slot: [ModelsRowID] = [ModelsRowID("slot")]

    public init(store: MoviesStore, content: UIElement) {
        self.store = store
        let ws = store.workspace
        self.reader = ScrollViewReader(proxy: self.proxy) { _ in
            ScrollView {
                content
                    .padding(Inset(vertical: 18, horizontal: MovieMetrics.pageInset))
                    .frame(maxWidth: MovieMetrics.pageMaxWidth, alignment: .leading)
                    .onGeometryChange(for: Float.self, of: { $0.size.x - 2 * MovieMetrics.pageInset }) { width in
                        if abs(ws.pageWidth - width) > 0.5 { ws.pageWidth = width }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VList(spacing: 0, items: self.slot) { _ in self.reader }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    public override func onMount(_ context: UIContext) { self.store.changes("scroll").add(self, token: 0) }
    public override func onUnmount(_ context: UIContext) { self.store.changes("scroll").remove(self) }

    public override func __modelDidChange(_ token: Int, _ animated: Bool) {
        guard let target = self.store.takeScrollTarget() else { return }
        self.proxy.scrollTo(target, anchor: .center, animation: .easeInOut(0.3))
    }
}
