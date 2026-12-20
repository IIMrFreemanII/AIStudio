import AIStudioLibrary
import AppKit
import AVFoundation
import Foundation
import MetalGraphicsLib
import MGStudios
import MGSurfaces
import MovieCore
import MovieStudio

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// The video stages' pages: Shots (the clips) and Edit (docs/metalgraphics-migration-plan.md, phase 5.7), as
/// `MovieClipsPage`/`MovieEditPage` in MovieStudio's SwiftUI did. The edit's player, timeline and the page's own state
/// are `MovieEditPlayback.shared`'s.
extension MoviesBridge {
    // MARK: Shots (the clips)

    func syncClips(_ doc: MovieDocument) {
        guard let movies else { return }
        let ws = self.ws
        let m = doc.movie
        let engine = m.videoEngine
        let shots = doc.scopeShots
        let index = m.shotIndex
        let ready = m.videosAreReady(in: doc.sequence)
        let missing = shots.filter { !$0.hasClip(by: engine) }.count
        let done = shots.count - missing
        let approved = doc.isApproved(.video)
        put(ws, \.pageTitle, "Shots" + (doc.scopeTitle.map { " · " + $0 } ?? ""))
        put(ws, \.pageSubtitle, engine == .wan22
            ? "\(done) of \(shots.count) shots have a clip. Each is animated from its keyframe."
            : "\(done) of \(shots.count) shots have a MiniMax H3 clip, with its own sound.")
        put(ws, \.makeClips, MovieButton(
            missing > 0 ? (done == 0 ? "Make Clips…" : "Make Missing Clips…") : "Retake All…",
            enabled: !doc.isBusy && !shots.isEmpty,
            help: missing > 0 ? "One clip for each shot without one from this engine (you see the cost first)"
                : "A new take for every shot; the chosen ones stay until you pick another",
            prominent: missing > 0))
        put(ws, \.videoEngineChoices, VideoEngine.allCases.map { MovieChoice(id: $0.rawValue, title: $0.title, checked: $0 == engine) })
        put(ws, \.videoEngineTitle, engine.title)
        self.sync("clips.engine", ws, \.videoEngine, engine.rawValue) { v in
            guard let e = VideoEngine(rawValue: v), e != doc.movie.videoEngine, !doc.isBusy else { return }
            doc.movie.videoEngine = e
            doc.movie.reopen(.video)
        }
        let h3 = doc.movie.videoEngine == .minimaxH3
        let speed = h3 ? doc.movie.clipSpeed.rawValue : (doc.movie.fastClips ? "fast" : "quality")
        self.sync("clips.speed." + doc.movie.videoEngine.rawValue, ws, \.clipSpeed, speed) { v in
            guard !doc.isBusy, let s = ClipSpeed(rawValue: v) else { return }
            // Wan 2.2 has no Fastest: choosing here clears it.
            doc.movie.clipSpeed = h3 ? s : (s == .quality ? .quality : .fast)
        }
        put(ws, \.clipSpeedHelp, h3
            ? "Fastest for drafts (AnyFlow 2.0, 4 steps, about 0.6× Fast's GPU time); Fast for iterating (8 steps); Quality for the final render (49 steps, about 6× the GPU time)."
            : "Fast for iterating (Lightning, 4 steps); Quality for the final render (40 steps, about 10× the GPU time).")
        put(ws, \.finalRender, MovieButton(
            "Final Render in Quality…", enabled: !doc.isBusy && !shots.isEmpty,
            help: "Makes each shot's chosen Fast clip again in Quality with the same seed (you see the cost first); the Quality take becomes the chosen one and the Fast take stays"))
        put(ws, \.lipSyncShown, !h3)
        self.sync("clips.lipSync", ws, \.lipSync, doc.movie.lipSync) { v in
            if !doc.isBusy { doc.movie.lipSync = v }
        }
        let lip = doc.movie.lipSyncEngine
        put(ws, \.lipSyncEngineChoices, LipSyncEngine.allCases.map { MovieChoice(id: $0.rawValue, title: $0.title, checked: $0 == lip) })
        put(ws, \.lipSyncEngineTitle, lip.title)
        self.sync("clips.lipSyncEngine", ws, \.lipSyncEngine, lip.rawValue) { v in
            guard let e = LipSyncEngine(rawValue: v), e != doc.movie.lipSyncEngine, !doc.isBusy else { return }
            doc.movie.lipSyncEngine = e
            movies.fitShotsToLines(doc)
        }
        put(ws, \.approveClips, MovieButton(
            approved ? "Approved" : "Approve Shots", enabled: !approved && !doc.isBusy && ready,
            help: ready ? "Locks the clips in; their sound effects and music come next" : "Every shot needs a chosen clip first",
            prominent: true))
        let aspect = Self.videoAspect(doc.movie)
        put(ws, \.previewAspect, aspect)
        put(ws, \.clipHeight, ((ws.cardWidth - 24) / aspect).rounded())

        // The scenes' grids of clip cards.
        var groups: [(String, AnyObject)] = []
        for scene in doc.scopeScenes {
            let sceneShots = doc.scopeShots.filter { $0.scene == scene.id }
            guard !sceneShots.isEmpty else { continue }
            let gid = "group:" + scene.id
            let group: MovieGroupItem = self.item(gid) { MovieGroupItem(id: gid) }
            put(group, \.heading, scene.heading)
            groups.append((gid, group))
            var cells: [String] = []
            for shot in sceneShots {
                guard let i = index[shot.id] else { continue }
                let id = "shot:" + shot.id.uuidString
                let item: MovieShotItem = self.item(id) { MovieShotItem(id: shot.id.uuidString) }
                self.watch(id, item.__observers(named: "*"))
                self.syncClipCard(doc, shot, number: i + 1, item)
                cells.append(id)
            }
            self.store.setList(gid + ".rows", self.gridRows(cells))
        }
        self.store.setList("groups", groups.map(\.0), items: groups)
    }

    private func syncClipCard(_ doc: MovieDocument, _ shot: Shot, number: Int, _ item: MovieShotItem) {
        guard let movies else { return }
        let m = doc.movie
        let id = shot.id.uuidString
        put(item, \.number, number)
        put(item, \.info, [shot.framing, shot.camera, MovieFormat.seconds(shot.duration)].filter { !$0.isEmpty }.joined(separator: " · "))
        // The mode its clip was made in.
        var mode = "", modeHelp = "", quality = false
        if let take = shot.selectedVideoTake, let engine = take.engine,
           engine == VideoEngine.minimaxH3.rawValue || MovieClips.hasMode(shot, in: m) {
            let q = take.fast == false, h3 = engine == VideoEngine.minimaxH3.rawValue, fastest = take.fastest == true
            mode = q ? "Quality" : fastest ? "Fastest" : "Fast"
            modeHelp = h3 ? (q ? "Made in MiniMax H3's Quality mode (49 steps)"
                             : fastest ? "Made in MiniMax H3's Fastest mode (AnyFlow 2.0, 4 steps)"
                             : "Made in MiniMax H3's Fast mode (Turbo LoRA, 8 steps)")
                : (q ? "Made in Wan 2.2's Quality mode (40 steps with guidance)" : "Made in Wan 2.2's Fast mode (Lightning LoRA, 4 steps)")
        }
        if let take = shot.selectedVideoTake, take.engine == m.videoEngine.rawValue, take.fast != false, MovieClips.hasMode(shot, in: m) {
            quality = true
        }
        put(item, \.mode, mode)
        put(item, \.modeHelp, modeHelp)
        put(item, \.qualityShown, quality)
        put(item, \.retakeHelp, shot.videos.isEmpty ? "Make this shot's clip (you see the cost first)" : "Another take of this clip (you see the cost first)")
        // The chosen clip, or the keyframe it will start from.
        let clip = shot.selectedVideoTake.map { movies.movieStore.url(doc.id, relative: $0.file).path } ?? ""
        if clip != item.clip {
            item.clip = clip
            item.playing = false
        }
        let poster = shot.selectedVideoTake.map { $0.poster ?? "" } ?? shot.selectedKeyframeFile ?? ""
        if poster.isEmpty {
            put(item, \.hasPoster, false)
        } else {
            self.picture(movies.movieStore.url(doc.id, relative: poster), pixels: 840) { [weak item] image in
                guard let item, item.poster !== image else { return }
                item.poster = image
                item.hasPoster = true
            }
        }
        let takes = shot.videos.count > 1
        put(item, \.clipTakes, takes)
        let owner = "clip:" + id
        let strip = takes ? self.takeItems(doc, owner: owner, takes: shot.videos, selected: shot.selectedVideo, pixels: 216, sound: false) : []
        self.store.setList(owner + ".takes", strip.map(\.0), items: strip)
        self.sync("shot.\(id).motion", item, \.motionPrompt, shot.motionPrompt) { v in
            guard let j = doc.movie.shots.firstIndex(where: { $0.id == shot.id }) else { return }
            doc.movie.shots[j].motionPrompt = v
            if doc.movie.isApproved(.video, in: doc.movie.sequence(of: doc.movie.shots[j])), !doc.isBusy {
                doc.reopen(.video, shot: shot.id)
            }
        }
        var fromClip = false
        if case .lastFrame? = MovieShots.ends(for: shot, in: m)?.start { fromClip = true }
        put(item, \.fromClip, fromClip)
        put(item, \.starts, fromClip ? "From shot \(number - 1)'s last frame to its keyframe" : "From its keyframe")
        put(item, \.startsHelp, fromClip ? "Continues the shot before without a cut, ending where this shot was planned"
            : "Starts on the chosen keyframe")
        if shot.talking {
            let synced = MovieShots.usesLipSync(shot, in: m)
            put(item, \.lipSync, synced ? "lip-synced" : "no lip-sync")
            put(item, \.lipSyncHelp, synced ? "A talking shot: animated from its lines by Wan 2.2 S2V, the lips in sync"
                : m.lipSync ? "A talking shot with no spoken lines yet (Voices): animated like the others"
                : "Lip-sync is off on this page: animated like the others")
        } else {
            put(item, \.lipSync, "")
        }
    }

    static func videoAspect(_ m: MovieProject) -> Float {
        let s = m.aspect.videoSize
        return Float(s.width) / Float(max(s.height, 1))
    }

    /// The shots page went: its clip players stop (their items, and with them the players, go with the page).
    func clipsPageClosed() {}

    // MARK: Edit

    func syncEdit(_ doc: MovieDocument) {
        guard let movies, let app else { return }
        let ws = self.ws
        let m = doc.movie
        let p = MovieEditPlayback.shared
        if p.movieID != doc.id {
            p.reset()
            p.movieID = doc.id
        }
        if self.store.editPreview !== p.host { self.store.editPreview = p.host }
        p.onTick = { [weak self] in self?.editTicked() }
        // The viewer covers the window: nothing plays under it.
        if app.isViewerOpen, p.isPlaying { p.pause() }

        // What the composition depends on: built again when it changes.
        let mix = m.mix
        let key = m.shots.map { s in
            "\(s.id)|\(s.selectedVideo?.uuidString ?? "-")|\(s.trimStart)|\(s.trimEnd)|\(s.transition.rawValue)|"
                + "\(s.selectedSound?.uuidString ?? "-")|" + s.dialogue.map { $0.selectedTake?.uuidString ?? "-" }.joined(separator: ",")
        } + m.music.map { "\($0.id)|\($0.selected?.uuidString ?? "-")" } + ["mix|\(mix.dialogue)|\(mix.effects)|\(mix.music)|\(mix.duck)"]
        if self.once("edit.build") {
            self.rebuildEdit(doc)
            self.onChange("edit.key", AnyHashable(key)) {}
        } else {
            self.onChange("edit.key", AnyHashable(key)) { self.rebuildEdit(doc) }
        }

        let timeline = p.timeline
        let hasClips = !(timeline?.clips.isEmpty ?? true)
        let approved = doc.isApproved(.edit)
        put(ws, \.pageTitle, "Edit")
        put(ws, \.pageSubtitle, "Drag clips to reorder, drag their edges to trim, choose how each starts. Then export the film.")
        put(ws, \.codecChoices, MovieComposer.Codec.allCases.map { MovieChoice(id: $0.rawValue, title: $0.title, checked: $0 == p.codec) })
        self.sync("edit.codec", ws, \.codec, p.codec.rawValue) { v in
            if let c = MovieComposer.Codec(rawValue: v) { p.codec = c }
        }
        let several = m.sequences.count > 1
        put(ws, \.exportSequenceShown, several)
        put(ws, \.exportSequences, several ? m.sequences.enumerated().map { i, q in
            MovieChoice(id: q.id, title: q.chapterTitle(number: i + 1) + "…",
                        enabled: !doc.isBusy && m.shots(inSequence: q.id).contains { $0.selectedVideoTake != nil })
        } : [])
        put(ws, \.export, MovieButton(
            "Export…", enabled: !doc.isBusy && hasClips,
            help: several ? "Writes the film as an MP4 with a chapter per sequence (on this Mac, free)" : "Writes the film as an MP4 (on this Mac, free)",
            prominent: true))
        put(ws, \.export4K, !doc.isBusy && hasClips)
        put(ws, \.lastExport, doc.lastExport?.lastPathComponent ?? "")
        put(ws, \.approveEdit, MovieButton(
            approved ? "Approved" : "Approve Edit",
            enabled: !approved && !doc.isBusy && hasClips && m.editIsApprovable,
            help: m.editIsApprovable ? "Marks the cut as final" : "Every sequence's sound must be approved first"))
        let aspect = Self.videoAspect(m)
        put(ws, \.previewAspect, aspect)
        put(ws, \.previewHeight, min(460, max(ws.pageWidth, 320) / aspect).rounded())
        put(ws, \.previewReady, p.hasItem)
        put(ws, \.buildError, p.buildError ?? "")
        put(ws, \.timelineShown, timeline != nil)
        put(ws, \.missing, (timeline?.missing.isEmpty ?? true) ? "" : "\(timeline?.missing.count ?? 0) shots have no clip")
        self.sync("edit.burn", ws, \.burnSubtitles, m.mix.burnSubtitles) { doc.movie.mix.burnSubtitles = $0 }
        self.sync("edit.speakers", ws, \.speakerNames, m.mix.speakerNames) { doc.movie.mix.speakerNames = $0 }
        self.sync("edit.zoom", ws, \.zoom, p.zoom) { p.zoom = min(max($0, 30), 240) }
        put(ws, \.selectedClip, p.selected?.uuidString ?? "")
        self.editTicked()

        // The timeline's contents and posters.
        if let timeline {
            let index = m.shotIndex
            let trims = Dictionary(m.shots.map { ($0.id, $0.trimEnd) }, uniquingKeysWith: { a, _ in a })
            let content = MovieTimelineContent(
                clips: timeline.clips.map { c in
                    MovieTimelineClip(id: c.shot.uuidString, number: (index[c.shot] ?? 0) + 1, start: c.start, duration: c.duration,
                                      sourceDuration: c.sourceDuration, trimStart: c.trimStart, trimEnd: trims[c.shot] ?? 0,
                                      transition: c.transition.rawValue,
                                      poster: c.poster.map { movies.movieStore.url(doc.id, relative: $0).path } ?? "")
                },
                sounds: timeline.sounds.map { s in
                    MovieTimelineSound(id: s.id, kind: s.kind.rawValue, track: s.track, start: s.start, duration: s.duration, label: s.label)
                },
                duration: timeline.duration)
            put(ws, \.timeline, content)
            for clip in content.clips where !clip.poster.isEmpty && ws.timelinePosters[clip.poster] == nil {
                let path = clip.poster
                self.picture(URL(fileURLWithPath: path), pixels: 240) { [weak ws] image in
                    guard let ws, ws.timelinePosters[path] !== image else { return }
                    ws.timelinePosters[path] = image
                }
            }
        } else {
            put(ws, \.timeline, MovieTimelineContent())
        }

        // The selected clip's inspector.
        if let id = p.selected, let i = m.shotIndex[id], let clip = timeline?.clips.first(where: { $0.shot == id }) {
            let shot = m.shots[i]
            let startRoom = max(0.01, clip.sourceDuration - MovieTimeline.minimumClip - shot.trimEnd)
            let endRoom = max(0.01, clip.sourceDuration - MovieTimeline.minimumClip - shot.trimStart)
            self.store.setList("inspector", [String(format: "inspector:%@|%.2f|%.2f", id.uuidString, startRoom, endRoom)])
            put(ws, \.inspectorShown, true)
            put(ws, \.inspectorTitle, "Shot \(i + 1)")
            put(ws, \.transitionChoices, ShotTransition.allCases.map { MovieChoice(id: $0.rawValue, title: $0.title, checked: $0 == shot.transition) })
            put(ws, \.transitionTitle, shot.transition.title)
            let sid = id.uuidString
            func edit(_ change: (inout Shot) -> Void) {
                guard let j = doc.movie.shots.firstIndex(where: { $0.id == id }) else { return }
                change(&doc.movie.shots[j])
                doc.movie.reopen(.edit)
            }
            self.sync("insp.\(sid).transition", ws, \.transition, shot.transition.rawValue) { v in
                if let t = ShotTransition(rawValue: v) { edit { $0.transition = t } }
            }
            self.sync("insp.\(sid).trimStart", ws, \.trimStart, shot.trimStart) { v in
                edit { $0.trimStart = (min(max(v, 0), startRoom) * 100).rounded() / 100 }
            }
            self.sync("insp.\(sid).trimEnd", ws, \.trimEnd, shot.trimEnd) { v in
                edit { $0.trimEnd = (min(max(v, 0), endRoom) * 100).rounded() / 100 }
            }
            put(ws, \.playsText, "plays \(MovieFormat.seconds((clip.duration * 100).rounded() / 100)) of \(MovieFormat.seconds((clip.sourceDuration * 100).rounded() / 100))")
        } else {
            self.store.setList("inspector", [])
            put(ws, \.inspectorShown, false)
        }
    }

    /// The timeline and the composition, built again from the movie, keeping the playhead.
    private func rebuildEdit(_ doc: MovieDocument) {
        guard let movies else { return }
        let p = MovieEditPlayback.shared
        p.building?.cancel()
        p.building = Task { @MainActor [weak self] in
            let t = await movies.movieTimeline(doc)
            guard !Task.isCancelled, p.movieID == doc.id else { return }
            p.timeline = t
            if t.clips.isEmpty {
                p.install(nil)
                p.buildError = "No shot has a chosen clip yet (Shots)."
            } else {
                do {
                    let c = try await MovieComposer.build(t, folder: movies.movieStore.folder(doc.id), size: doc.movie.videoSize)
                    guard !Task.isCancelled, p.movieID == doc.id else { return }
                    let item = AVPlayerItem(asset: c.asset)
                    item.videoComposition = c.video
                    item.audioMix = c.audioMix
                    p.install(item)
                    p.buildError = nil
                } catch {
                    p.buildError = "\(error)"
                }
            }
            p.building = nil
            self?.scheduleMirror()
        }
    }

    /// The playhead, the clock, the play button and the subtitle, as the film plays (only what changed is written).
    func editTicked() {
        let p = MovieEditPlayback.shared
        let ws = self.ws
        let position = p.position
        self.write {
            put(ws, \.position, position)
            put(ws, \.playing, p.isPlaying)
            put(ws, \.clock, "\(MovieEditPlayback.clock(position)) / \(MovieEditPlayback.clock(p.duration))")
            let line = p.subtitle(at: position)
            put(ws, \.subtitle, line ?? "")
            p.setSubtitle(line)
        }
    }

    /// The shot has a clip on the edit's timeline (what its drags, its edges and its menu act on).
    func onTimeline(_ shot: String) -> Bool {
        self.ws.timeline.clips.contains { $0.id.caseInsensitiveCompare(shot) == .orderedSame }
    }

    /// The edit page went: its player stops.
    func editPageClosed() {
        let p = MovieEditPlayback.shared
        p.pause()
        p.onTick = nil
    }

    // MARK: Their buttons

    func performVideo(_ action: MoviesAction, _ doc: MovieDocument) -> Bool? {
        guard let movies else { return nil }
        let p = MovieEditPlayback.shared
        func shot(_ id: String) -> Shot? { UUID(uuidString: id).flatMap { u in doc.movie.shots.first { $0.id == u } } }
        switch action {
        case .press("makeClips"):
            guard !doc.isBusy, !doc.scopeShots.isEmpty else { return false }
            movies.requestClips(doc)
            return true
        case .press("finalRender"):
            guard !doc.isBusy, !doc.scopeShots.isEmpty else { return false }
            movies.requestFinalRender(doc)
            return true
        case .press("approveClips"):
            guard !doc.isApproved(.video), !doc.isBusy, doc.movie.videosAreReady(in: doc.sequence) else { return false }
            doc.approve(.video)
            doc.stage = .sound
            return true
        case .press("approveEdit"):
            guard self.ws.approveEdit.enabled else { return false }
            doc.approve(.edit)
            return true
        case .editTemplate("clip"):
            if doc.movie.videoEngine == .minimaxH3 {
                movies.editMovieTemplate(MovieH3.TemplateName.video, for: doc) { MovieH3.videoTemplate() }
            } else {
                movies.editMovieTemplate(MovieShots.TemplateName.shot, for: doc) { MovieShots.template() }
            }
            return true
        case .editTemplate("talking"):
            if doc.movie.videoEngine == .minimaxH3 {
                movies.editMovieTemplate(MovieH3.TemplateName.references, for: doc) { MovieH3.referencesTemplate() }
            } else {
                let engine = doc.movie.lipSyncEngine
                movies.editMovieTemplate(MovieShots.TemplateName.talking(engine), for: doc) { MovieShots.talkingTemplate(for: engine) }
            }
            return true
        case .retakeClip(let id):
            guard let s = shot(id), !doc.isBusy else { return false }
            movies.requestClips(doc, shots: [s.id])
            return true
        case .qualityClip(let id):
            guard let s = shot(id), let take = s.selectedVideoTake, !doc.isBusy else { return false }
            movies.requestClips(doc, shots: [s.id], fast: false, seeds: take.seed.map { [s.id: $0] } ?? [:], select: true)
            return true
        case .viewClips(let id), .openClip(let id):
            guard let s = shot(id), !s.videos.isEmpty else { return false }
            if p.isPlaying { p.pause() }
            movies.viewShotClips(doc, shot: s.id)
            return true
        case .playClip(let id):
            guard let item: MovieShotItem = self.store.item("shot:" + id), !item.clip.isEmpty else { return false }
            item.playing = true
            return true
        case .export:
            guard self.ws.export.enabled else { return false }
            movies.exportMovieAs(doc, codec: p.codec)
            return true
        case .export4K(let fast):
            guard self.ws.export4K else { return false }
            movies.exportMovieAs(doc, codec: .hevc, fourK: true, fourKFast: fast)
            return true
        case .exportSequence(let q):
            guard !doc.isBusy, doc.movie.sequences.contains(where: { $0.id == q }) else { return false }
            movies.exportMovieAs(doc, codec: p.codec, sequence: q)
            return true
        case .revealExport:
            guard let last = doc.lastExport else { return false }
            NSWorkspace.shared.activateFileViewerSelecting([last])
            return true
        case .togglePlay:
            guard p.hasItem else { return false }
            p.toggle()
            return true
        case .seek(let t):
            guard p.timeline != nil else { return false }
            p.seek(t)
            return true
        case .selectClip(let id):
            guard let u = UUID(uuidString: id), let clip = p.timeline?.clips.first(where: { $0.shot == u }) else { return false }
            p.selected = u
            p.seek(clip.start)
            return true
        case .openSound(let id):
            guard let sound = p.timeline?.sounds.first(where: { $0.id == id }) else { return false }
            if p.isPlaying { p.pause() }
            movies.openMovieViewer(doc, files: [sound.file], titles: [sound.label], index: 0)
            return true
        case .moveClip(let id, let before):
            // Only a clip on the timeline can be dragged.
            guard let u = UUID(uuidString: id), self.onTimeline(id), doc.movie.shots.contains(where: { $0.id == u }) else { return false }
            let target = before.isEmpty ? nil : UUID(uuidString: before)
            guard target != u else { return false }
            // One model call per drag: the shot moves, the edit's approval goes, the movie is saved.
            movies.moveShot(doc, u, before: target)
            return true
        case .trimClip(let id, let start, let end):
            guard let u = UUID(uuidString: id), self.onTimeline(id), let j = doc.movie.shots.firstIndex(where: { $0.id == u }) else { return false }
            doc.movie.shots[j].trimStart = (max(0, start) * 100).rounded() / 100
            doc.movie.shots[j].trimEnd = (max(0, end) * 100).rounded() / 100
            doc.movie.reopen(.edit)
            movies.saveMovie(doc)
            return true
        case .setTransition(let id, let raw):
            guard let u = UUID(uuidString: id), self.onTimeline(id), let t = ShotTransition(rawValue: raw),
                  let j = doc.movie.shots.firstIndex(where: { $0.id == u }) else { return false }
            doc.movie.shots[j].transition = t
            doc.movie.reopen(.edit)
            return true
        default:
            return nil
        }
    }
}
