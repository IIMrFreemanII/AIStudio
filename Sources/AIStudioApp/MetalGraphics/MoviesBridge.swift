import AIStudioLibrary
import AppKit
import Foundation
import ImageIO
import MetalGraphicsLib
import MGStudios
import MGSurfaces
import MovieCore
import MovieStudio
import Observation

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// The Movie studio's MetalGraphics surfaces (`MoviesStore`: the sidebar's Movies panel and the movie's workspace in
/// the window's centre), on main (docs/metalgraphics-migration-plan.md, phase 5.7). The truth is `MoviesModel` and the
/// `MovieDocument` in front: this mirrors what the panel and the page in front show into the store's models, reads back
/// what their fields write, and does what their buttons ask through the model's own calls, as the SwiftUI pages did.
///
/// A field both sides write (a title, a prompt, a slider) syncs both ways (`sync`): what the user typed since the last
/// mirror goes into the movie, else the movie's value (a model just wrote the story) into the field. What a SwiftUI
/// page did on a change of what it showed (`.onChange`: an edit takes back the stage's approval) runs here when that
/// value changes while the page is in front (`onChange(_:_:_:)`). The pages are in `MoviesBridge+Writing` (idea, story,
/// script, shot list), `+Art` (cast, keyframes), `+Sound` (voices, sound) and `+Video` (shots, edit).
@MainActor
package final class MoviesBridge {
    package static var current: MoviesBridge?

    weak var app: AppModel?
    let store: MoviesStore
    var ws: MovieWorkspaceModel { self.store.workspace }
    private var watchers: [ModelWatcher] = []
    private var itemWatchers: [String: ModelWatcher] = [:]
    var mirroring = false
    private var mirrorPending = false
    /// What a field showed when the bridge last wrote it, by "<item>.<field>": a field that shows something else now
    /// was edited by the user.
    private var shownValues: [String: AnyHashable] = [:]
    /// The values the pages' change rules saw last, by rule.
    private var ruleKeys: [String: AnyHashable] = [:]
    private var pageTimings: GPUTimings?
    private var shownStage: MovieStage?
    private var shownMovie: UUID?
    private var lastScroll: UUID?
    private var gateID: UUID?
    private var anchorNames: Set<String> = []
    /// The movie Move to Trash… asks about.
    private(set) var trashID: UUID?

    // Pictures, made off main
    private var images: [String: NSImage] = [:]
    private var loading: Set<String> = []

    package init(model: AppModel, store: MoviesStore = .shared) {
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
        for observers in [store.workspace.__observers(named: "*"), store.gate.gate.__observers(named: "*")] {
            let watcher = ModelWatcher { [weak self] in self?.treeChanged() }
            observers.add(watcher, token: 0)
            self.watchers.append(watcher)
        }
        let frames = ModelWatcher { [weak self] in self?.syncAnchors() }
        store.changes("frames").add(frames, token: 0)
        self.watchers.append(frames)
        self.mirror()
    }

    var movies: MoviesModel? { self.app?.moviesModel }
    var doc: MovieDocument? { self.movies?.activeMovie }

    // MARK: Into the surfaces

    package func mirror() {
        guard let app, let movies = self.movies else { return }
        let doc = withObservationTracking { () -> MovieDocument? in
            _ = movies.movies.map(\.id)
            _ = movies.movieSummaries
            _ = app.isViewerOpen
            _ = app.studio.scrollRequest
            _ = app.writerModels.map(\.title)
            guard let doc = movies.activeMovie else { return nil }
            _ = doc.movie
            _ = doc.stage
            _ = doc.sequence
            _ = doc.job?.title
            _ = doc.job?.lines
            _ = doc.job?.progress
            _ = doc.error
            _ = doc.pendingGate?.id
            _ = doc.shotNotes
            _ = doc.lastExport
            return doc
        } onChange: { [weak self] in
            Task { @MainActor in self?.scheduleMirror() }
        }
        self.write {
            self.mirrorPanel(movies)
            guard let doc else {
                put(self.ws, \.shown, false)
                self.shownMovie = nil
                self.shownStage = nil
                self.closeGate()
                return
            }
            if self.shownMovie != doc.id || self.shownStage != doc.stage {
                // Another movie or page: the fields start from it, and its rules from what it shows.
                self.shownValues = [:]
                self.ruleKeys = [:]
                self.pageTimings = nil
                self.pageWillChange(from: self.shownStage, movie: self.shownMovie)
                self.shownMovie = doc.id
                self.shownStage = doc.stage
            }
            put(self.ws, \.shown, true)
            put(self.ws, \.movieID, doc.id.uuidString)
            put(self.ws, \.stage, doc.stage.rawValue)
            self.mirrorShell(doc)
            self.syncPage(doc)
            self.mirrorGate(doc)
        }
        self.scrollIfAsked()
        self.syncAnchors()
    }

    func scheduleMirror() {
        guard !self.mirrorPending else { return }
        self.mirrorPending = true
        DispatchQueue.main.async {
            self.mirrorPending = false
            self.mirror()
        }
    }

    func write(_ body: () -> Void) {
        let was = self.mirroring
        self.mirroring = true
        body()
        self.mirroring = was
    }

    // MARK: The panel

    /// The panel came to the sidebar: the saved movies are read again, as its SwiftUI `onAppear` did.
    package func appeared() {
        self.movies?.reloadMovies()
    }

    private func mirrorPanel(_ movies: MoviesModel) {
        let open = Set(movies.movies.map(\.id))
        let rows = movies.movieSummaries.map { m -> (String, AnyObject) in
            let id = m.id.uuidString
            let item: MovieRowItem = self.item(id) { MovieRowItem(id: id) }
            put(item, \.title, m.title)
            put(item, \.detail, "\(m.stage.title) · \(m.shots) shots")
            put(item, \.open, open.contains(m.id))
            put(item, \.active, movies.activeMovieID == m.id)
            return (id, item)
        }
        put(self.store.panel, \.empty, rows.isEmpty)
        self.store.setList("movies", rows.map(\.0), items: rows)
    }

    // MARK: The shell: the rail, the bars, the sequence picker

    private func mirrorShell(_ doc: MovieDocument) {
        let m = doc.movie
        let several = m.sequences.count > 1
        let stages = MovieStage.allCases.map { stage -> (String, AnyObject) in
            let id = stage.rawValue
            let item: MovieStageItem = self.item("stage:" + id) { MovieStageItem(id: id) }
            put(item, \.title, stage.title)
            if item.image.size == .zero { item.image = MovieIcons.symbol(stage.symbol, size: 12) }
            let unlocked = doc.isUnlocked(stage) && stage.isAvailable
            put(item, \.selected, doc.stage == stage)
            put(item, \.approved, doc.isApproved(stage))
            put(item, \.unlocked, unlocked)
            put(item, \.later, !stage.isAvailable)
            let dots = stage.isPerSequence && several ? m.sequences.map { m.isApproved(stage, in: $0.id) } : []
            put(item, \.dots, dots)
            put(item, \.dotsHelp, "\(dots.filter { $0 }.count) of \(dots.count) sequences approved")
            put(item, \.help, !stage.isAvailable ? "\(stage.title) comes in a later update"
                : unlocked ? stage.title : "Approve the stage before this one first")
            return ("stage:" + id, item)
        }
        self.store.setList("stages", stages.map(\.0), items: stages)
        put(self.ws, \.summaryShots, "\(m.shots.count) shots · \(MovieFormat.time(m.runtime))")
        put(self.ws, \.summarySequences, several ? "\(m.sequences.count) sequences" : "")
        put(self.ws, \.summaryAim, "aim \(MovieFormat.time(Double(m.targetSeconds)))")
        put(self.ws, \.summarySpent, "spent \(CostEstimate.format(m.costSpent))" + (m.budget.map { " of \(CostEstimate.format($0))" } ?? ""))
        put(self.ws, \.spentOver, m.wouldExceedBudget(0))
        put(self.ws, \.spentHelp, "What this movie's GPU work has cost so far, from the servers' figures"
            + (m.budget == nil ? "" : ", and its budget"))
        put(self.ws, \.busy, doc.isBusy)
        put(self.ws, \.jobShown, doc.job != nil)
        put(self.ws, \.jobTitle, doc.job?.title ?? "")
        put(self.ws, \.jobLines, doc.job?.lines.joined(separator: "\n") ?? "")
        put(self.ws, \.jobHasProgress, doc.job?.progress != nil)
        put(self.ws, \.jobProgress, doc.job?.progress ?? 0)
        put(self.ws, \.error, doc.error ?? "")
        let bar = doc.stage.isPerSequence && several
        put(self.ws, \.sequenceBarShown, bar)
        if bar {
            let choices = [MovieChoice(id: "", title: "Whole film (all \(m.sequences.count))", checked: doc.sequence == nil)]
                + m.sequences.enumerated().map { i, q in
                    MovieChoice(id: q.id, title: "\(i + 1). \(q.title.isEmpty ? q.id : q.title) · act \(q.act)", checked: doc.sequence == q.id)
                }
            put(self.ws, \.sequenceChoices, choices)
            put(self.ws, \.sequenceTitle, choices.first { $0.checked }?.title ?? choices[0].title)
            let shots = doc.scopeShots
            put(self.ws, \.sequenceInfo, "\(shots.count) shots · \(MovieFormat.time(shots.reduce(0) { $0 + $1.duration }))")
            put(self.ws, \.sequenceState, doc.sequence.map { s in
                m.isApproved(doc.stage, in: s) ? "\(doc.stage.title) approved" : "at \(m.currentStage(in: s).title)"
            } ?? "")
        }
    }

    // MARK: The pages

    /// The page in front, both ways: what it shows from the movie, and what its fields wrote into the movie.
    private func syncPage(_ doc: MovieDocument) {
        put(self.ws, \.cardWidth, MovieMetrics.grid(self.ws.pageWidth).card)
        switch doc.stage {
        case .idea: self.syncIdea(doc)
        case .story: self.syncStory(doc)
        case .script: self.syncScript(doc)
        case .shots: self.syncShots(doc)
        case .cast: self.syncCast(doc)
        case .keyframes: self.syncKeyframes(doc)
        case .voices: self.syncVoices(doc)
        case .sound: self.syncSound(doc)
        case .video: self.syncClips(doc)
        case .edit: self.syncEdit(doc)
        }
    }

    /// The page in front goes (another stage, another movie, or none): what it held on to lets go.
    private func pageWillChange(from stage: MovieStage?, movie: UUID?) {
        if stage == .edit { self.editPageClosed() }
        if stage == .video { self.clipsPageClosed() }
        // Only the panel's and the rail's lists stay.
        self.store.prune(lists: { $0 == "movies" || $0 == "stages" },
                         items: { !$0.contains(":") || $0.hasPrefix("stage:") || UUID(uuidString: $0) != nil })
        for (id, watcher) in self.itemWatchers {
            watcher.detach()
            self.itemWatchers[id] = nil
        }
    }

    /// A field both sides write: the user's edit since the last sync goes into the movie (`write`), else the movie's
    /// value into the field.
    func sync<O: AnyObject, T: Hashable>(_ key: String, _ object: O, _ path: ReferenceWritableKeyPath<O, T>, _ value: T,
                                         write: (T) -> Void) {
        let shown = object[keyPath: path]
        if let last = self.shownValues[key]?.base as? T, shown != last {
            self.shownValues[key] = AnyHashable(shown)
            if shown != value { write(shown) }
        } else {
            if shown != value { object[keyPath: path] = value }
            self.shownValues[key] = AnyHashable(value)
        }
    }

    /// Runs `body` when `key` changes from what it was the last time the page in front was synced (not the first time):
    /// a SwiftUI page's `.onChange`.
    func onChange(_ rule: String, _ key: AnyHashable, _ body: () -> Void) {
        let old = self.ruleKeys[rule]
        self.ruleKeys[rule] = key
        if let old, old != key { body() }
    }

    /// True the first time it is asked while the page in front shows (a SwiftUI page's `.onAppear`/`.task`).
    func once(_ rule: String) -> Bool {
        guard self.ruleKeys[rule] == nil else { return false }
        self.ruleKeys[rule] = AnyHashable(true)
        return true
    }

    /// The learned GPU timings, read once while a page shows.
    func timings(_ movies: MoviesModel) -> GPUTimings {
        if let t = self.pageTimings { return t }
        let t = GPUTimings.load(movies.gpuTimingsURL)
        self.pageTimings = t
        return t
    }

    /// The store's item by id, made the first time; a card's item is watched, so what its fields write comes back.
    func item<T: AnyObject>(_ id: String, make: () -> T) -> T {
        if let item: T = self.store.item(id) { return item }
        let item = make()
        self.store.setItems([(id, item)])
        return item
    }

    /// Watches an item's writes (its fields), once.
    func watch(_ id: String, _ observers: ModelObservers) {
        guard self.itemWatchers[id] == nil else { return }
        let watcher = ModelWatcher { [weak self] in self?.treeChanged() }
        observers.add(watcher, token: 0)
        watcher.detachment = { [weak observers, weak watcher] in if let watcher { observers?.remove(watcher) } }
        self.itemWatchers[id] = watcher
    }

    /// A grid's rows: `ids` in rows of as many as fit across the page, as `"row:<id>|<id>"`.
    func gridRows(_ ids: [String]) -> [String] {
        let columns = MovieMetrics.grid(self.ws.pageWidth).columns
        return stride(from: 0, to: ids.count, by: columns).map { i in
            "row:" + ids[i ..< min(i + columns, ids.count)].joined(separator: "|")
        }
    }

    // MARK: Pictures

    /// Hands `set` a small copy of the picture, made off main (at once when it is made already).
    func picture(_ url: URL, pixels: Int, _ set: @escaping @MainActor (NSImage) -> Void) {
        let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?.timeIntervalSince1970 ?? 0
        let key = "\(url.path)#\(pixels)#\(modified)"
        if let hit = self.images[key] {
            set(hit)
            return
        }
        guard !self.loading.contains(key) else { return }
        self.loading.insert(key)
        Task { [weak self] in
            let image = await Task.detached(priority: .utility) { () -> NSImage? in
                CharactersBridge.thumbnail(url, pixels: pixels, square: false)
            }.value
            guard let self else { return }
            self.loading.remove(key)
            guard let image else { return }
            self.images[key] = image
            set(image)
        }
    }

    /// A take's picture into its item (its poster for a clip).
    func setPicture(_ item: MovieTakeItem, _ url: URL?, pixels: Int) {
        guard let url else { return }
        self.picture(url, pixels: pixels) { [weak item] image in
            guard let item, item.image !== image else { return }
            item.image = image
            item.hasImage = true
        }
    }

    // MARK: The tree wrote

    /// Automation wrote the surfaces' fields, as their controls do: read them as the tree's writes are.
    package func fieldsChanged() { self.treeChanged() }

    /// A field typed, a slider dragged, a switch flipped, a picker chose, the cost sheet closed itself (Escape).
    func treeChanged() {
        guard !self.mirroring, let doc else { return }
        self.write {
            if self.gateID != nil {
                if !self.ws.gateShown {
                    self.closeGate()
                    doc.pendingGate = nil
                } else if let gate = doc.pendingGate {
                    SheetsBridge.readLines(self.store.gate.gate, of: gate)
                }
            }
            self.syncPage(doc)
        }
    }

    // MARK: The cost sheet

    /// The movie's cost sheet, while one waits for Run.
    private func mirrorGate(_ doc: MovieDocument) {
        guard let gate = doc.pendingGate else {
            self.closeGate()
            return
        }
        guard gate.id != self.gateID else { return }
        self.gateID = gate.id
        SheetsBridge.fill(self.store.gate.gate, with: gate)
        put(self.ws, \.gateShown, true)
    }

    private func closeGate() {
        self.gateID = nil
        put(self.store.gate.gate, \.shown, false)
        put(self.ws, \.gateShown, false)
    }

    /// The movie's cost sheet is up.
    package var gateOpen: Bool { self.gateID != nil && self.doc?.pendingGate != nil }

    @discardableResult package func runGate() -> Bool {
        guard let doc, let gate = doc.pendingGate else { return false }
        let plan = gate.estimate.plans.isEmpty ? nil : self.store.gate.gate.chosen
        doc.pendingGate = nil
        self.write { self.closeGate() }
        if let plan { gate.choose(plan) }
        gate.run()
        return true
    }

    @discardableResult package func cancelGate() -> Bool {
        guard let doc, doc.pendingGate != nil else { return false }
        doc.pendingGate = nil
        self.write { self.closeGate() }
        return true
    }

    // MARK: Out of the surfaces: what they ask

    /// Does what a button, a row or a menu asked. False when it can't now (no movie in front, an unknown row, a
    /// button that is off).
    @discardableResult package func perform(_ action: MoviesAction) -> Bool {
        guard let movies else { return false }
        var done = false
        self.write { done = self.apply(action, movies) }
        self.scheduleMirror()
        return done
    }

    private func apply(_ action: MoviesAction, _ movies: MoviesModel) -> Bool {
        switch action {
        case .newMovie:
            movies.newMovie()
            return true
        case .revealFolder:
            NSWorkspace.shared.open(movies.library.movies)
            return true
        case .open(let id):
            guard let id = UUID(uuidString: id) else { return false }
            movies.openMovie(id)
            return true
        case .close(let id):
            guard let id = UUID(uuidString: id), movies.movies.contains(where: { $0.id == id }) else { return false }
            movies.closeMovie(id)
            return true
        case .reveal(let id):
            guard let id = UUID(uuidString: id) else { return false }
            NSWorkspace.shared.activateFileViewerSelecting([movies.movieStore.file(id)])
            return true
        case .trash(let id):
            guard let id = UUID(uuidString: id), let m = movies.movieSummaries.first(where: { $0.id == id }) else { return false }
            self.trashID = id
            put(self.store.panel, \.trashTitle, m.title)
            put(self.store.panel, \.trashShown, true)
            return true
        case .confirmTrash:
            guard let id = self.trashID else { return false }
            self.trashID = nil
            put(self.store.panel, \.trashShown, false)
            movies.deleteMovie(id)
            return true
        default:
            break
        }
        guard let doc else { return false }
        switch action {
        case .stage(let raw):
            guard let stage = MovieStage(rawValue: raw), doc.isUnlocked(stage), stage.isAvailable else { return false }
            doc.stage = stage
            return true
        case .sequence(let id):
            guard id.isEmpty || doc.movie.sequences.contains(where: { $0.id == id }) else { return false }
            doc.show(sequence: id.isEmpty ? nil : id)
            return true
        case .dismissError:
            doc.error = nil
            return true
        case .stopJob:
            guard doc.job != nil else { return false }
            movies.stopMovieJob(doc)
            return true
        case .runGate: return self.runGate()
        case .cancelGate: return self.cancelGate()
        case .selectTake(let owner, let take): return self.selectTake(doc, owner, take)
        case .deleteTake(let owner, let take): return self.deleteTake(doc, owner, take)
        case .openTake(let owner, let take): return self.openTake(doc, owner, take)
        case .revealTake(let owner, let take):
            guard let file = self.takeFile(doc, owner, take) else { return false }
            NSWorkspace.shared.activateFileViewerSelecting([movies.movieStore.url(doc.id, relative: file)])
            return true
        default:
            return self.performWriting(action, doc) ?? self.performArt(action, doc) ?? self.performSound(action, doc)
                ?? self.performVideo(action, doc) ?? false
        }
    }

    // MARK: Takes

    /// The takes of an owner (`MovieTakeItem.owner`).
    func takes(_ doc: MovieDocument, _ owner: String) -> [Take] {
        let m = doc.movie
        let parts = owner.split(separator: ":", maxSplits: 2).map(String.init)
        guard parts.count >= 2 else { return [] }
        func shot() -> Shot? { UUID(uuidString: parts[1]).flatMap { id in m.shots.first { $0.id == id } } }
        switch parts[0] {
        case "char": return m.characters.first { $0.id == parts[1] }?.sheets ?? []
        case "place": return m.locations.first { $0.id == parts[1] }?.plates ?? []
        case "keyframe": return shot()?.keyframes ?? []
        case "clip": return shot()?.videos ?? []
        case "effects": return shot()?.sounds ?? []
        case "voice": return m.characters.first { $0.id == parts[1] }?.voiceSamples ?? []
        case "music": return m.music.first { $0.id == parts[1] }?.takes ?? []
        case "line":
            guard parts.count == 3, let lid = UUID(uuidString: parts[2]) else { return [] }
            return shot()?.dialogue.first { $0.id == lid }?.takes ?? []
        default: return []
        }
    }

    private func takeFile(_ doc: MovieDocument, _ owner: String, _ take: String) -> String? {
        self.takes(doc, owner).first { $0.id.uuidString == take }?.file
    }

    private func selectTake(_ doc: MovieDocument, _ owner: String, _ take: String) -> Bool {
        guard let movies, let tid = UUID(uuidString: take), self.takes(doc, owner).contains(where: { $0.id == tid }), !doc.isBusy else { return false }
        let parts = owner.split(separator: ":", maxSplits: 2).map(String.init)
        let shot = UUID(uuidString: parts[1])
        switch parts[0] {
        case "char": movies.selectSheet(doc, character: parts[1], take: tid)
        case "place": movies.selectPlate(doc, location: parts[1], take: tid)
        case "keyframe": movies.selectKeyframe(doc, shot: shot!, take: tid)
        case "clip": movies.selectClip(doc, shot: shot!, take: tid)
        case "effects": movies.selectSound(doc, shot: shot!, take: tid)
        case "voice": movies.selectVoiceSample(doc, character: parts[1], take: tid)
        case "music": movies.selectMusic(doc, scene: parts[1], take: tid)
        case "line":
            guard parts.count == 3, let lid = UUID(uuidString: parts[2]) else { return false }
            movies.selectLine(doc, shot: shot!, line: lid, take: tid)
        default: return false
        }
        return true
    }

    private func deleteTake(_ doc: MovieDocument, _ owner: String, _ take: String) -> Bool {
        guard let movies, let tid = UUID(uuidString: take), self.takes(doc, owner).contains(where: { $0.id == tid }) else { return false }
        let parts = owner.split(separator: ":", maxSplits: 2).map(String.init)
        switch parts[0] {
        case "char": movies.deleteTake(doc, character: parts[1], take: tid)
        case "place": movies.deletePlate(doc, location: parts[1], take: tid)
        case "keyframe", "clip": movies.deleteTake(doc, shot: UUID(uuidString: parts[1]), take: tid)
        case "effects", "voice", "music", "line": movies.deleteSoundTake(doc, take: tid)
        default: return false
        }
        return true
    }

    private func openTake(_ doc: MovieDocument, _ owner: String, _ take: String) -> Bool {
        guard let movies, let tid = UUID(uuidString: take) else { return false }
        let takes = self.takes(doc, owner)
        guard takes.contains(where: { $0.id == tid }) else { return false }
        let parts = owner.split(separator: ":", maxSplits: 2).map(String.init)
        let m = doc.movie
        func number(_ id: String) -> Int { (UUID(uuidString: id).flatMap { m.shotIndex[$0] } ?? 0) + 1 }
        let name: String
        switch parts[0] {
        case "char": name = "\(m.characters.first { $0.id == parts[1] }?.name ?? parts[1]) sheet"
        case "place": name = m.locations.first { $0.id == parts[1] }?.name ?? parts[1]
        case "keyframe": name = "Shot \(number(parts[1])) keyframe"
        case "clip": name = "Shot \(number(parts[1]))"
        case "effects": name = "Shot \(number(parts[1])) effects"
        case "voice": name = "\(m.characters.first { $0.id == parts[1] }?.name ?? parts[1])'s voice"
        case "music":
            let cue = m.music.first { $0.id == parts[1] }
            let scene = m.scenes.first { $0.id == cue?.scene }?.heading ?? cue?.scene ?? parts[1]
            name = "Music · " + ((cue?.part ?? 1) > 1 ? "\(scene) · part \(cue!.part)" : scene)
        case "line":
            let line = UUID(uuidString: parts[1]).flatMap { id in m.shots.first { $0.id == id } }?.dialogue
                .first { $0.id.uuidString == (parts.count == 3 ? parts[2] : "") }
            name = "Shot \(number(parts[1])) · \(line.flatMap { m.character($0.character)?.name } ?? line?.character ?? "")"
        default: return false
        }
        movies.openMovieViewer(doc, takes: takes, name: name, take: tid)
        return true
    }

    /// A take strip's items: `owner`'s takes, the chosen one marked, each with its picture (or sound) and tooltip.
    func takeItems(_ doc: MovieDocument, owner: String, takes: [Take], selected: UUID?, pixels: Int, sound: Bool,
                   opens: Bool = true) -> [(String, AnyObject)] {
        guard let movies else { return [] }
        return takes.enumerated().map { i, take in
            let id = "take:" + take.id.uuidString
            let item: MovieTakeItem = self.item(id) { MovieTakeItem(id: take.id.uuidString) }
            put(item, \.owner, owner)
            put(item, \.label, "Take \(i + 1)")
            put(item, \.selected, take.id == selected)
            put(item, \.opens, opens)
            let cost = take.costUSD.map { " · " + CostEstimate.format($0) } ?? ""
            if sound {
                put(item, \.url, movies.movieStore.url(doc.id, relative: take.file))
                put(item, \.help, (take.id == selected ? "Chosen" : "Choose this take") + cost)
            } else {
                put(item, \.help, (take.id == selected ? "Chosen" : "Choose this take") + cost + (opens ? " · double-click to open it" : ""))
                self.setPicture(item, movies.movieStore.url(doc.id, relative: take.poster ?? take.file), pixels: pixels)
            }
            return (id, item)
        }
    }

    // MARK: The Studio agent's anchors and scrolling

    /// Every name the surfaces placed a frame for (`MoviesStore.place`), as `ScreenAnchors` names: read when asked,
    /// from the tree's frames. A card's specific name (`movie-keyframe:<shot>`) is also its scroll id.
    func syncAnchors() {
        let names = Set(self.store.frameNames.filter { self.store.frame($0) != nil })
        for name in names.subtracting(self.anchorNames) { self.anchor(name) }
        for gone in self.anchorNames.subtracting(names) { EditorAnchors.remove(gone) }
        self.anchorNames = names
        // The cost sheet's, from its own frames: the movie's, else the window's (Studio's run, the upscale's).
        let gate: CostGateModel? = self.gateOpen ? self.store.gate.gate : SheetsStore.shared.gate.shown ? SheetsStore.shared.gate : nil
        for (name, path) in [("movie-cost-gate", \CostGateModel.frame), ("movie-gate-run", \CostGateModel.runFrame)] {
            if let gate {
                self.sheetAnchor(name) { [weak gate] in gate?[keyPath: path] }
            } else {
                EditorAnchors.remove(name)
            }
        }
    }

    private func anchor(_ name: String) {
        let store = self.store
        EditorAnchors.set(name, frame: {
            MainActor.assumeIsolated {
                guard let f = store.frame(name), f.z > 0, f.w > 0, let view = EditorBridge.canvasView, let window = view.window else { return nil }
                let y = view.isFlipped ? CGFloat(f.y) : view.bounds.height - CGFloat(f.y + f.w)
                return window.convertToScreen(view.convert(CGRect(x: CGFloat(f.x), y: y, width: CGFloat(f.z), height: CGFloat(f.w)), to: nil))
            }
        }, window: { MainActor.assumeIsolated { EditorBridge.canvasView?.window } })
    }

    /// A frame in the topmost sheet over the window, on the screen.
    private func sheetAnchor(_ name: String, _ frame: @escaping @MainActor () -> SIMD4<Float>?) {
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

    /// The Studio agent's pointer is going to a card below the fold: its page brings it into view.
    /// The page may have just come to the front and not be laid out yet (a scroll then finds nothing), so the request
    /// is sent again every 100 ms until the card is in the workspace's view, for at most a second.
    private func scrollIfAsked() {
        guard let request = self.app?.studio.scrollRequest, request.id != self.lastScroll, request.target.hasPrefix("movie-") else { return }
        self.lastScroll = request.id
        self.scroll(to: request.target, request: request.id, tries: 10)
    }

    private func scroll(to target: String, request: UUID, tries: Int) {
        guard tries > 0, self.lastScroll == request else { return }
        if let f = self.store.frame(target), let view = self.store.frame("movie-view"), f.w > 0,
           f.y + f.w / 2 > view.y, f.y + f.w / 2 < view.y + view.w { return }
        self.store.scroll(to: target)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            self?.scroll(to: target, request: request, tries: tries - 1)
        }
    }
}
