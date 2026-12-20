import AIStudioLibrary
import AppKit
import Foundation
import MetalGraphicsLib
import MGStudios
import MGSurfaces
import MovieCore
import MovieStudio

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// The writing stages' pages: Idea, Story, Script and Shot List (docs/metalgraphics-migration-plan.md, phase 5.7).
extension MoviesBridge {
    // MARK: Idea

    func syncIdea(_ doc: MovieDocument) {
        guard let movies else { return }
        let ws = self.ws
        let m = doc.movie
        let hasStory = !m.scenes.isEmpty
        put(ws, \.pageTitle, "Idea")
        put(ws, \.pageSubtitle, "What the film is about, how it looks and how long it runs. The model develops the story from it.")
        put(ws, \.hasStory, hasStory)
        put(ws, \.writeStory, MovieButton(
            hasStory ? "Rewrite Story…" : "Write Story…",
            enabled: !doc.isBusy && !m.idea.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && m.llm != nil,
            help: hasStory ? "Writes a new story bible and outline: replaces the cast, the places, the scenes and the shot list"
                : "The characters, places and an outline of every scene (two requests; you see the cost first)",
            prominent: true))
        self.sync("ws.title", ws, \.title, m.title) { doc.movie.title = $0 }
        self.sync("ws.idea", ws, \.idea, m.idea) { doc.movie.idea = $0 }
        put(ws, \.styleChoices, MovieStyle.all.map { MovieChoice(id: $0.id, title: $0.name, checked: $0.id == m.style) })
        put(ws, \.styleTitle, MovieStyle.named(m.style).name)
        self.sync("ws.style", ws, \.style, m.style) { v in
            if MovieStyle.all.contains(where: { $0.id == v }) { doc.movie.style = v }
        }
        self.sync("ws.aspect", ws, \.aspect, m.aspect.rawValue) { v in
            if let a = MovieAspect(rawValue: v) { doc.movie.aspect = a }
        }
        put(ws, \.lengthMax, Double(MovieProject.maxTargetSeconds))
        // The target length: 15 s steps up to 5 minutes, then whole minutes up to 20.
        self.sync("ws.length", ws, \.length, Double(m.targetSeconds)) { v in
            let step: Double = v <= 300 ? 15 : 60
            doc.movie.targetSeconds = Int((min(max(v, 30), Double(MovieProject.maxTargetSeconds)) / step).rounded() * step)
        }
        put(ws, \.lengthText, MovieFormat.time(Double(doc.movie.targetSeconds)))
        // The budget as typed: kept while it reads as the movie's (so "12." stays while typing), else the movie's.
        let typed = ws.budget
        let budgetText = Self.budget(typed) == m.budget ? typed : m.budget.map(Self.budgetText) ?? ""
        self.sync("ws.budget", ws, \.budget, budgetText) { v in
            let t = v.trimmingCharacters(in: .whitespaces)
            if t.isEmpty { doc.movie.budget = nil } else if let usd = Self.budget(t) { doc.movie.budget = usd }
        }
        let estimate = FilmEstimate(movie: doc.movie, timings: self.timings(movies))
        put(ws, \.estimateText, "≈ \(CostEstimate.format(estimate.usd)) to finish with these engines · \(CostEstimate.format(m.costSpent)) spent")
        put(ws, \.estimateOver, doc.movie.wouldExceedBudget(estimate.usd))
        put(ws, \.estimateHelp, estimate.parts.map { "\($0.label): \(CostEstimate.format($0.usd))" }.joined(separator: "\n")
            + "\n\nFrom the learned GPU timings; each run's cost sheet has the real figure.")
        let brief = MovieStyle.named(doc.movie.style).brief
        put(ws, \.styleBrief, brief.prefix(1).uppercased() + brief.dropFirst())
        // The model that writes: the models list arrives after launch, so a movie made before it gets the usual model
        // then; with none, the servers are asked once.
        let writers = self.app?.writerModels ?? []
        put(ws, \.llmEmpty, writers.isEmpty)
        if writers.isEmpty {
            if self.once("idea.refresh") { Task { [weak self] in await self?.app?.refreshWriterModels() } }
        } else if doc.movie.llm == nil, !doc.isBusy {
            doc.movie.llm = movies.defaultMovieLLM ?? writers.first?.llm
        }
        let chosen = doc.movie.llm
        put(ws, \.llmChoices, writers.map { MovieChoice(id: Self.llmKey($0.llm), title: $0.title, checked: $0.llm == chosen) })
        put(ws, \.llmTitle, writers.first { $0.llm == chosen }?.title ?? "Choose a model…")
        self.sync("ws.llm", ws, \.llm, chosen.map(Self.llmKey) ?? "") { v in
            guard let llm = writers.first(where: { Self.llmKey($0.llm) == v })?.llm else { return }
            doc.movie.llm = llm
            movies.rememberMovieLLM(llm)
        }
    }

    /// "<server>\u{1F}<model>".
    static func llmKey(_ m: MovieLLM) -> String { m.serverID + "\u{1F}" + m.modelID }

    /// A budget typed: dollars, or nil when it doesn't read as an amount.
    static func budget(_ text: String) -> Double? {
        let t = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        guard !t.isEmpty, let v = Double(t), v >= 0 else { return nil }
        return (v * 100).rounded() / 100
    }

    static func budgetText(_ usd: Double) -> String {
        usd == usd.rounded() ? String(Int(usd)) : String(format: "%.2f", usd).replacingOccurrences(of: "0$", with: "", options: .regularExpression)
    }

    // MARK: Story

    func syncStory(_ doc: MovieDocument) {
        let ws = self.ws
        let m = doc.movie
        let approved = doc.isApproved(.story)
        let seconds = MoviePlanner.sceneSeconds(for: m)
        let planned = m.scenes.reduce(0) { $0 + (seconds[$1.id] ?? 0) }
        put(ws, \.pageTitle, "Story")
        put(ws, \.pageSubtitle, m.scenes.isEmpty ? "The characters, the places and the outline the script is written from."
            : "\(m.characters.count) characters · \(m.locations.count) places · \(m.sequences.count) sequences · "
            + "\(m.scenes.count) scenes · \(MovieFormat.time(planned)) of \(MovieFormat.time(Double(m.targetSeconds)))")
        put(ws, \.rewriteStory, MovieButton(
            "Rewrite Story…", enabled: !doc.isBusy && m.llm != nil,
            help: "Writes a new bible and outline from the idea: replaces the cast, places, scenes and shot list"))
        put(ws, \.approveStory, MovieButton(
            approved ? "Approved" : "Approve Story", enabled: !(approved || doc.isBusy || m.scenes.isEmpty),
            help: "Locks the story in and writes the script from it, a scene at a time (you see the cost first)", prominent: true))
        self.sync("ws.premise", ws, \.premise, m.premise) { doc.movie.premise = $0 }
        self.sync("ws.tone", ws, \.tone, m.tone) { doc.movie.tone = $0 }
        self.sync("ws.theme", ws, \.theme, m.theme) { doc.movie.theme = $0 }
        put(ws, \.narratorAddable, !doc.movie.characters.contains(where: \.isNarrator))

        // The characters' bible cards.
        var characters: [(String, AnyObject)] = []
        for c in doc.movie.characters {
            let key = "char:" + c.id
            let item: MovieCharacterItem = self.item(key) { MovieCharacterItem(id: c.id) }
            self.watch(key, item.__observers(named: "*"))
            let cid = c.id
            func edit(_ change: (inout MovieCharacter) -> Void) {
                if let i = doc.movie.characters.firstIndex(where: { $0.id == cid }) { change(&doc.movie.characters[i]) }
            }
            put(item, \.narrator, c.isNarrator)
            self.sync(key + ".name", item, \.name, c.name) { v in edit { $0.name = v } }
            self.sync(key + ".role", item, \.role, c.role) { v in edit { $0.role = v } }
            self.sync(key + ".goal", item, \.goal, c.goal) { v in edit { $0.goal = v } }
            self.sync(key + ".flaw", item, \.flaw, c.flaw) { v in edit { $0.flaw = v } }
            self.sync(key + ".arc", item, \.arc, c.arc) { v in edit { $0.arc = v } }
            self.sync(key + ".relationships", item, \.relationships, c.relationships) { v in edit { $0.relationships = v } }
            self.sync(key + ".look", item, \.look, c.look) { v in edit { $0.look = v } }
            self.sync(key + ".voice", item, \.voice, c.voice) { v in edit { $0.voice = v } }
            self.sync(key + ".motif", item, \.motif, c.motif) { v in edit { $0.motif = v } }
            characters.append((key, item))
        }
        self.store.setList("characters", characters.map(\.0), items: characters)

        // The places.
        var places: [(String, AnyObject)] = []
        for l in doc.movie.locations {
            let key = "place:" + l.id
            let item: MoviePlaceItem = self.item(key) { MoviePlaceItem(id: l.id) }
            self.watch(key, item.__observers(named: "*"))
            let lid = l.id
            func edit(_ change: (inout MovieLocation) -> Void) {
                if let i = doc.movie.locations.firstIndex(where: { $0.id == lid }) { change(&doc.movie.locations[i]) }
            }
            self.sync(key + ".name", item, \.name, l.name) { v in edit { $0.name = v } }
            self.sync(key + ".look", item, \.look, l.look) { v in edit { $0.look = v } }
            places.append((key, item))
        }
        self.store.setList("places", places.map(\.0), items: places)

        // The outline: each sequence, and its scenes.
        let placeChoices = doc.movie.locations.isEmpty ? [] : [(id: "", name: "No place")] + doc.movie.locations.map { (id: $0.id, name: $0.name) }
        var sequences: [(String, AnyObject)] = []
        for (i, q) in doc.movie.sequences.enumerated() {
            let key = "seq:" + q.id
            let item: MovieSequenceItem = self.item(key) { MovieSequenceItem(id: key) }
            self.watch(key, item.__observers(named: "*"))
            let qid = q.id
            func edit(_ change: (inout MovieSequence) -> Void) {
                if let j = doc.movie.sequences.firstIndex(where: { $0.id == qid }) { change(&doc.movie.sequences[j]) }
            }
            put(item, \.header, "ACT \(q.act) · SEQUENCE \(i + 1)")
            self.sync(key + ".title", item, \.title, q.title) { v in edit { $0.title = v } }
            self.sync(key + ".summary", item, \.summary, q.summary) { v in edit { $0.summary = v } }
            let inSequence = doc.movie.scenes.filter { $0.sequence == q.id }
            put(item, \.total, MovieFormat.time(inSequence.reduce(0) { $0 + (seconds[$1.id] ?? 0) }))
            var scenes: [(String, AnyObject)] = []
            for s in inSequence {
                let skey = "scene:" + s.id
                let scene: MovieSceneItem = self.item(skey) { MovieSceneItem(id: skey) }
                self.watch(skey, scene.__observers(named: "*"))
                let sid = s.id
                func editScene(_ change: (inout MovieScene) -> Void) {
                    if let j = doc.movie.scenes.firstIndex(where: { $0.id == sid }) { change(&doc.movie.scenes[j]) }
                }
                put(scene, \.code, s.id.uppercased())
                self.sync(skey + ".heading", scene, \.heading, s.heading) { v in editScene { $0.heading = v } }
                self.sync(skey + ".beat", scene, \.beat, s.beat) { v in editScene { $0.beat = v } }
                put(scene, \.locationChoices, placeChoices.map { MovieChoice(id: $0.id, title: $0.name, checked: $0.id == s.location) })
                put(scene, \.locationTitle, placeChoices.first { $0.id == s.location }?.name ?? "No place")
                self.sync(skey + ".location", scene, \.location, s.location) { v in
                    if v.isEmpty || doc.movie.locations.contains(where: { $0.id == v }) { editScene { $0.location = v } }
                }
                let shown = s.seconds ?? seconds[s.id] ?? 4
                self.sync(skey + ".seconds", scene, \.seconds, shown) { v in editScene { $0.seconds = max(4, v) } }
                put(scene, \.secondsText, MovieFormat.time(s.seconds ?? seconds[s.id] ?? 0))
                put(scene, \.cast, s.characters.compactMap { id in doc.movie.characters.first { $0.id == id }?.name }.joined(separator: ", "))
                scenes.append((skey, scene))
            }
            self.store.setList(key + ".scenes", scenes.map(\.0), items: scenes)
            sequences.append((key, item))
        }
        self.store.setList("sequences", sequences.map(\.0), items: sequences)

        // What the script is written from: a change takes back the approval.
        self.onChange("story", AnyHashable(Self.storyKey(doc.movie))) {
            if doc.isApproved(.story), !doc.isBusy { doc.reopen(.story) }
        }
    }

    /// What the script is written from (a sheet or voice take isn't a story edit).
    static func storyKey(_ m: MovieProject) -> [String] {
        [m.premise, m.tone, m.theme, m.logline]
            + m.characters.flatMap { [$0.id, $0.name, $0.look, $0.voice, $0.role, $0.goal, $0.flaw, $0.arc, $0.relationships,
                                      $0.motif, $0.isNarrator ? "n" : ""] }
            + m.locations.flatMap { [$0.id, $0.name, $0.look] }
            + m.sequences.flatMap { [$0.id, $0.title, "\($0.act)", $0.summary] }
            + m.scenes.flatMap { [$0.id, $0.heading, $0.location, $0.beat, $0.summary, $0.sequence,
                                  $0.characters.joined(separator: ","), "\($0.seconds ?? 0)"] }
    }

    /// Values a page's change rule compares (they are Codable, not Hashable).
    static func encoded<T: Encodable>(_ value: T) -> AnyHashable {
        AnyHashable((try? Self.keyEncoder.encode(value)) ?? Data())
    }

    nonisolated(unsafe) private static let keyEncoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = .sortedKeys
        return e
    }()

    // MARK: Script

    func syncScript(_ doc: MovieDocument) {
        let ws = self.ws
        let m = doc.movie
        let approved = doc.isApproved(.script)
        let written = m.scenes.filter(\.isWritten).count
        let total = m.scenes.count
        put(ws, \.pageTitle, "Script")
        put(ws, \.pageSubtitle, written < total
            ? "\(written) of \(total) scenes written. Each is written from the outline, with the scenes before it."
            : "\(total) scenes · \(m.scenes.reduce(0) { $0 + $1.dialogue.count }) lines. Edit anything; the shot lists are written from what's here.")
        self.sync("ws.critique", ws, \.critique, m.critique) { doc.movie.critique = $0 }
        put(ws, \.writeScript, MovieButton(
            written == 0 ? "Write Script…" : "Rewrite All…", enabled: !doc.isBusy && total > 0,
            help: "Writes every scene in order, one request each (you see the cost first)", prominent: written == 0))
        put(ws, \.approveScript, MovieButton(
            approved ? "Approved" : "Approve Script", enabled: !(approved || doc.isBusy || written < total || total == 0),
            help: written < total ? "Every scene needs writing first"
                : "Locks this version in and writes the shot list from it (you see the cost first)", prominent: true))
        self.sync("ws.logline", ws, \.logline, m.logline) { doc.movie.logline = $0 }
        put(ws, \.canAddLine, !m.characters.isEmpty)

        let several = m.sequences.count > 1
        let sequenceChoices = several ? m.sequences.enumerated().map { (id: $0.element.id, title: "Sequence \($0.offset + 1)") } : []
        let cast = m.characters.map { (id: $0.id, name: $0.name) }
        var rows: [(String, AnyObject)] = []
        var headed: Set<String> = []
        for s in m.scenes {
            // A sequence's header over its first scene.
            if several, !headed.contains(s.sequence), let i = m.sequences.firstIndex(where: { $0.id == s.sequence }) {
                headed.insert(s.sequence)
                let q = m.sequences[i]
                let key = "seq:" + q.id
                let item: MovieSequenceItem = self.item(key) { MovieSequenceItem(id: key) }
                self.watch(key, item.__observers(named: "*"))
                let qid = q.id
                put(item, \.header, "SEQUENCE \(i + 1) · ACT \(q.act)")
                self.sync(key + ".title", item, \.title, q.title) { v in
                    if let j = doc.movie.sequences.firstIndex(where: { $0.id == qid }) { doc.movie.sequences[j].title = v }
                }
                put(item, \.notes, m.critiqueNotes[q.id] ?? "")
                rows.append((key, item))
            }
            let key = "scene:" + s.id
            let item: MovieSceneItem = self.item(key) { MovieSceneItem(id: key) }
            self.watch(key, item.__observers(named: "*"))
            let sid = s.id
            func edit(_ change: (inout MovieScene) -> Void) {
                if let j = doc.movie.scenes.firstIndex(where: { $0.id == sid }) { change(&doc.movie.scenes[j]) }
            }
            put(item, \.code, s.id.uppercased())
            put(item, \.written, s.isWritten)
            put(item, \.beat, s.beat)
            self.sync(key + ".heading", item, \.heading, s.heading) { v in edit { $0.heading = v } }
            put(item, \.sequenceChoices, sequenceChoices.map { MovieChoice(id: $0.id, title: $0.title, checked: $0.id == s.sequence) })
            put(item, \.sequenceTitle, sequenceChoices.first { $0.id == s.sequence }?.title ?? "")
            self.sync(key + ".sequence", item, \.sequence, s.sequence) { v in
                if doc.movie.sequences.contains(where: { $0.id == v }) { edit { $0.sequence = v } }
            }
            self.sync(key + ".summary", item, \.summary, s.summary) { v in edit { $0.summary = v } }
            self.sync(key + ".action", item, \.action, s.action) { v in edit { $0.action = v } }
            self.sync(key + ".mood", item, \.mood, s.mood) { v in edit { $0.mood = v } }
            var lines: [(String, AnyObject)] = []
            for line in s.dialogue {
                let lkey = "line:\(s.id):\(line.id.uuidString)"
                let li: MovieLineItem = self.item(lkey) { MovieLineItem(id: lkey) }
                self.watch(lkey, li.__observers(named: "*"))
                let lid = line.id
                func editLine(_ change: (inout DialogueLine) -> Void) {
                    edit { scene in if let k = scene.dialogue.firstIndex(where: { $0.id == lid }) { change(&scene.dialogue[k]) } }
                }
                put(li, \.scene, s.id)
                put(li, \.characterChoices, cast.map { MovieChoice(id: $0.id, title: $0.name, checked: $0.id == line.character) })
                put(li, \.characterTitle, cast.first { $0.id == line.character }?.name ?? (line.character.isEmpty ? "Who?" : line.character))
                self.sync(lkey + ".character", li, \.character, line.character) { v in
                    if cast.contains(where: { $0.id == v }) { editLine { $0.character = v } }
                }
                self.sync(lkey + ".text", li, \.text, line.text) { v in editLine { $0.text = v } }
                self.sync(lkey + ".delivery", li, \.delivery, line.delivery) { v in editLine { $0.delivery = v } }
                lines.append((lkey, li))
            }
            self.store.setList(key + ".lines", lines.map(\.0), items: lines)
            rows.append((key, item))
        }
        self.store.setList("script", rows.map(\.0), items: rows)

        // An edit to the scenes takes back the script's approval.
        self.onChange("script", Self.encoded(doc.movie.scenes)) {
            if doc.isApproved(.script) { doc.reopen(.script) }
        }
    }

    // MARK: Shot list

    func syncShots(_ doc: MovieDocument) {
        guard let movies else { return }
        let ws = self.ws
        let m = doc.movie
        let approved = doc.isApproved(.shots)
        let shots = doc.scopeShots
        let runtime = shots.reduce(0) { $0 + $1.duration }
        let index = m.shotIndex
        let scenes = m.scenes(inSequence: doc.sequence)
        let budgets = doc.sequence == nil ? [:] : MoviePlanner.sceneSeconds(for: m)
        let aim = doc.sequence == nil ? Double(m.targetSeconds) : scenes.reduce(0) { $0 + (budgets[$1.id] ?? 0) }
        put(ws, \.pageTitle, "Shot List" + (doc.scopeTitle.map { " · " + $0 } ?? ""))
        put(ws, \.pageSubtitle, shots.isEmpty ? "Each shot becomes one clip: a keyframe still, animated for its duration."
            : "\(shots.count) shots · \(MovieFormat.time(runtime)) of \(MovieFormat.time(aim)) planned")
        put(ws, \.writeShots, MovieButton(
            shots.isEmpty ? "Write Shot List…" : "Rewrite All…", enabled: !doc.isBusy && !scenes.isEmpty,
            help: "Breaks each scene into shots, one request per scene (you see the cost first)", prominent: shots.isEmpty))
        put(ws, \.approveShots, MovieButton(
            approved ? "Approved" : "Approve Shot List", enabled: !(approved || doc.isBusy),
            help: "Locks the shots in; the cast and keyframes are made from them next", prominent: true, shown: !shots.isEmpty))
        put(ws, \.shotsEmpty, shots.isEmpty && !doc.isBusy)
        put(ws, \.shotThumbHeight, ((ws.cardWidth - 24) * 9 / 16).rounded())

        let cap = MoviePlanner.talkingCap(for: m)
        let longest = max(cap, Shot.durationRange.upperBound)
        let transitions = ShotTransition.allCases.map { (id: $0.rawValue, title: $0.title) }
        let modes = LineMode.allCases.map { (id: $0.rawValue, title: $0.title) }
        var groups: [(String, AnyObject)] = []
        for scene in scenes {
            let sceneShots = shots.filter { $0.scene == scene.id }
            guard !sceneShots.isEmpty else { continue }
            let key = "group:" + scene.id
            let group: MovieGroupItem = self.item(key) { MovieGroupItem(id: key) }
            put(group, \.heading, scene.heading)
            put(group, \.detail, "\(sceneShots.count) shots · \(MovieFormat.time(sceneShots.reduce(0) { $0 + $1.duration }))")
            put(group, \.note, doc.shotNotes[scene.id].map { $0.prefix(1).uppercased() + $0.dropFirst() } ?? "")
            var cells: [(String, AnyObject)] = []
            for shot in sceneShots {
                let id = shot.id.uuidString
                let skey = "shot:" + id
                let item: MovieShotItem = self.item(skey) { MovieShotItem(id: id) }
                self.watch(skey, item.__observers(named: "*"))
                let sid = shot.id
                func edit(_ change: (inout Shot) -> Void) {
                    if let j = doc.movie.shots.firstIndex(where: { $0.id == sid }) { change(&doc.movie.shots[j]) }
                }
                put(item, \.number, (index[shot.id] ?? 0) + 1)
                put(item, \.coverage, shot.coverage?.title ?? "")
                put(item, \.hasDialogue, !shot.dialogue.isEmpty)
                self.sync(skey + ".framing", item, \.framing, shot.framing) { v in edit { $0.framing = v } }
                self.sync(skey + ".camera", item, \.camera, shot.camera) { v in edit { $0.camera = v } }
                self.sync(skey + ".keyframePrompt", item, \.keyframePrompt, shot.keyframePrompt) { v in edit { $0.keyframePrompt = v } }
                self.sync(skey + ".motionPrompt", item, \.motionPrompt, shot.motionPrompt) { v in edit { $0.motionPrompt = v } }
                self.sync(skey + ".sfx", item, \.sfx, shot.sfx) { v in edit { $0.sfx = v } }
                put(item, \.durationMax, longest)
                self.sync(skey + ".duration", item, \.duration, shot.duration) { v in
                    edit { s in
                        let top = s.talking ? longest : Shot.durationRange.upperBound
                        s.duration = min(max((v * 2).rounded() / 2, Shot.durationRange.lowerBound), top)
                    }
                }
                put(item, \.durationText, MovieFormat.seconds(shot.duration))
                put(item, \.transitionChoices, transitions.map { MovieChoice(id: $0.id, title: $0.title, checked: $0.id == shot.transition.rawValue) })
                put(item, \.transitionTitle, shot.transition.title)
                self.sync(skey + ".transition", item, \.transition, shot.transition.rawValue) { v in
                    if let t = ShotTransition(rawValue: v) { edit { $0.transition = t } }
                }
                self.sync(skey + ".talking", item, \.talking, shot.talking) { v in
                    if !shot.dialogue.isEmpty || !v { edit { $0.talking = v } }
                }
                self.sync(skey + ".continuesPrevious", item, \.continuesPrevious, shot.continuesPrevious) { v in edit { $0.continuesPrevious = v } }
                // The chosen keyframe, once the Keyframes stage made one.
                if let file = shot.selectedKeyframeFile {
                    self.picture(movies.movieStore.url(doc.id, relative: file), pixels: 840) { [weak item] image in
                        guard let item, item.image !== image else { return }
                        item.image = image
                        item.hasImage = true
                    }
                } else {
                    put(item, \.hasImage, false)
                }
                // Its lines: how each is heard, and a J or an L cut.
                var lines: [(String, AnyObject)] = []
                for (k, line) in shot.dialogue.enumerated() {
                    let lkey = "sline:\(id):\(line.id.uuidString)"
                    let li: MovieShotLineItem = self.item(lkey) { MovieShotLineItem(id: lkey) }
                    self.watch(lkey, li.__observers(named: "*"))
                    let lid = line.id
                    func editLine(_ change: (inout DialogueLine) -> Void) {
                        edit { s in if let n = s.dialogue.firstIndex(where: { $0.id == lid }) { change(&s.dialogue[n]) } }
                    }
                    put(li, \.shot, id)
                    put(li, \.speaker, (m.characters.first { $0.id == line.character }?.name ?? line.character).uppercased())
                    put(li, \.text, line.text)
                    put(li, \.first, k == 0)
                    put(li, \.last, k == shot.dialogue.count - 1)
                    put(li, \.modeChoices, modes.map { MovieChoice(id: $0.id, title: $0.title, checked: $0.id == line.mode.rawValue) })
                    put(li, \.modeTitle, line.mode.title)
                    self.sync(lkey + ".mode", li, \.mode, line.mode.rawValue) { v in
                        if let mode = LineMode(rawValue: v) { editLine { $0.mode = mode } }
                    }
                    put(li, \.leadMax, DialogueLine.maxLead)
                    self.sync(lkey + ".lead", li, \.lead, line.lead) { v in editLine { $0.lead = min(max(v, 0), DialogueLine.maxLead) } }
                    put(li, \.leadText, line.lead > 0 ? "J −\(MovieFormat.seconds(line.lead))" : "No J cut")
                    self.sync(lkey + ".carry", li, \.carry, line.carry) { v in editLine { $0.carry = v } }
                    lines.append((lkey, li))
                }
                self.store.setList(skey + ".lines", lines.map(\.0), items: lines)
                cells.append((skey, item))
            }
            self.store.setItems(cells)
            self.store.setList(key + ".rows", self.gridRows(sceneShots.map(\.id.uuidString)))
            groups.append((key, group))
        }
        self.store.setList("groups", groups.map(\.0), items: groups)

        // The plan, not its takes: a keyframe made later isn't a shot list edit.
        self.onChange("shots", Self.encoded(doc.scopeShots.map(\.planPart))) {
            if doc.isApproved(.shots), !doc.isBusy { doc.reopen(.shots) }
            // A J or L cut moves lines between shots: the voiced ones may need longer shots.
            MovieVoices.fitDurations(&doc.movie)
        }
    }

    // MARK: Their buttons

    func performWriting(_ action: MoviesAction, _ doc: MovieDocument) -> Bool? {
        guard let movies else { return nil }
        switch action {
        case .press("writeStory"):
            guard self.ws.writeStory.enabled else { return false }
            movies.requestStory(doc)
            return true
        case .goToStory:
            guard !doc.movie.scenes.isEmpty else { return false }
            doc.stage = .story
            return true
        case .refreshWriters:
            Task { [weak self] in await self?.app?.refreshWriterModels() }
            return true

        // Story
        case .press("rewriteStory"):
            guard !doc.isBusy, doc.movie.llm != nil else { return false }
            movies.requestStory(doc)
            return true
        case .press("approveStory"):
            guard !doc.isApproved(.story), !doc.isBusy, !doc.movie.scenes.isEmpty else { return false }
            doc.approve(.story)
            doc.stage = .script
            if !doc.movie.scenes.contains(where: \.isWritten) { movies.requestScript(doc) }
            return true
        case .addCharacter:
            self.addCharacter(doc, MovieCharacter(id: "", name: "New Character", look: "", voice: ""))
            return true
        case .addNarrator:
            guard !doc.movie.characters.contains(where: \.isNarrator) else { return false }
            self.addCharacter(doc, MovieCharacter(id: "narrator", name: "Narrator", look: "", voice: "", role: "narrator", isNarrator: true))
            return true
        case .removeCharacter(let id):
            guard doc.movie.characters.contains(where: { $0.id == id }) else { return false }
            doc.movie.characters.removeAll { $0.id == id }
            return true
        case .addPlace:
            var id = "place-\(doc.movie.locations.count + 1)"
            while doc.movie.locations.contains(where: { $0.id == id }) { id += "b" }
            doc.movie.locations.append(MovieLocation(id: id, name: "New Place"))
            return true
        case .removePlace(let id):
            guard doc.movie.locations.contains(where: { $0.id == id }) else { return false }
            doc.movie.locations.removeAll { $0.id == id }
            return true

        // Script
        case .press("writeScript"):
            guard !doc.isBusy, !doc.movie.scenes.isEmpty else { return false }
            movies.requestScript(doc)
            return true
        case .press("approveScript"):
            let total = doc.movie.scenes.count
            guard !doc.isApproved(.script), !doc.isBusy, total > 0, doc.movie.scenes.filter(\.isWritten).count == total else { return false }
            doc.approve(.script)
            doc.stage = .shots
            if doc.scopeShots.isEmpty {
                // A long film's shot lists come a sequence at a time: the one shown (or the first).
                let q = doc.sequence ?? (doc.movie.sequences.count > 1 ? doc.movie.sequences.first?.id : nil)
                movies.requestShots(doc, scenes: q.map { doc.movie.scenes(inSequence: $0).map(\.id) })
            }
            return true
        case .rewriteSequence(let id):
            guard !doc.isBusy, doc.movie.sequences.contains(where: { $0.id == id }) else { return false }
            movies.requestScript(doc, scenes: doc.movie.scenes(inSequence: id).map(\.id))
            return true
        case .rewriteScene(let id):
            guard !doc.isBusy, doc.movie.scenes.contains(where: { $0.id == id }) else { return false }
            movies.requestScript(doc, scenes: [id])
            return true
        case .removeScene(let id):
            guard doc.movie.scenes.contains(where: { $0.id == id }) else { return false }
            doc.movie.scenes.removeAll { $0.id == id }
            return true
        case .addScene:
            var id = "s\(doc.movie.scenes.count + 1)"
            while doc.movie.scenes.contains(where: { $0.id == id }) { id += "b" }
            doc.movie.scenes.append(MovieScene(id: id, heading: "INT. NEW SCENE – DAY",
                                               sequence: doc.movie.scenes.last?.sequence ?? MovieSequence.wholeFilm.id))
            return true
        case .addLine(let scene):
            guard let i = doc.movie.scenes.firstIndex(where: { $0.id == scene }), let first = doc.movie.characters.first else { return false }
            doc.movie.scenes[i].dialogue.append(DialogueLine(character: first.id, text: ""))
            return true
        case .removeLine(let scene, let line):
            guard let i = doc.movie.scenes.firstIndex(where: { $0.id == scene }),
                  doc.movie.scenes[i].dialogue.contains(where: { $0.id.uuidString == line }) else { return false }
            doc.movie.scenes[i].dialogue.removeAll { $0.id.uuidString == line }
            return true

        // Shot list
        case .press("writeShots"):
            let scenes = doc.movie.scenes(inSequence: doc.sequence)
            guard !doc.isBusy, !scenes.isEmpty else { return false }
            movies.requestShots(doc, scenes: doc.sequence == nil ? nil : scenes.map(\.id))
            return true
        case .press("approveShots"):
            guard !doc.isApproved(.shots), !doc.isBusy, !doc.scopeShots.isEmpty else { return false }
            doc.approve(.shots)
            return true
        case .rewriteSceneShots(let id):
            guard !doc.isBusy, doc.movie.scenes.contains(where: { $0.id == id }) else { return false }
            movies.requestShots(doc, scenes: [id])
            return true
        case .moveShot(let id, let offset):
            // Within its scene.
            guard let i = doc.movie.shots.firstIndex(where: { $0.id.uuidString == id }) else { return false }
            let j = i + offset
            guard doc.movie.shots.indices.contains(j), doc.movie.shots[j].scene == doc.movie.shots[i].scene else { return false }
            doc.movie.shots.swapAt(i, j)
            return true
        case .removeShot(let id):
            guard doc.movie.shots.contains(where: { $0.id.uuidString == id }) else { return false }
            doc.movie.shots.removeAll { $0.id.uuidString == id }
            return true
        default:
            return nil
        }
    }

    /// A new character with an id of its own.
    private func addCharacter(_ doc: MovieDocument, _ c: MovieCharacter) {
        var c = c
        var id = c.id.isEmpty ? "character-\(doc.movie.characters.count + 1)" : c.id
        while doc.movie.characters.contains(where: { $0.id == id }) { id += "b" }
        c.id = id
        doc.movie.characters.append(c)
    }
}
