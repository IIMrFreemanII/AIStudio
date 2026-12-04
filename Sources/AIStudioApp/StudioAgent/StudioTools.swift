import AIStudioLibrary
import AVFoundation
import Agent
import AppKit
import Foundation
import GraphRuntime
import ImageIO
import LLMClient
import MovieCore
import MovieStudio
import NodesRemote

/// A Studio agent tool: closures into its session, with the call id (for the step row's revisit and revert), skips
/// turned into a note, and a reminder to look again when you used the window meanwhile.
struct StudioTool: AgentTool {
    let name: String
    let effect: ToolEffect
    let description: String
    let parameters: LLMClient.JSONValue
    let makePreview: @Sendable (ToolArgs) -> ToolPreview
    let body: @Sendable (ToolArgs, String) async throws -> ToolOutput

    init(_ name: String, effect: ToolEffect = .studio, _ description: String, _ parameters: LLMClient.JSONValue,
         title: @escaping @Sendable (ToolArgs) -> String,
         run: @escaping @Sendable (ToolArgs, String) async throws -> ToolOutput) {
        self.name = name
        self.effect = effect
        self.description = description
        self.parameters = parameters
        makePreview = { ToolPreview(kind: effect == .read ? .read : .run, title: title($0)) }
        body = run
    }

    func preview(_ args: ToolArgs, _ ctx: ToolContext) throws -> ToolPreview { makePreview(args) }

    func run(_ args: ToolArgs, _ ctx: ToolContext) async throws -> ToolOutput {
        // A worker's calls are "<its delegate call>/<call>", so step rows of different workers never share an id.
        let id = StudioActorScope.prefix + ctx.callID
        do {
            var out = try await StudioActorScope.$context.withValue(ctx) { try await body(args, id) }
            if await MainActor.run(body: { () -> Bool in
                guard let s = AppDelegate.model?.studio, s.reread else { return false }
                s.reread = false
                return true
            }) {
                out.text = StudioGate.rereadNote + "\n\n" + out.text
            }
            return out
        } catch is StudioSkipped {
            return ToolOutput(StudioGate.skippedNote)
        }
    }
}

/// One Studio agent reply's side: the app it drives, the controller showing its focus, and the graph helper sessions of
/// the workflows it edits (each workflow's edits are one undo step at the end).
@MainActor
package final class StudioSession {
    weak var app: AppModel?
    let studio: StudioController
    let vision: Bool
    private var helpers: [UUID: GraphHelperSession] = [:]
    /// The prompt tools' side: their checklist, drafts and verdicts in this reply, drafts behind the run sheet.
    package let prompts: StudioPromptHost

    package init(app: AppModel, vision: Bool) {
        self.app = app
        studio = app.studio
        self.vision = vision
        prompts = StudioPromptHost(app: app, studio: app.studio)
    }

    func appModel() throws -> AppModel {
        guard let app else { throw ToolError("AIStudio is closing") }
        return app
    }

    /// The reply ended: each workflow's edits become one undo step.
    package func finish() {
        for h in helpers.values { _ = h.commit() }
        helpers.removeAll()
    }

    // MARK: finding things

    /// The movie a call means: by title or id, else the one in front, else the only open one.
    func movie(_ name: String?) throws -> MovieDocument {
        let app = try appModel()
        if let name, !name.isEmpty {
            let q = name.lowercased()
            if let d = app.movies.first(where: { $0.id.uuidString.lowercased() == q || $0.movie.title.lowercased() == q }) { return d }
            if let m = app.movieSummaries.first(where: { $0.id.uuidString.lowercased() == q || $0.title.lowercased() == q })
                ?? app.movieSummaries.first(where: { $0.title.lowercased().contains(q) }) {
                app.moviesModel.openMovie(m.id)
                if let d = app.movies.first(where: { $0.id == m.id }) { return d }
            }
            throw ToolError("no movie called “\(name)”. Movies: \(app.movieSummaries.map(\.title).joined(separator: ", "))")
        }
        if let d = app.activeMovie { return d }
        if app.movies.count == 1 { return app.movies[0] }
        throw ToolError("say which movie (movie: its title); open: \(app.movies.map(\.movie.title).joined(separator: ", "))")
    }

    /// Shot `n` (1-based) of a movie.
    func shot(_ doc: MovieDocument, _ n: Int?) throws -> (Shot, Int) {
        guard let n else { throw ToolError("shot (its number, from 1) is missing") }
        guard n >= 1, n <= doc.movie.shots.count else { throw ToolError("there is no shot \(n): the movie has \(doc.movie.shots.count)") }
        let s = doc.movie.shots[n - 1]
        // Its card is on its sequence's pages: show that one when another is shown.
        if let q = doc.sequence, doc.movie.sequence(of: s) != q { doc.show(sequence: doc.movie.sequence(of: s)) }
        return (s, n)
    }

    func character(_ doc: MovieDocument, _ id: String?) throws -> MovieCharacter {
        guard let id, !id.isEmpty else { throw ToolError("character (its id or name) is missing") }
        let q = id.lowercased()
        guard let c = doc.movie.characters.first(where: { $0.id.lowercased() == q || $0.name.lowercased() == q }) else {
            throw ToolError("no character “\(id)”: \(doc.movie.characters.map { "\($0.id) (\($0.name))" }.joined(separator: ", "))")
        }
        return c
    }

    func cue(_ doc: MovieDocument, _ scene: String?) throws -> MusicCue {
        guard let scene, !scene.isEmpty else { throw ToolError("scene (its id) is missing") }
        guard let c = doc.movie.music.first(where: { $0.id == scene }) else {
            throw ToolError("no music cue for scene “\(scene)”: \(doc.movie.music.map(\.id).joined(separator: ", "))")
        }
        return c
    }

    /// Take `n` (1-based) of a list, else the chosen one.
    func take(_ takes: [Take], _ n: Int?, chosen: UUID?) throws -> Take {
        if let n {
            guard n >= 1, n <= takes.count else { throw ToolError("there is no take \(n): there are \(takes.count)") }
            return takes[n - 1]
        }
        if let t = takes.first(where: { $0.id == chosen }) ?? takes.last { return t }
        throw ToolError("there are no takes yet")
    }

    static func stage(_ s: String?) throws -> MovieStage {
        guard let s else { throw ToolError("stage is missing") }
        let k = s.lowercased()
        if k == "clips" { return .video }
        if k == "cast" || k == "sheets" { return .cast }
        guard let st = MovieStage(rawValue: k) else {
            throw ToolError("no stage “\(s)”: \(MovieStage.allCases.map(\.rawValue).joined(separator: ", "))")
        }
        return st
    }

    // MARK: where the app is

    package func state() throws -> String {
        let app = try appModel()
        var out: [String] = []
        let panel = SidebarPanel(rawValue: UserDefaults.standard.string(forKey: "sidebarPanel") ?? "") ?? .workflows
        let open = UserDefaults.standard.object(forKey: "sidebarOpen") as? Bool ?? true
        switch app.frontItem {
        case .movie:
            if let d = app.activeMovie { out.append("In front: the movie “\(d.movie.title)” on its \(d.stage.title) page.") }
        case .object3d:
            if let d = app.activeObject { out.append("In front: the 3D object “\(d.project.name)”.") }
        case .workflow:
            out.append("In front: the workflow “\(app.active.name)”.")
        case .chat:
            out.append("In front: the chat “\(app.activeChat?.title ?? "")”.")
        case .welcome:
            out.append("In front: the welcome page (start buttons and recent chats, movies and workflows); the workflow “\(app.active.name)” is open behind it.")
        }
        out.append("Sidebar: \(open ? panel.title + " panel" : "hidden").")
        out.append("Open workflows: " + app.tabs.map { "“\($0.name)”" }.joined(separator: ", ") + ".")
        if !app.movies.isEmpty { out.append("Open movies: " + app.movies.map { "“\($0.movie.title)”" }.joined(separator: ", ") + ".") }
        for d in app.movies {
            if let j = d.job {
                out.append("Movie “\(d.movie.title)” is working: \(j.title)\(j.progress.map { String(format: " (%.0f%%)", $0 * 100) } ?? "").")
            }
            if let g = d.pendingGate {
                out.append("Movie “\(d.movie.title)” shows a cost sheet: \(g.estimate.title), ≈ $\(String(format: "%.2f", g.estimate.lines.reduce(0) { $0 + $1.usd })) — the user decides.")
            }
            if let e = d.error { out.append("Movie “\(d.movie.title)” error: \(e)") }
        }
        for d in app.objects {
            let n = d.project.name
            if let j = d.job { out.append("3D object “\(n)” is working: \(j.title)" + (j.detail.isEmpty ? "" : " — \(j.detail)")) }
            if let g = d.pendingGate {
                out.append("3D object “\(n)” shows a cost sheet: \(g.estimate.title), ≈ $\(String(format: "%.2f", g.estimate.lines.reduce(0) { $0 + $1.usd })) — the user decides.")
            }
            if let e = d.error { out.append("3D object “\(n)” error: \(e)") }
        }
        let pending = app.queue.filter { !$0.isFinished }.count
        if pending > 0 { out.append("Workflow queue: \(pending) job(s) waiting or running.") }
        if let v = app.chatViewer { out.append("The viewer is open on \(v.titles?[safe: v.index] ?? "an item") (\(v.urls.count) items).") }
        if let d = app.activeMovie {
            out.append("\nThe movie:\n" + movieOverview(d))
        } else if let o = app.activeObject, app.frontItem == .object3d(o.id) {
            out.append("\nThe 3D object:\n" + Object3DTools.stateText(o))
        } else if app.workflowInFront {
            out.append("\nThe workflow:\n" + ((try? helper().getGraph()) ?? ""))
        }
        return out.joined(separator: "\n")
    }

    /// Shows the sequence `a` names (its number or id), when it names one.
    func selectSequence(_ doc: MovieDocument, _ a: ToolArgs) throws {
        guard let raw = a.string("sequence")?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else { return }
        doc.show(sequence: try namedSequence(doc, raw))
    }

    /// The sequence `raw` names (its number, id or title); nil for the whole film.
    func namedSequence(_ doc: MovieDocument, _ raw: String) throws -> String? {
        let qs = doc.movie.sequences
        if ["all", "film", "whole film"].contains(raw.lowercased()) { return nil }
        let q = Int(raw).flatMap { qs.indices.contains($0 - 1) ? qs[$0 - 1] : nil }
            ?? qs.first { $0.id == raw.lowercased() || $0.title.lowercased() == raw.lowercased() }
        guard let q else { throw ToolError("no sequence \(raw): this film has \(qs.count) (1…\(qs.count))") }
        return q.id
    }

    func movieOverview(_ d: MovieDocument) -> String {
        let m = d.movie
        var out = ["“\(m.title)” (\(m.aspect.title), about \(m.targetSeconds) s; spent $\(String(format: "%.2f", m.costSpent))"
                   + (m.budget.map { " of a $\(String(format: "%.2f", $0)) budget" } ?? "") + ")"]
        out.append("Stages: " + MovieStage.allCases.map { s in
            "\(s.rawValue) " + (d.isApproved(s) ? "approved" : d.isUnlocked(s) ? "open" : "locked")
        }.joined(separator: ", ") + (d.scopeTitle.map { " (per-sequence stages: \($0))" } ?? ""))
        if m.sequences.count > 1 {
            out.append("Sequences: " + m.sequences.enumerated().map { i, q in
                "\(i + 1). \(q.title) (act \(q.act), \(m.shots(inSequence: q.id).count) shots, at \(m.currentStage(in: q.id).rawValue))"
            }.joined(separator: "; "))
        }
        out.append("\(m.characters.count) characters, \(m.scenes.count) scenes, \(m.shots.count) shots; "
                   + "\(m.shots.filter { !$0.keyframes.isEmpty }.count) with keyframes, \(m.shots.filter { !$0.videos.isEmpty }.count) with clips.")
        return out.joined(separator: "\n")
    }

    // MARK: navigation

    package func open(_ a: ToolArgs, _ id: String) async throws -> String {
        let app = try appModel()
        let what = (a.string("what") ?? "").lowercased()
        let name = a.string("name")
        if let panel = SidebarPanel.allCases.first(where: { $0.rawValue == what || $0.title.lowercased() == what }) {
            try await studio.act(StudioStep(doing: "Opening the \(panel.title) panel", done: "Opened \(panel.title)",
                                            target: "sidebar-tab:\(panel.rawValue)"), at: .none, callID: id) {
                await studio.go(.panel(panel))
            }
            return "The \(panel.title) panel is open in the sidebar."
        }
        switch what {
        case "movie":
            let doc = try movie(name)
            try await studio.act(StudioStep(doing: "Opening “\(doc.movie.title)”", done: "Opened “\(doc.movie.title)”",
                                            target: "movie-row:\(doc.movie.title)"), at: .panel(.movies), callID: id) {
                app.moviesModel.openMovie(doc.id)
            }
            try selectSequence(doc, a)
            if let s = a.string("stage") {
                let stage = try Self.stage(s)
                guard doc.isUnlocked(stage) else { throw ToolError("the \(stage.title) page is locked until \(stage.previous?.title ?? "the stage before") is approved") }
                try await studio.act(StudioStep(doing: "Going to \(stage.title)", done: "Went to \(stage.title)",
                                                target: "movie-stage-\(stage.rawValue)"), at: .movie(doc.id, nil), callID: id) {
                    doc.stage = stage
                    await studio.settle("movie-view")
                }
            }
            return "“\(doc.movie.title)” is in front on its \(doc.stage.title) page.\n" + movieOverview(doc)
        case "workflow":
            guard let name, !name.isEmpty else { throw ToolError("name (the workflow's) is missing") }
            let q = name.lowercased()
            if let tab = app.tabs.first(where: { $0.name.lowercased() == q }) ?? app.tabs.first(where: { $0.name.lowercased().contains(q) }) {
                try await studio.act(StudioStep(doing: "Switching to “\(tab.name)”", done: "Switched to “\(tab.name)”",
                                                target: "graph-canvas"), at: .workflow(tab.id), callID: id) {}
                return "The workflow “\(tab.name)” is in front.\n" + ((try? helper().getGraph()) ?? "")
            }
            let all = app.workflowTree.allWorkflows
            guard let w = all.first(where: { $0.name.lowercased() == q }) ?? all.first(where: { $0.name.lowercased().contains(q) }) else {
                throw ToolError("no workflow called “\(name)”. Saved: \(all.map(\.name).joined(separator: ", ")); open: \(app.tabs.map(\.name).joined(separator: ", "))")
            }
            try await studio.act(StudioStep(doing: "Opening “\(w.name)”", done: "Opened “\(w.name)”",
                                            target: "workflow-row:\(w.name)"), at: .panel(.workflows), callID: id) {
                _ = app.open(w.url)
                await studio.settle("graph-canvas")
            }
            return "The workflow “\(w.name)” is open.\n" + ((try? helper().getGraph()) ?? "")
        case "object":
            guard let name, !name.isEmpty else { throw ToolError("name (the 3D object's) is missing") }
            app.objects3D.reloadObjects()
            let q = name.lowercased()
            var found: (id: UUID, name: String)?
            let open = app.objects.map { (id: $0.id, name: $0.project.name) }
            let saved = app.objectSummaries.map { (id: $0.id, name: $0.name) }
            for list in [open, saved] where found == nil {
                found = list.first { $0.name.lowercased() == q } ?? list.first { $0.name.lowercased().contains(q) }
            }
            guard let found else {
                let names = saved.map { "“\($0.name)”" }
                throw ToolError("no 3D object called “\(name)”. " + (names.isEmpty ? "There are none yet." : "Saved: \(names.joined(separator: ", "))."))
            }
            try await studio.act(StudioStep(doing: "Opening “\(found.name)”", done: "Opened “\(found.name)”",
                                            target: "object-row:\(found.name)"), at: .panel(.objects), callID: id) {
                app.objects3D.openObject3D(found.id)
            }
            await studio.go(.object3d(found.id), waitFor: "object3d-view")
            guard let doc = app.objects.first(where: { $0.id == found.id }) else {
                throw ToolError("Couldn't open the 3D object “\(found.name)”" + (app.lastError.map { ": \($0)" } ?? "."))
            }
            return "The 3D object “\(doc.project.name)” is in front.\n" + Object3DTools.stateText(doc)
        case "preset":
            guard let name, !name.isEmpty else { throw ToolError("name (the preset's name or id) is missing") }
            let q = name.lowercased()
            guard let p = app.presets.first(where: { $0.id.lowercased() == q || $0.name.lowercased() == q })
                ?? app.presets.first(where: { $0.name.lowercased().contains(q) }) else {
                throw ToolError("no preset “\(name)”: studio_list with what: presets lists them")
            }
            try await studio.act(StudioStep(doing: "Opening the preset “\(p.name)”", done: "Opened the preset “\(p.name)”",
                                            target: "sidebar-tab:presets"), at: .panel(.presets), callID: id) {
                _ = app.openPreset(p)
                await studio.settle("graph-canvas")
            }
            return "The preset “\(p.name)” is open as the workflow “\(app.active.name)”"
                + (p.needsServer == "gpu" ? " (it runs on the cloud GPU server)." : " (it runs on this Mac).")
                + "\n" + ((try? helper().getGraph()) ?? "")
        case "viewer":
            throw ToolError("open the viewer with look_at, which shows what it looks at")
        case "close_viewer":
            app.chatViewer = nil
            app.viewerResult = nil
            return "The viewer is closed."
        default:
            throw ToolError("what: one of \((SidebarPanel.allCases.map(\.rawValue) + ["movie", "workflow", "object", "preset", "close_viewer"]).joined(separator: ", "))")
        }
    }

    package func list(_ what: String) throws -> String {
        let app = try appModel()
        switch what.lowercased() {
        case "movies":
            app.moviesModel.reloadMovies()
            return app.movieSummaries.isEmpty ? "No movies yet." : app.movieSummaries.map {
                "- “\($0.title)”: \($0.shots) shots, at the \($0.stage.title) stage"
            }.joined(separator: "\n")
        case "objects":
            app.objects3D.reloadObjects()
            let front = app.frontItem
            return app.objectSummaries.isEmpty ? "No 3D objects yet." : app.objectSummaries.map { o in
                "- “\(o.name)”: \(o.versions) version(s)" + (app.objects.contains { $0.id == o.id } ? " (open)" : "")
                    + (front == .object3d(o.id) ? " (in front)" : "")
            }.joined(separator: "\n")
        case "workflows":
            let saved = app.workflowTree.allWorkflows.map { "- “\($0.name)” (saved)" }
            let open = app.tabs.map { "- “\($0.name)” (open\($0.id == app.activeTabID ? ", in front" : ""))" }
            return (open + saved).joined(separator: "\n")
        case "presets":
            return app.presets.sorted { ($0.category.rawValue, $0.order) < ($1.category.rawValue, $1.order) }.map {
                "- \($0.id): “\($0.name)” — \($0.category.title), \($0.modelName)\($0.needsServer == "gpu" ? ", cloud GPU" : ", this Mac"): \($0.summary)"
            }.joined(separator: "\n")
        case "servers", "gpus", "models":
            var out: [String] = []
            for c in app.connections.gpuServers {
                guard case .gpuOnline(let info)? = app.connections.status[c.id] else { out.append("- \(c.name): offline"); continue }
                out.append("- \(c.name) (GPU server, \(info.parallelJobs ?? 1) jobs at once per model):")
                for t in info.tasks {
                    let price = t.pricePerSecond.map { String(format: "$%.5f/s", $0) } ?? "price unknown"
                    out.append("  - \(t.id): \(t.title) (\(t.kind)) on \(t.gpu), \(price)\(t.installed ? "" : ", not installed")")
                }
            }
            if out.isEmpty { out.append("No GPU servers: add one in the Servers panel.") }
            return out.joined(separator: "\n")
        default:
            throw ToolError("what: movies, workflows, objects, presets or servers")
        }
    }

    // MARK: movies

    func movieCreate(_ a: ToolArgs, _ id: String) async throws -> String {
        let app = try appModel()
        let idea = try a.required("idea")
        let doc = try await studio.act(StudioStep(doing: "Making a new movie", done: "Made a new movie", target: "movies-new"),
                                       at: .panel(.movies), callID: id) { app.moviesModel.newMovie() }
        if let t = a.string("title"), !t.isEmpty { doc.movie.title = t }
        if let s = a.string("style"), !s.isEmpty { doc.movie.style = s }
        if let asp = a.string("aspect"), let v = MovieAspect.allCases.first(where: { $0.rawValue == asp || $0.title.lowercased() == asp.lowercased() }) {
            doc.movie.aspect = v
        }
        if let secs = a.int("seconds"), secs > 0 { doc.movie.targetSeconds = min(secs, MovieProject.maxTargetSeconds) }
        doc.stage = .idea
        try await studio.act(StudioStep(doing: "Typing the idea", done: "Typed the idea", target: "movie-idea"),
                             at: .movie(doc.id, .idea), callID: id) {
            await studio.type(idea) { doc.movie.idea = $0 }
        }
        app.moviesModel.saveMovie(doc)
        return "Made the movie “\(doc.movie.title)” (id \(doc.id.uuidString)) with the idea filled in. Next: movie_run with stage script writes the script (after the user approves its cost)."
    }

    func movieGet(_ a: ToolArgs) throws -> String {
        let doc = try movie(a.string("movie"))
        try selectSequence(doc, a)
        let m = doc.movie
        func takes(_ ts: [Take], _ chosen: UUID?) -> String {
            ts.isEmpty ? "no takes" : "\(ts.count) take(s)" + (ts.firstIndex { $0.id == chosen }.map { ", take \($0 + 1) chosen" } ?? ", none chosen")
        }
        switch (a.string("part") ?? "overview").lowercased() {
        case "overview":
            return movieOverview(doc) + "\nIdea: \(m.idea)\nStyle: \(m.style)"
        case "story", "outline", "bible":
            var out = ["Title: \(m.title)", "Logline: \(m.logline)", "Premise: \(m.premise)", "Tone: \(m.tone)",
                       "Main theme: \(m.theme)", "Characters:"]
            out += m.characters.map {
                "- \($0.id): \($0.name)\($0.isNarrator ? " (narrator)" : "") — role \($0.role); wants: \($0.goal); flaw: \($0.flaw); "
                    + "arc: \($0.arc); relationships: \($0.relationships); look: \($0.look); voice: \($0.voice)"
            }
            out.append("Places:")
            out += m.locations.map { "- \($0.id): \($0.name) — \($0.look)" }
            let secs = MoviePlanner.sceneSeconds(for: m)
            for (i, q) in m.sequences.enumerated() {
                out.append("Sequence \(i + 1) (act \(q.act)): \(q.title) — \(q.summary)")
                out += m.scenes(inSequence: q.id).map {
                    "  scene \($0.id): \($0.heading) at \($0.location), \(Int(secs[$0.id] ?? 0)) s, with \($0.characters.joined(separator: ", ")) — beat: \($0.beat)"
                }
            }
            return out.joined(separator: "\n")
        case "script":
            var out = ["Title: \(m.title)", "Logline: \(m.logline)", "Characters:"]
            out += m.characters.map { "- \($0.id): \($0.name) — \($0.look)" }
            for s in m.scenes {
                if let q = m.sequences.first(where: { $0.id == s.sequence }), m.scenes.first(where: { $0.sequence == q.id })?.id == s.id,
                   let notes = m.critiqueNotes[q.id], !notes.isEmpty {
                    out.append("Editor's notes on \(q.title): \(notes)")
                }
                out.append("Scene \(s.id): \(s.heading) — \(s.summary) (mood: \(s.mood))\(s.isWritten ? "" : " — not written yet")")
                if !s.action.isEmpty { out.append("  Action: \(s.action)") }
                out += s.dialogue.map { "  \($0.character): “\($0.text)” \($0.delivery.isEmpty ? "" : "(\($0.delivery))")" }
            }
            return out.joined(separator: "\n")
        case "shots", "keyframes", "clips", "video", "sound", "voices", "lines":
            return m.shots.enumerated().map { i, s in
                var l = ["Shot \(i + 1) (scene \(s.scene), \(String(format: "%.1f", s.duration)) s, \(s.framing), camera \(s.camera); characters: \(s.characters.joined(separator: ", ")))"]
                l.append("  keyframe prompt: \(s.keyframePrompt)")
                l.append("  motion prompt: \(s.motionPrompt)")
                if !s.sfx.isEmpty { l.append("  sound effects: \(s.sfx)") }
                for (k, d) in s.dialogue.enumerated() {
                    l.append("  line \(k + 1): \(d.character): “\(d.text)” — \(takes(d.takes, d.selectedTake))")
                }
                l.append("  keyframes: \(takes(s.keyframes, s.selectedKeyframe)); clips: \(takes(s.videos, s.selectedVideo)); effects: \(takes(s.sounds, s.selectedSound))")
                return l.joined(separator: "\n")
            }.joined(separator: "\n")
        case "cast":
            return m.characters.map {
                "- \($0.id): \($0.name). Look: \($0.look). Voice: \($0.voice). Sheets: \(takes($0.sheets, $0.selectedSheet)); voice samples: \(takes($0.voiceSamples, $0.selectedVoiceSample))"
            }.joined(separator: "\n")
        case "music":
            return m.music.map { "- scene \($0.id): \($0.prompt) — \(takes($0.takes, $0.selected))" }.joined(separator: "\n")
        default:
            throw ToolError("part: overview, story, script, shots, cast or music")
        }
    }

    /// The page and control a movie field is on, the stage its change un-approves, and how to read and write it.
    struct Field {
        var page: MovieStage
        var target: String
        var reopens: MovieStage?
        var label: String
        var get: @MainActor () -> String
        var set: @MainActor (String) -> Void
    }

    func field(_ doc: MovieDocument, _ a: ToolArgs) throws -> Field {
        let name = (a.string("field") ?? "").lowercased()
        func shotField(_ kp: WritableKeyPath<Shot, String>, page: MovieStage, target: String, reopens: MovieStage, what: String) throws -> Field {
            let (s, n) = try shot(doc, a.int("shot"))
            let sid = s.id
            func index() -> Int? { doc.movie.shots.firstIndex { $0.id == sid } }
            return Field(page: page, target: "\(target):\(sid.uuidString)", reopens: reopens, label: "shot \(n)'s \(what)",
                         get: { index().map { doc.movie.shots[$0][keyPath: kp] } ?? "" },
                         set: { v in if let i = index() { doc.movie.shots[i][keyPath: kp] = v } })
        }
        func characterField(_ kp: WritableKeyPath<MovieCharacter, String>, page: MovieStage, target: String, reopens: MovieStage, what: String) throws -> Field {
            let c = try character(doc, a.string("character"))
            let cid = c.id
            func index() -> Int? { doc.movie.characters.firstIndex { $0.id == cid } }
            return Field(page: page, target: "\(target):\(cid)", reopens: reopens, label: "\(c.name)'s \(what)",
                         get: { index().map { doc.movie.characters[$0][keyPath: kp] } ?? "" },
                         set: { v in if let i = index() { doc.movie.characters[i][keyPath: kp] = v } })
        }
        func movieField(_ kp: WritableKeyPath<MovieProject, String>, page: MovieStage, target: String, reopens: MovieStage?, what: String) -> Field {
            Field(page: page, target: target, reopens: reopens, label: "the \(what)",
                  get: { doc.movie[keyPath: kp] }, set: { doc.movie[keyPath: kp] = $0 })
        }
        switch name {
        case "title": return movieField(\.title, page: .idea, target: "movie-idea", reopens: nil, what: "title")
        case "idea": return movieField(\.idea, page: .idea, target: "movie-idea", reopens: .story, what: "idea")
        case "style": return movieField(\.style, page: .idea, target: "movie-idea", reopens: .story, what: "style")
        case "logline": return movieField(\.logline, page: .script, target: "movie-view", reopens: .script, what: "logline")
        case "premise": return movieField(\.premise, page: .story, target: "movie-premise", reopens: .story, what: "premise")
        case "tone": return movieField(\.tone, page: .story, target: "movie-view", reopens: .story, what: "tone")
        case "theme": return movieField(\.theme, page: .story, target: "movie-view", reopens: .story, what: "main theme")
        case "goal": return try characterField(\.goal, page: .story, target: "movie-character-bible", reopens: .story, what: "goal")
        case "flaw": return try characterField(\.flaw, page: .story, target: "movie-character-bible", reopens: .story, what: "flaw")
        case "arc": return try characterField(\.arc, page: .story, target: "movie-character-bible", reopens: .story, what: "arc")
        case "beat":
            guard let sid = a.string("scene"), let scene = doc.movie.scenes.first(where: { $0.id == sid }) else {
                throw ToolError("scene (its id, as movie_get story lists them) is missing or unknown")
            }
            let id = scene.id
            func index() -> Int? { doc.movie.scenes.firstIndex { $0.id == id } }
            return Field(page: .story, target: "movie-outline", reopens: .story, label: "scene \(id)'s beat",
                         get: { index().map { doc.movie.scenes[$0].beat } ?? "" },
                         set: { v in if let i = index() { doc.movie.scenes[i].beat = v } })
        case "location_look", "place_look":
            let ref = (a.string("location") ?? "").lowercased()
            guard let l = doc.movie.locations.first(where: { $0.id == ref || $0.name.lowercased() == ref }) else {
                throw ToolError("location (a place's id or name) is missing or unknown")
            }
            let id = l.id
            func index() -> Int? { doc.movie.locations.firstIndex { $0.id == id } }
            return Field(page: .story, target: "movie-view", reopens: .story, label: "\(l.name)'s look",
                         get: { index().map { doc.movie.locations[$0].look } ?? "" },
                         set: { v in if let i = index() { doc.movie.locations[i].look = v } })
        case "keyframe_prompt": return try shotField(\.keyframePrompt, page: .keyframes, target: "movie-keyframe", reopens: .keyframes, what: "keyframe prompt")
        case "motion_prompt": return try shotField(\.motionPrompt, page: .video, target: "movie-clip", reopens: .video, what: "motion prompt")
        case "sfx", "effects": return try shotField(\.sfx, page: .sound, target: "movie-effects", reopens: .sound, what: "sound effects")
        case "look": return try characterField(\.look, page: .cast, target: "movie-cast", reopens: .cast, what: "look")
        case "voice": return try characterField(\.voice, page: .voices, target: "movie-voice", reopens: .voices, what: "voice")
        case "music_prompt":
            let c = try cue(doc, a.string("scene"))
            let cid = c.id
            func index() -> Int? { doc.movie.music.firstIndex { $0.id == cid } }
            return Field(page: .sound, target: "movie-music:\(cid)", reopens: .sound, label: "scene \(cid)'s music prompt",
                         get: { index().map { doc.movie.music[$0].prompt } ?? "" },
                         set: { v in if let i = index() { doc.movie.music[i].prompt = v } })
        case "line":
            let (s, n) = try shot(doc, a.int("shot"))
            let k = (a.int("line") ?? 1) - 1
            guard k >= 0, k < s.dialogue.count else { throw ToolError("shot \(n) has \(s.dialogue.count) line(s)") }
            let sid = s.id
            func index() -> Int? { doc.movie.shots.firstIndex { $0.id == sid } }
            return Field(page: .voices, target: "movie-lines:\(sid.uuidString)", reopens: .voices, label: "shot \(n)'s line \(k + 1)",
                         get: { index().flatMap { i in doc.movie.shots[i].dialogue[safe: k]?.text } ?? "" },
                         set: { v in if let i = index(), k < doc.movie.shots[i].dialogue.count { doc.movie.shots[i].dialogue[k].text = v } })
        default:
            throw ToolError("field: title, idea, style, logline, premise, tone, theme, goal, flaw, arc, beat, location_look, keyframe_prompt, motion_prompt, sfx, look, voice, music_prompt or line")
        }
    }

    func movieEdit(_ a: ToolArgs, _ id: String) async throws -> String {
        let doc = try movie(a.string("movie"))
        let value = try a.required("value")
        let f = try field(doc, a)
        guard doc.isUnlocked(f.page) || f.page == .idea else {
            throw ToolError("the \(f.page.title) page is locked until the stage before it is approved")
        }
        guard !doc.isBusy else { throw ToolError("the movie is busy (\(doc.job?.title ?? "working")): wait for it to finish") }
        let old = f.get()
        let approvedBefore = doc.movie.approvalKeys
        try await studio.act(StudioStep(doing: "Typing \(f.label)", done: "Typed \(f.label)", target: f.target),
                             at: .movie(doc.id, f.page), callID: id) {
            await studio.type(value) { f.set($0) }
        }
        if let r = f.reopens, doc.isApproved(r) { doc.reopen(r) }
        let after = doc.movie.approvalKeys
        let undone = MovieStage.allCases.filter { s in
            approvedBefore.contains { $0 == s.rawValue || $0.hasPrefix(s.rawValue + "@") }
                && !after.contains { $0 == s.rawValue || $0.hasPrefix(s.rawValue + "@") }
        }
        let set = f.set, reopen = f.reopens
        studio.reverts[id] = StudioRevert(title: "Put back \(f.label)") { [weak doc] in
            set(old)
            if let doc, let reopen, doc.isApproved(reopen) { doc.reopen(reopen) }
        }
        try appModel().moviesModel.saveMovie(doc)
        return "Set \(f.label)." + (undone.isEmpty ? "" : " That took back the approval of: \(undone.map(\.title).joined(separator: ", ")) (approve them again when done).")
    }

    /// What `movie_run` starts: the request function, the page, its button, and how to count what it made.
    func work(_ doc: MovieDocument, _ a: ToolArgs) throws -> (label: String, page: MovieStage, target: String, start: @MainActor () -> Void, count: @MainActor () -> Int) {
        let app = try appModel()
        let what = (a.string("work") ?? a.string("stage") ?? "").lowercased()
        let shots = try (a.raw["shots"] as? [Any])?.compactMap { ($0 as? Int) ?? Int("\($0)") }.map { try shot(doc, $0).0.id }
        let chars = try (a.raw["characters"] as? [Any])?.map { try character(doc, "\($0)").id }
        let scenes = (a.raw["scenes"] as? [Any])?.map { "\($0)" }
        let m = { doc.movie }
        switch what {
        case "story", "outline":
            return ("the story", .idea, "movie-write-story", { app.moviesModel.requestStory(doc) }, { m().scenes.count })
        case "script", "scenes":
            return ("the script", .script, "movie-write-script", { app.moviesModel.requestScript(doc, scenes: scenes) },
                    { m().scenes.filter(\.isWritten).count })
        case "shots":
            return ("the shot list", .shots, "movie-write-shots", { app.moviesModel.requestShots(doc, scenes: scenes) }, { m().shots.count })
        case "cast", "sheets":
            // Qwen's mode for the pictures: fast (Lightning) for iterating, quality for the full models.
            let mode = a.string("mode")?.lowercased()
            if let mode, mode != "fast", mode != "quality" { throw ToolError("mode: fast or quality") }
            return ("character sheets and plates of places", .cast, "movie-make-sheets",
                    {
                        if let mode, doc.movie.fastPictures != (mode == "fast") {
                            doc.movie.fastPictures = mode == "fast"
                            app.moviesModel.saveMovie(doc)
                        }
                        app.moviesModel.requestSheets(doc, characters: chars)
                    },
                    { m().characters.reduce(0) { $0 + $1.sheets.count } + m().locations.reduce(0) { $0 + $1.plates.count } })
        case "keyframes":
            let mode = a.string("mode")?.lowercased()
            if let mode, mode != "fast", mode != "quality" { throw ToolError("mode: fast or quality") }
            return ("keyframes", .keyframes, "movie-make-keyframes", {
                if let mode, doc.movie.fastPictures != (mode == "fast") {
                    doc.movie.fastPictures = mode == "fast"
                    app.moviesModel.saveMovie(doc)
                }
                app.moviesModel.requestKeyframes(doc, shots: shots)
            }, { m().shots.reduce(0) { $0 + $1.keyframes.count } })
        case "voices", "voice_samples":
            return ("voice samples", .voices, "movie-make-voices", { app.moviesModel.requestVoiceSamples(doc, characters: chars) },
                    { m().characters.reduce(0) { $0 + $1.voiceSamples.count } })
        case "lines":
            return ("spoken lines", .voices, "movie-speak-lines", { app.moviesModel.requestLines(doc, shots: shots) },
                    { m().shots.reduce(0) { $0 + $1.dialogue.reduce(0) { $0 + $1.takes.count } } })
        case "clips", "video":
            // The clips' mode (Wan 2.2 or MiniMax H3): fast for iterating, quality for the final render (kept in the
            // movie, like the switch).
            let mode = a.string("mode")?.lowercased()
            if let mode, mode != "fast", mode != "quality" { throw ToolError("mode: fast or quality") }
            return ("clips", .video, "movie-make-clips", {
                if let mode, doc.movie.fastClips != (mode == "fast") {
                    doc.movie.fastClips = mode == "fast"
                    app.moviesModel.saveMovie(doc)
                }
                app.moviesModel.requestClips(doc, shots: shots)
            }, { m().shots.reduce(0) { $0 + $1.videos.count } })
        case "final", "final_render":
            return ("the final render of the chosen clips in Quality", .video, "movie-final-render",
                    { app.moviesModel.requestFinalRender(doc) }, { m().shots.reduce(0) { $0 + $1.videos.count } })
        case "effects", "sfx":
            return ("sound effects", .sound, "movie-make-effects", { app.moviesModel.requestEffects(doc, shots: shots) },
                    { m().shots.reduce(0) { $0 + $1.sounds.count } })
        case "music":
            return ("music", .sound, "movie-make-music", { app.moviesModel.requestMusic(doc, scenes: scenes) },
                    { m().music.reduce(0) { $0 + $1.takes.count } })
        default:
            throw ToolError("work: story, script, shots, cast, keyframes, voices, lines, clips, final, effects or music")
        }
    }

    /// Starts a stage's work, waits for the user's answer on the cost sheet, then for the work to finish.
    func movieRun(_ a: ToolArgs, _ id: String) async throws -> String {
        let doc = try movie(a.string("movie"))
        try selectSequence(doc, a)
        let w = try work(doc, a)
        guard doc.isUnlocked(w.page) || w.page == .idea else {
            throw ToolError("the \(w.page.title) page is locked until the stage before it is approved")
        }
        // One job per movie: another actor's (or the user's) run first.
        let turn = "movie:\(doc.id)"
        try await studio.lock(turn, caption: studio.actorPrefix + "Waiting for “\(doc.movie.title)” to be free")
        defer { studio.unlock(turn) }
        while doc.isBusy || doc.pendingGate != nil {
            let c = studio.actorPrefix + "Waiting for \(doc.job?.title.lowercased() ?? "the cost sheet") to finish"
            if studio.caption != c { studio.caption = c }
            try await Task.sleep(for: .milliseconds(300))
        }
        // One cost sheet on screen at a time, and its page stays in front until the user answers.
        try await studio.lock("sheet", caption: studio.actorPrefix + "Waiting for another cost sheet")
        var sheetHeld = true
        defer { if sheetHeld { studio.unlock("sheet"); studio.releaseScreen() } }
        try await studio.holdScreen(.movie(doc.id, w.page))
        let before = w.count()
        let spent = doc.movie.costSpent
        let started = Date()
        // Whether the cost sheet came up (it may come and go while the pointer still holds on the button).
        final class Seen { var gate = false; var estimate: CostGate? }
        let seen = Seen()
        let watcher = Task { @MainActor in
            while !Task.isCancelled {
                if let g = doc.pendingGate { seen.gate = true; seen.estimate = g }
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
        defer { watcher.cancel() }
        try await studio.act(StudioStep(doing: "Starting \(w.label)", done: "Made \(w.label)", target: w.target),
                             at: .movie(doc.id, w.page), callID: id) {
            doc.error = nil
            w.start()
            if let g = doc.pendingGate { seen.gate = true; seen.estimate = g }
        }
        do {
            // The cost check, then the sheet.
            let deadline = Date().addingTimeInterval(90)
            while doc.pendingGate == nil, doc.job != nil, doc.job?.title == "Checking the cost…", Date() < deadline {
                try await Task.sleep(for: .milliseconds(200))
            }
            if doc.job == nil, doc.pendingGate == nil {
                try await Task.sleep(for: .milliseconds(300))
            }
            if doc.pendingGate != nil || seen.gate {
                let usd = (doc.pendingGate ?? seen.estimate)?.estimate.lines.reduce(0) { $0 + $1.usd } ?? 0
                studio.waitingOnUser = studio.actorPrefix + String(format: "\(w.label.prefix(1).uppercased() + w.label.dropFirst()) ≈ $%.2f: waiting for you to press Run", usd)
                await studio.point(at: "movie-gate-run", fallback: "movie-cost-gate", caption: studio.waitingOnUser ?? "")
                defer { studio.waitingOnUser = nil }
                while doc.pendingGate != nil { try await Task.sleep(for: .milliseconds(200)) }
                try await Task.sleep(for: .milliseconds(400))
                if doc.job == nil, w.count() == before {
                    return String(format: "The user cancelled \(w.label) on the cost sheet (it estimated ≈ $%.2f). Nothing was made; ask them how to go on.", usd)
                }
            } else if doc.job == nil, w.count() == before {
                return doc.error.map { "It didn't start: \($0)" } ?? "Nothing new to make for \(w.label): it's all there already (pass shots, characters or scenes to retake some)."
            }
            studio.unlock("sheet")
            studio.releaseScreen()
            sheetHeld = false
            // The work.
            while let job = doc.job {
                let caption = job.title + (job.progress.map { String(format: " · %.0f%%", $0 * 100) } ?? "")
                if studio.caption != caption { studio.caption = caption }
                try await Task.sleep(for: .milliseconds(400))
            }
        } catch {
            if doc.pendingGate != nil { doc.pendingGate = nil }
            if doc.job != nil { try appModel().moviesModel.stopMovieJob(doc) }
            throw error
        }
        let made = w.count() - before
        var out = "Finished \(w.label) in \(Int(Date().timeIntervalSince(started))) s: \(made) new."
        let cost = doc.movie.costSpent - spent
        if cost > 0 {
            out += String(format: " It cost ≈ $%.2f.", cost)
            studio.current.spent += cost
        }
        if let e = doc.error { out += " Error: \(e)" }
        out += " Check what was made with look_at (images and clips) before going on."
        return out
    }

    func chooseTake(_ a: ToolArgs, _ id: String) async throws -> String {
        let app = try appModel()
        let doc = try movie(a.string("movie"))
        let n = a.int("take")
        guard let n else { throw ToolError("take (its number, from 1) is missing") }
        switch (a.string("kind") ?? "").lowercased() {
        case "keyframe":
            let (s, k) = try shot(doc, a.int("shot"))
            let t = try take(s.keyframes, n, chosen: nil)
            try await studio.act(StudioStep(doing: "Choosing shot \(k)'s keyframe \(n)", done: "Chose shot \(k)'s keyframe \(n)",
                                            target: "movie-keyframe:\(s.id.uuidString)"), at: .movie(doc.id, .keyframes), callID: id) {
                app.moviesModel.selectKeyframe(doc, shot: s.id, take: t.id)
            }
        case "clip":
            let (s, k) = try shot(doc, a.int("shot"))
            let t = try take(s.videos, n, chosen: nil)
            try await studio.act(StudioStep(doing: "Choosing shot \(k)'s clip \(n)", done: "Chose shot \(k)'s clip \(n)",
                                            target: "movie-clip:\(s.id.uuidString)"), at: .movie(doc.id, .video), callID: id) {
                app.moviesModel.selectClip(doc, shot: s.id, take: t.id)
            }
        case "effects":
            let (s, k) = try shot(doc, a.int("shot"))
            let t = try take(s.sounds, n, chosen: nil)
            try await studio.act(StudioStep(doing: "Choosing shot \(k)'s effects take \(n)", done: "Chose shot \(k)'s effects take \(n)",
                                            target: "movie-effects:\(s.id.uuidString)"), at: .movie(doc.id, .sound), callID: id) {
                app.moviesModel.selectSound(doc, shot: s.id, take: t.id)
            }
        case "line":
            let (s, k) = try shot(doc, a.int("shot"))
            let li = (a.int("line") ?? 1) - 1
            guard let line = s.dialogue[safe: li] else { throw ToolError("shot \(k) has \(s.dialogue.count) line(s)") }
            let t = try take(line.takes, n, chosen: nil)
            try await studio.act(StudioStep(doing: "Choosing shot \(k)'s line \(li + 1) take \(n)", done: "Chose shot \(k)'s line \(li + 1) take \(n)",
                                            target: "movie-lines:\(s.id.uuidString)"), at: .movie(doc.id, .voices), callID: id) {
                app.moviesModel.selectLine(doc, shot: s.id, line: line.id, take: t.id)
            }
        case "sheet":
            let c = try character(doc, a.string("character"))
            let t = try take(c.sheets, n, chosen: nil)
            try await studio.act(StudioStep(doing: "Choosing \(c.name)'s sheet \(n)", done: "Chose \(c.name)'s sheet \(n)",
                                            target: "movie-cast:\(c.id)"), at: .movie(doc.id, .cast), callID: id) {
                app.moviesModel.selectSheet(doc, character: c.id, take: t.id)
            }
        case "voice":
            let c = try character(doc, a.string("character"))
            let t = try take(c.voiceSamples, n, chosen: nil)
            try await studio.act(StudioStep(doing: "Choosing \(c.name)'s voice sample \(n)", done: "Chose \(c.name)'s voice sample \(n)",
                                            target: "movie-voice:\(c.id)"), at: .movie(doc.id, .voices), callID: id) {
                app.moviesModel.selectVoiceSample(doc, character: c.id, take: t.id)
            }
        case "music":
            let c = try cue(doc, a.string("scene"))
            let t = try take(c.takes, n, chosen: nil)
            try await studio.act(StudioStep(doing: "Choosing scene \(c.id)'s music take \(n)", done: "Chose scene \(c.id)'s music take \(n)",
                                            target: "movie-music:\(c.id)"), at: .movie(doc.id, .sound), callID: id) {
                app.moviesModel.selectMusic(doc, scene: c.id, take: t.id)
            }
        default:
            throw ToolError("kind: keyframe, clip, effects, line, sheet, voice or music")
        }
        app.moviesModel.saveMovie(doc)
        return "Chosen. (Choosing a take can take back the approval of later stages; movie_get overview shows them.)"
    }

    static let approveTargets: [MovieStage: String] = [
        .story: "movie-approve-story", .script: "movie-approve-script", .shots: "movie-approve-shots", .cast: "movie-approve-cast",
        .keyframes: "movie-approve-keyframes", .voices: "movie-approve-voices", .video: "movie-approve-clips",
        .sound: "movie-approve-sound", .edit: "movie-export",
    ]

    func approve(_ a: ToolArgs, _ id: String) async throws -> String {
        let doc = try movie(a.string("movie"))
        let stage = try Self.stage(a.string("stage"))
        try selectSequence(doc, a)
        guard doc.isUnlocked(stage) else { throw ToolError("\(stage.title) is locked: approve \(stage.requires.map(\.title).joined(separator: " and ")) first") }
        guard !doc.isBusy else { throw ToolError("the movie is busy: wait for it to finish") }
        if stage == .edit && !doc.movie.editIsApprovable {
            throw ToolError("the edit can be approved once every sequence's sound is")
        }
        let scope = doc.scope(stage)
        try await studio.act(StudioStep(doing: "Approving \(stage.title)", done: "Approved \(stage.title)", target: Self.approveTargets[stage]),
                             at: .movie(doc.id, stage), callID: id) {
            doc.approve(stage)
        }
        studio.reverts[id] = StudioRevert(title: "Take back the approval") { [weak doc] in doc?.movie.unapprove(stage, in: scope) }
        try appModel().moviesModel.saveMovie(doc)
        return "\(stage.title) is approved" + (doc.scopeTitle.map { " for \($0)" } ?? "") + "; the next page is unlocked."
    }

    func deleteTake(_ a: ToolArgs, _ id: String) async throws -> String {
        let app = try appModel()
        let doc = try movie(a.string("movie"))
        let n = a.int("take")
        guard n != nil else { throw ToolError("take (its number) is missing") }
        switch (a.string("kind") ?? "").lowercased() {
        case "keyframe":
            let (s, k) = try shot(doc, a.int("shot"))
            let t = try take(s.keyframes, n, chosen: nil)
            try await studio.act(StudioStep(doing: "Deleting shot \(k)'s keyframe \(n!)", done: "Deleted shot \(k)'s keyframe \(n!)",
                                            target: "movie-keyframe:\(s.id.uuidString)"), at: .movie(doc.id, .keyframes), callID: id) {
                app.moviesModel.deleteTake(doc, shot: s.id, take: t.id)
            }
        case "clip":
            let (s, k) = try shot(doc, a.int("shot"))
            let t = try take(s.videos, n, chosen: nil)
            try await studio.act(StudioStep(doing: "Deleting shot \(k)'s clip \(n!)", done: "Deleted shot \(k)'s clip \(n!)",
                                            target: "movie-clip:\(s.id.uuidString)"), at: .movie(doc.id, .video), callID: id) {
                app.moviesModel.deleteTake(doc, shot: s.id, take: t.id)
            }
        case "sheet":
            let c = try character(doc, a.string("character"))
            let t = try take(c.sheets, n, chosen: nil)
            try await studio.act(StudioStep(doing: "Deleting \(c.name)'s sheet \(n!)", done: "Deleted \(c.name)'s sheet \(n!)",
                                            target: "movie-cast:\(c.id)"), at: .movie(doc.id, .cast), callID: id) {
                app.moviesModel.deleteTake(doc, character: c.id, take: t.id)
            }
        case "effects":
            let (s, k) = try shot(doc, a.int("shot"))
            let t = try take(s.sounds, n, chosen: nil)
            try await studio.act(StudioStep(doing: "Deleting shot \(k)'s effects take \(n!)", done: "Deleted shot \(k)'s effects take \(n!)",
                                            target: "movie-effects:\(s.id.uuidString)"), at: .movie(doc.id, .sound), callID: id) {
                app.moviesModel.deleteSoundTake(doc, take: t.id)
            }
        default:
            throw ToolError("kind: keyframe, clip, sheet or effects")
        }
        app.moviesModel.saveMovie(doc)
        return "Deleted (its file went to the Trash)."
    }

    func export(_ a: ToolArgs, _ id: String) async throws -> String {
        let app = try appModel()
        let doc = try movie(a.string("movie"))
        guard !doc.isBusy else { throw ToolError("the movie is busy: wait for it to finish") }
        let folder = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Movies")
        let raw = a.string("sequence")?.trimmingCharacters(in: .whitespaces) ?? ""
        let sequence = raw.isEmpty ? nil : try namedSequence(doc, raw)
        if let sequence, !doc.movie.shots(inSequence: sequence).contains(where: { $0.selectedVideoTake != nil }) {
            throw ToolError("that sequence has no clips yet")
        }
        let resolution = (a.string("resolution") ?? "").lowercased()
        guard ["", "default", "4k"].contains(resolution) else { throw ToolError("resolution: 4k, or leave it out for the clips' own size") }
        let fourK = resolution == "4k"
        let mode = (a.string("mode") ?? "fast").lowercased()
        guard mode == "fast" || mode == "quality" else { throw ToolError("mode: fast or quality (with resolution 4k)") }
        let name = a.string("name").flatMap { $0.isEmpty ? nil : $0 }
            ?? String(app.moviesModel.exportName(doc, sequence: sequence, fourK: fourK).dropLast(4))
        let url = StudioFiles.unused(name, ext: "mp4", in: folder) { FileManager.default.fileExists(atPath: $0.path) }
        let what = sequence == nil ? "the film" : "the sequence"
        if fourK {
            return try await export4K(doc, to: url, sequence: sequence, fast: mode == "fast", what: what, id)
        }
        let made = try await studio.act(StudioStep(doing: "Exporting \(what)", done: "Exported \(what)",
                                                   target: sequence == nil ? "movie-export" : "movie-export-sequence"),
                                        at: .movie(doc.id, .edit), callID: id) {
            await app.moviesModel.exportMovie(doc, to: url, sequence: sequence)
        }
        guard let made else { return "The export failed: \(doc.error ?? "unknown error")" }
        return "Exported to \(made.path) (a new file; nothing was overwritten)."
    }

    /// A 4K export: the clips without a SeedVR2 copy are upscaled first, after the movie's cost sheet, which only the
    /// user can answer (pressing Run, or Cancel: then nothing is exported). Then the film is composed (HEVC).
    private func export4K(_ doc: MovieDocument, to url: URL, sequence: String?, fast: Bool, what: String, _ id: String) async throws -> String {
        let app = try appModel()
        let spent = doc.movie.costSpent
        let started = Date()
        try await studio.lock("sheet", caption: studio.actorPrefix + "Waiting for another cost sheet")
        var sheetHeld = true
        defer { if sheetHeld { studio.unlock("sheet"); studio.releaseScreen() } }
        try await studio.holdScreen(.movie(doc.id, .edit))
        final class Done { var made: URL?; var finished = false }
        let done = Done()
        let work = Task { @MainActor in
            done.made = await app.moviesModel.exportMovie(doc, to: url, codec: .hevc, sequence: sequence, fourK: true, fourKFast: fast)
            done.finished = true
        }
        do {
            try await studio.act(StudioStep(doing: "Exporting \(what) in 4K", done: "Started the 4K export of \(what)",
                                            target: "movie-export-4k"), at: .movie(doc.id, .edit), callID: id) {}
            // The cost check, then the sheet (none when every clip already has its 4K copy).
            while doc.pendingGate == nil, !done.finished {
                try await Task.sleep(for: .milliseconds(100))
            }
            if let gate = doc.pendingGate {
                let usd = gate.estimate.lines.reduce(0) { $0 + $1.usd }
                studio.waitingOnUser = studio.actorPrefix + String(format: "4K export ≈ $%.2f: waiting for you to press Run", usd)
                await studio.point(at: "movie-gate-run", fallback: "movie-cost-gate", caption: studio.waitingOnUser ?? "")
                defer { studio.waitingOnUser = nil }
                while doc.pendingGate != nil { try await Task.sleep(for: .milliseconds(200)) }
            }
            studio.unlock("sheet")
            studio.releaseScreen()
            sheetHeld = false
            while !done.finished {
                let caption = doc.job.map { $0.title + ($0.progress.map { String(format: " · %.0f%%", $0 * 100) } ?? "") } ?? "Exporting in 4K"
                if studio.caption != caption { studio.caption = caption }
                try await Task.sleep(for: .milliseconds(400))
            }
        } catch {
            work.cancel()
            if doc.pendingGate != nil { doc.pendingGate = nil }
            throw error
        }
        let cost = doc.movie.costSpent - spent
        if cost > 0 { studio.current.spent += cost }
        guard let made = done.made else {
            if let e = doc.error { return "The 4K export failed: \(e)" }
            return "The user cancelled the 4K export on the cost sheet. Nothing was upscaled or exported; ask them how to go on."
        }
        var out = "Exported the 4K film to \(made.path) in \(Int(Date().timeIntervalSince(started))) s (a new file; nothing was overwritten)."
        if cost > 0 { out += String(format: " The upscaling cost ≈ $%.2f (the clips' 4K copies are kept for the next 4K export).", cost) }
        return out
    }

    // MARK: upscaling

    /// Upscales a picture or clip with SeedVR2: the cost sheet on Studio's run sheet (only the user can press Run),
    /// then the job; the result is saved in the outputs' `upscaled` folder.
    func upscale(_ a: ToolArgs, _ id: String) async throws -> String {
        let app = try appModel()
        let raw = (a.string("path") ?? "").trimmingCharacters(in: .whitespaces)
        guard !raw.isEmpty else { throw ToolError("path is missing: a picture or clip (the file path another tool returned)") }
        let mode = (a.string("mode") ?? "fast").lowercased()
        guard mode == "fast" || mode == "quality" else { throw ToolError("mode: fast or quality") }
        let target = (a.string("target") ?? "4k").lowercased()
        guard Upscale.targets.contains(target) else { throw ToolError("target: \(Upscale.targets.joined(separator: ", "))") }
        let fast = mode == "fast"
        // Absolute, ~/…, or relative to the outputs folder (where generations are saved).
        let outputs = URL(fileURLWithPath: (app.outputDirectory as NSString).expandingTildeInPath)
        let path = (raw as NSString).expandingTildeInPath
        let url = (path.hasPrefix("/") ? URL(fileURLWithPath: path) : outputs.appendingPathComponent(path)).standardizedFileURL
        guard FileManager.default.fileExists(atPath: url.path) else { throw ToolError("no file at \(url.path)") }
        guard AppModel.upscaleInfo(url) != nil else {
            throw ToolError("\(url.lastPathComponent) isn't a picture or clip the upscaler reads (png, jpg, heic, webp, mp4, mov)")
        }
        guard let size = AppModel.upscaleOutputSize(url, target: target) else {
            throw ToolError("\(target) wouldn't make \(url.lastPathComponent) bigger, or it's a clip over \(Int(AppModel.upscaleMaxSeconds)) s")
        }
        try await studio.lock("sheet", caption: studio.actorPrefix + "Waiting for another cost sheet")
        var sheetHeld = true
        defer { if sheetHeld { studio.unlock("sheet") } }
        let estimate = await app.upscaleEstimate(url, fast: fast, target: target)
        let usd = estimate.lines.reduce(0) { $0 + $1.usd }
        final class Pressed { var run = false }
        let pressed = Pressed()
        app.studioRunGate = CostGate(estimate: estimate, run: { pressed.run = true })
        studio.waitingOnUser = studio.actorPrefix + String(format: "Upscale ≈ $%.2f: waiting for you to press Run", usd)
        await studio.point(at: "movie-gate-run", fallback: "movie-cost-gate", caption: studio.waitingOnUser ?? "")
        defer { studio.waitingOnUser = nil }
        do {
            while app.studioRunGate != nil { try await Task.sleep(for: .milliseconds(200)) }
        } catch {
            app.studioRunGate = nil
            throw error
        }
        guard pressed.run else {
            return String(format: "The user cancelled the upscale on the cost sheet (it estimated ≈ $%.2f). Nothing ran; ask them how to go on.", usd)
        }
        studio.unlock("sheet")
        sheetHeld = false
        studio.caption = "Upscaling \(url.lastPathComponent)…"
        let panel = self.studio
        let result = try await app.upscaleNow(url, fast: fast, target: target) { text in
            panel.caption = "Upscaling \(url.lastPathComponent) · \(text)"
        }
        let got = AppModel.upscaleInfo(result.url).map { "\($0.width)×\($0.height)" } ?? "\(size.width)×\(size.height)"
        var out = "Upscaled \(url.lastPathComponent) to \(got) (\(target), SeedVR2 \(fast ? "Fast" : "Quality")): \(result.url.path)"
        if let cost = result.costUSD {
            out += String(format: ". It cost ≈ $%.2f.", cost)
            studio.current.spent += cost
        } else {
            out += String(format: ". Estimated ≈ $%.2f (the server didn't report the cost).", usd)
        }
        return out
    }

    // MARK: looking

    /// Images (or a clip's frames) of a take for the model, opened in the viewer while it looks.
    func look(_ a: ToolArgs, _ id: String) async throws -> ToolOutput {
        let app = try appModel()
        let kind = (a.string("kind") ?? "").lowercased()
        if kind == "outputs" {
            let h = try helper()
            let out = try h.lastOutputs(count: a.int("count") ?? 1, node: nil)
            return vision ? out : ToolOutput(Self.blind + "\n" + out.text)
        }
        if kind == "draft" { return try await lookAtDraft(app, a.string("file")) }
        let doc = try movie(a.string("movie"))
        let folder = app.movieStore.folder(doc.id)
        var takes: [Take] = []
        var name = ""
        var target: String?
        var page = doc.stage
        var openViewer: () -> Void = {}
        switch kind {
        case "keyframe":
            let (s, n) = try shot(doc, a.int("shot"))
            takes = s.keyframes; name = "Shot \(n) keyframe"; target = "movie-keyframe:\(s.id.uuidString)"; page = .keyframes
            let chosen = try take(s.keyframes, a.int("take"), chosen: s.selectedKeyframe)
            openViewer = { app.moviesModel.viewKeyframes(doc, shot: s.id, take: chosen.id) }
            takes = [chosen]
        case "sheet":
            let c = try character(doc, a.string("character"))
            name = "\(c.name) sheet"; target = "movie-cast:\(c.id)"; page = .cast
            let chosen = try take(c.sheets, a.int("take"), chosen: c.selectedSheet)
            openViewer = { app.moviesModel.viewSheets(doc, character: c.id, take: chosen.id) }
            takes = [chosen]
        case "clip":
            let (s, n) = try shot(doc, a.int("shot"))
            name = "Shot \(n)"; target = "movie-clip:\(s.id.uuidString)"; page = .video
            let chosen = try take(s.videos, a.int("take"), chosen: s.selectedVideo)
            openViewer = { app.moviesModel.viewShotClips(doc, shot: s.id, take: chosen.id) }
            takes = [chosen]
        default:
            throw ToolError("kind: keyframe, sheet, clip, outputs (the workflow's latest results) or draft (a prompt draft's file)")
        }
        let t = takes[0]
        let url = folder.appendingPathComponent(t.file)
        // A clip goes to a model that watches video as the clip itself; otherwise (or when the upload fails) 4 frames.
        let upload = vision && MediaFrames.isVideo(url) ? StudioActorScope.context.flatMap { $0.vision ? $0.uploadVideo : nil } : nil
        struct Seen { var images: [String] = []; var video: String?; var unsent: String? }
        let seen = try await studio.act(StudioStep(doing: "Looking at \(name)", done: "Looked at \(name)", target: target),
                                        at: .movie(doc.id, page), callID: id) { () -> Seen in
            // The viewer opens only on screen, one actor at a time; off screen it just reads the file.
            let shows = !studio.isOffscreen
            if shows {
                try await studio.lock("viewer")
                openViewer()
                try? await Task.sleep(for: .seconds(studio.pace == .fast ? 0.3 : 1.2))
            }
            var seen = Seen()
            if let upload {
                do { seen.video = try await upload(url) } catch { seen.unsent = String(describing: error) }
            }
            if seen.video == nil {
                let frames = MediaFrames.isVideo(url) ? await MediaFrames.video(url, at: MediaFrames.judgeFractions) : MediaFrames.image(url).map { [$0] } ?? []
                seen.images = frames.compactMap { GraphHelper.dataURL($0, maxSide: 1024) }
            }
            if shows {
                app.chatViewer = nil
                studio.unlock("viewer")
            }
            return seen
        }
        let length = t.seconds.map { String(format: ", %.1f s long", $0) } ?? ""
        let checks = "Check it against its prompt: the right people (how many, who), clothes and faces matching the cast, the setting, and anything broken (extra limbs, doubled people, garbled text)."
        if let video = seen.video {
            return ToolOutput("Here is \(name)\(length), as a video: watch it whole. \(checks) Check the motion too: does what its motion prompt asks actually happen, smoothly?",
                              videos: [video])
        }
        guard !seen.images.isEmpty else { return ToolOutput("Couldn't read \(t.file).", isError: true) }
        let what = MediaFrames.isVideo(url) ? "4 frames (\(MediaFrames.judgeFractionsText)) of \(name)\(length)" : name
        guard vision else { return ToolOutput(Self.blind + " (\(what) is \(t.file).)") }
        return ToolOutput((seen.unsent.map { "(The clip couldn't be sent as a video: \($0).) " } ?? "") + "Here is \(what). \(checks)",
                          images: seen.images)
    }

    /// A prompt draft again, by the path its `draft` call returned: a picture, or a clip (the clip itself when the
    /// model watches video and the upload works, else 4 of its frames). Only files in the library's prompt-previews
    /// folder.
    private func lookAtDraft(_ app: AppModel, _ path: String?) async throws -> ToolOutput {
        guard let path, !path.isEmpty else { throw ToolError("draft: give file, the path the draft call returned") }
        let folder = app.promptPreviewFolder.standardizedFileURL.resolvingSymlinksInPath()
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL.resolvingSymlinksInPath()
        guard url.path.hasPrefix(folder.path + "/"), FileManager.default.fileExists(atPath: url.path) else {
            throw ToolError("draft: file must be a draft in \(folder.path) (the path a draft call returned)")
        }
        let video = MediaFrames.isVideo(url)
        guard vision else { return ToolOutput(Self.blind) }
        var unsent: String?
        if video, let ctx = StudioActorScope.context, ctx.vision, let upload = ctx.uploadVideo {
            do {
                let sent = try await upload(url)
                let length = await MovieComposer.duration(of: url).map { String(format: ", %.1f s long", $0) } ?? ""
                return ToolOutput("Here is \(url.lastPathComponent)\(length), as a video: watch it whole.", videos: [sent])
            } catch {
                unsent = String(describing: error)
            }
        }
        let frames = video ? await MediaFrames.video(url, at: MediaFrames.judgeFractions) : MediaFrames.image(url).map { [$0] } ?? []
        let images = frames.compactMap { GraphHelper.dataURL($0, maxSide: 1024) }
        guard !images.isEmpty else { return ToolOutput("Couldn't read \(url.lastPathComponent).", isError: true) }
        let what = video ? "4 frames (\(MediaFrames.judgeFractionsText)) of \(url.lastPathComponent)" : url.lastPathComponent
        return ToolOutput((unsent.map { "(The clip couldn't be sent as a video: \($0).) " } ?? "") + "Here is \(what).", images: images)
    }

    static let blind = "This model can't see images, so it can't check results itself: ask the user to look, or switch the panel to a model that sees images."

    // MARK: workflows

    /// The graph helper session for the workflow in front.
    func helper() throws -> GraphHelperSession {
        let app = try appModel()
        guard app.workflowInFront else { throw ToolError("no workflow is in front: open one with studio_open (what: workflow or preset)") }
        let wf = app.active
        if let h = helpers[wf.id] { return h }
        let h = GraphHelperSession(app: app, workflow: wf)
        helpers[wf.id] = h
        return h
    }

    func editGraph(_ ops: [Any], _ id: String) async throws -> String {
        let h = try helper()
        let parsed: [GraphOps.Op]
        do { parsed = try GraphOps.parse(ops) } catch { throw ToolError("\(error) — nothing was changed") }
        let wf = try appModel().active
        let node: String? = parsed.lazy.compactMap { op -> String? in
            switch op {
            case .set(let n, _, _), .disconnect(let n, _), .remove(let n), .rename(let n, _): return n
            case .connect(_, _, let to, _): return to
            case .add: return nil
            }
        }.first
        let before = Set(wf.graph.nodes.map(\.id))
        let result = try await studio.act(StudioStep(doing: parsed.count == 1 ? "Changing the workflow" : "Making \(parsed.count) changes to the workflow",
                                                     done: parsed.count == 1 ? "Changed the workflow" : "Made \(parsed.count) changes to the workflow",
                                                     target: node.map { "graph-node:\($0)" } ?? "graph-canvas"),
                                          at: .workflow(wf.id), callID: id) {
            try h.edit(parsed)
        }
        // Only new nodes: the ring moves to the first one once it's on the canvas (and a revisit goes there).
        if node == nil, let added = wf.graph.nodes.first(where: { !before.contains($0.id) }) {
            let target = "graph-node:\(added.id)"
            await studio.settle(target)
            await studio.point(at: target, fallback: "graph-canvas", caption: "Added \(added.title ?? added.type)")
            studio.revisits[id] = (.workflow(wf.id), target)
            await studio.hold()
        }
        return result
    }

    func setPrompt(_ text: String, node: String?, _ id: String) async throws -> String {
        let h = try helper()
        let wf = try appModel().active
        let target = node ?? wf.graph.nodes.first { AppModel.promptFields[$0.type] != nil }?.id
        let out = try await studio.act(StudioStep(doing: "Writing the prompt", done: "Wrote the prompt", target: target.map { "graph-node:\($0)" }),
                                       at: .workflow(wf.id), callID: id) {
            try h.setPrompt(text, node: node)
        }
        guard let target, let warning = promptMismatch(wf.graph, node: target) else { return out }
        return out + "\n" + warning
    }

    /// A warning when this actor's last `write_prompt` was for another model than the node runs (nil: they match,
    /// or nothing was written with it).
    func promptMismatch(_ graph: Graph, node id: String) -> String? {
        guard let written = prompts.peek()?.lastWritten, let n = graph[id] else { return nil }
        var base: String?
        if case .value(.string(let m))? = n.inputs["model"], !m.isEmpty { base = app?.store?.library.item(m)?.baseModel }
        guard let runs = PromptBuilderDraft.promptModel(nodeType: n.type, baseModel: base), runs != written else { return nil }
        return "Warning: the last prompt you wrote with write_prompt was for \(written.rawValue), but \(id) runs \(runs.rawValue). "
            + "If this is that prompt, write it again with write_prompt for \(runs.rawValue) and set it again."
    }

    /// Runs the workflow in front: Cloud GPU nodes first show a cost sheet and wait for the user's Run.
    func runWorkflow(_ id: String) async throws -> String {
        let app = try appModel()
        let h = try helper()
        let wf = app.active
        if let err = app.validationError(of: wf.graph) { throw ToolError("the workflow can't run: \(err)") }
        // Timing names: a node's own fast setting picks the mode timed apart (Quality, Qwen/Chroma fast). A node whose
        // fast input is absent or linked runs the schema's default.
        let remote = wf.graph.nodes.compactMap { node -> String? in
            guard let task = RemoteNodes.taskID(forNodeType: node.type) else { return nil }
            if case .value(.bool(let fast))? = node.inputs["fast"] { return GPUTimings.timingTask(task, fast: fast) }
            guard let spec = app.registry.schema(node.type)?.inputs.first(where: { $0.name == "fast" }) else { return task }
            if case .bool(let fast)? = spec.defaultValue { return GPUTimings.timingTask(task, fast: fast) }
            return GPUTimings.timingTask(task, fast: GPUTimings.assumedFast(task))
        }
        try await studio.act(StudioStep(doing: "Running the workflow", done: "Ran the workflow", target: "generate-button"),
                             at: .workflow(wf.id), callID: id) {}
        if !remote.isEmpty {
            try await studio.lock("sheet", caption: studio.actorPrefix + "Waiting for another cost sheet")
            defer { studio.unlock("sheet") }
            let estimate = await app.workflowRunEstimate(tasks: remote, workflow: wf.name)
            let usd = estimate.lines.reduce(0) { $0 + $1.usd }
            final class Pressed { var run = false }
            let pressed = Pressed()
            app.studioRunGate = CostGate(estimate: estimate, run: { pressed.run = true })
            studio.waitingOnUser = studio.actorPrefix + String(format: "Cost sheet ≈ $%.2f: waiting for you to press Run", usd)
            await studio.point(at: "movie-gate-run", fallback: "movie-cost-gate", caption: studio.waitingOnUser ?? "")
            defer { studio.waitingOnUser = nil }
            do {
                while app.studioRunGate != nil { try await Task.sleep(for: .milliseconds(200)) }
            } catch {
                app.studioRunGate = nil
                throw error
            }
            guard pressed.run else {
                return String(format: "The user cancelled the run on the cost sheet (it estimated ≈ $%.2f). Nothing ran; ask them how to go on.", usd)
            }
        }
        studio.caption = "Running “\(wf.name)”…"
        return try await h.run()
    }
}

/// Pictures of a file for the model: an image, or frames of a clip.
package enum MediaFrames {
    static func isVideo(_ url: URL) -> Bool { ["mp4", "mov", "m4v"].contains(url.pathExtension.lowercased()) }

    package static func image(_ url: URL) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }

    /// Where a clip is sampled for a model to judge: the first frame, two in the middle and the last one, so a motion
    /// that happens early (a head turn in the first few frames) shows as a change instead of four alike frames.
    static let judgeFractions: [Double] = [0, 0.33, 0.67, 0.98]
    static let judgeFractionsText = "the first frame, 33 %, 67 % and the end"

    static func video(_ url: URL, at fractions: [Double]) async -> [CGImage] {
        let asset = AVURLAsset(url: url)
        guard let duration = try? await asset.load(.duration), duration.seconds > 0 else { return [] }
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 1024, height: 1024)
        var out: [CGImage] = []
        for f in fractions {
            let t = CMTime(seconds: duration.seconds * f, preferredTimescale: 600)
            if let img = try? await gen.image(at: t).image { out.append(img) }
        }
        return out
    }
}

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}
