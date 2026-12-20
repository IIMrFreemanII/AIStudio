import AIStudioLibrary
import AppKit
import Foundation
import MetalGraphicsLib
import MGStudios
import MGSurfaces
import MovieCore
import MovieStudio

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// The sound stages' pages: Voices and Sound (docs/metalgraphics-migration-plan.md, phase 5.7).
extension MoviesBridge {
    // MARK: Voices

    func syncVoices(_ doc: MovieDocument) {
        guard let movies else { return }
        let ws = self.ws
        let m = doc.movie
        let approved = doc.isApproved(.voices)
        let speaking = movies.speakingCharacters(m)
        let lines = m.lineCount(in: doc.sequence)
        let silent = m.silentLines(in: doc.sequence)
        let noVoice = speaking.filter { $0.selectedVoiceSampleFile == nil }.count
        put(ws, \.pageTitle, "Voices" + (doc.scopeTitle.map { " · " + $0 } ?? ""))
        put(ws, \.pageSubtitle, lines == 0 ? "No one speaks in this film: nothing to voice."
            : m.videoEngine.makesSound
            ? "MiniMax H3 speaks the lines inside each clip, in the voice you choose for each character here."
            : "\(lines - silent) of \(lines) lines are spoken. Each character's lines use the voice you choose for them.")
        put(ws, \.voiceEngineChoices, VoiceEngine.allCases.map { MovieChoice(id: $0.rawValue, title: $0.title, checked: $0 == m.voiceEngine) })
        put(ws, \.voiceEngineTitle, m.voiceEngine.title)
        self.sync("ws.voiceEngine", ws, \.voiceEngine, m.voiceEngine.rawValue) { v in
            if let e = VoiceEngine(rawValue: v), !doc.isBusy { doc.movie.voiceEngine = e }
        }
        put(ws, \.voiceEngineTitle, doc.movie.voiceEngine.title)
        put(ws, \.makeVoices, MovieButton(
            noVoice > 0 ? "Make Voices…" : "Retake Voices…",
            enabled: !doc.isBusy && !speaking.isEmpty,
            help: noVoice > 0 ? "A voice for each speaking character without one (you see the cost first)"
                : "A new voice take for every speaking character",
            prominent: noVoice > 0))
        put(ws, \.speakLines, MovieButton(
            silent > 0 ? (silent == lines ? "Speak Lines…" : "Speak Missing Lines…") : "Retake Lines…",
            enabled: !doc.isBusy && lines > 0 && noVoice == 0,
            help: noVoice > 0 ? "Choose a voice for every speaking character first"
                : silent > 0 ? "Speaks each line without a take, in its character's voice (you see the cost first)"
                : "A new take of every line",
            prominent: noVoice == 0 && silent > 0,
            shown: lines > 0))
        put(ws, \.approveVoices, MovieButton(
            approved ? "Approved" : "Approve Voices",
            enabled: !approved && !doc.isBusy,
            help: m.videoEngine.makesSound ? "Locks the voices in; the clips speak the lines next"
                : silent > 0 ? "\(silent) line\(silent == 1 ? "" : "s") without a take will be silent (and not lip-synced)"
                : "Locks the lines in; talking shots are animated from them next",
            prominent: true))
        put(ws, \.voicesEmpty, speaking.isEmpty)

        let voices = speaking.map { c -> (String, AnyObject) in
            let id = "char:" + c.id
            let item: MovieCharacterItem = self.item(id) { MovieCharacterItem(id: c.id) }
            self.watch(id, item.__observers(named: "*"))
            put(item, \.name, c.name)
            put(item, \.makeTitle, c.voiceSamples.isEmpty ? "Make Voice…" : "Another Take…")
            put(item, \.hasTakes, !c.voiceSamples.isEmpty)
            self.sync(id + ".voice", item, \.voice, c.voice) { v in
                if let i = doc.movie.characters.firstIndex(where: { $0.id == c.id }) { doc.movie.characters[i].voice = v }
            }
            let owner = "voice:" + c.id
            let takes = self.takeItems(doc, owner: owner, takes: c.voiceSamples, selected: c.selectedVoiceSample, pixels: 0, sound: true)
            self.store.setList(owner + ".takes", takes.map(\.0), items: takes)
            return (id, item)
        }
        self.store.setList("voices", voices.map(\.0), items: voices)

        let index = m.shotIndex
        let incoming = MovieVoices.incoming(m)
        let cards = doc.scopeShots.filter { !$0.dialogue.isEmpty }.map { shot -> (String, AnyObject) in
            let sid = shot.id.uuidString
            let id = "shot:" + sid
            let item: MovieShotItem = self.item(id) { MovieShotItem(id: sid) }
            let number = (index[shot.id] ?? 0) + 1
            put(item, \.number, number)
            put(item, \.info, [shot.framing, MovieFormat.seconds(shot.duration)].filter { !$0.isEmpty }.joined(separator: " · "))
            put(item, \.talking, shot.talking)
            put(item, \.lipSyncBadgeHelp, m.lipSync ? "The speaker is on screen: this shot is animated from its lines"
                : "Lip-sync is off for this movie (Shots page)")
            let needed = MovieVoices.neededDuration(shot, incoming: incoming[shot.id] ?? 0, canCarry: MovieVoices.canCarry(number - 1, in: m))
            put(item, \.needs, needed.map { $0 > shot.duration + 0.05 ? "Lines need \(MovieFormat.seconds(($0 * 10).rounded(.up) / 10))" : "" } ?? "")
            let lineRows = shot.dialogue.map { line -> (String, AnyObject) in
                let lid = line.id.uuidString
                let key = "sline:" + sid + ":" + lid
                let l: MovieShotLineItem = self.item(key) { MovieShotLineItem(id: lid) }
                put(l, \.shot, sid)
                put(l, \.speaker, m.character(line.character)?.name ?? line.character)
                put(l, \.text, line.text)
                put(l, \.delivery, line.delivery)
                let (marks, help) = Self.marks(line)
                put(l, \.marks, marks)
                put(l, \.marksHelp, help)
                put(l, \.hasTakes, !line.takes.isEmpty)
                let owner = "line:" + sid + ":" + lid
                let takes = self.takeItems(doc, owner: owner, takes: line.takes, selected: line.selectedTake, pixels: 0, sound: true)
                self.store.setList(owner + ".takes", takes.map(\.0), items: takes)
                return (key, l)
            }
            self.store.setList(id + ".lines", lineRows.map(\.0), items: lineRows)
            return (id, item)
        }
        self.store.setList("lines", cards.map(\.0), items: cards)
    }

    /// A line's marks: off screen or voice-over, a J or L cut ("OFF  J −0.5 s  L →"), and what they mean.
    static func marks(_ line: DialogueLine) -> (String, String) {
        var marks: [String] = [], help: [String] = []
        if line.mode != .onScreen {
            marks.append(line.mode.mark)
            help.append(line.mode == .offScreen ? "Spoken off screen: heard, not lip-synced" : "Voice-over: heard over the picture, not lip-synced")
        }
        if line.lead > 0 {
            marks.append("J −\(MovieFormat.seconds(line.lead))")
            help.append("A J cut: it starts over the end of the shot before")
        }
        if line.carry {
            marks.append("L →")
            help.append("An L cut: it runs on over the next shot")
        }
        return (marks.joined(separator: "  "), help.joined(separator: "\n"))
    }

    // MARK: Sound

    func syncSound(_ doc: MovieDocument) {
        let ws = self.ws
        // The page's cues follow the scenes (a long scene's score in parts), as its SwiftUI page did on appearing.
        if self.once("sound.cues") {
            let cues = MovieSound.cues(for: doc.movie)
            if cues != doc.movie.music { doc.movie.music = cues }
        }
        let m = doc.movie
        let approved = doc.isApproved(.sound)
        let shots = doc.scopeShots
        let index = m.shotIndex
        let withFX = shots.filter { MovieSound.effectsPrompt($0) != nil }
        let fxMissing = withFX.filter { $0.sounds.isEmpty }.count
        let sceneIDs = Set(doc.scopeScenes.map(\.id))
        let music = m.music.filter { sceneIDs.contains($0.scene) }
        let musicMissing = music.filter { $0.takes.isEmpty }.count
        let h3 = m.videoEngine.makesSound
        put(ws, \.pageTitle, "Sound" + (doc.scopeTitle.map { " · " + $0 } ?? ""))
        put(ws, \.pageSubtitle, h3 ? "The clips carry their own effects (MiniMax H3); music for "
            + "\(music.count - musicMissing) of \(music.count) scenes, which is optional."
            : "Effects for \(withFX.count - fxMissing) of \(withFX.count) shots, music for "
            + "\(music.count - musicMissing) of \(music.count) scenes. Both are optional.")
        put(ws, \.makeEffects, MovieButton(
            fxMissing > 0 ? "Make Effects…" : "Retake Effects…",
            enabled: !doc.isBusy && !withFX.isEmpty,
            help: withFX.isEmpty ? "No shot has a sound prompt (add one below)"
                : "Sound effects for each shot with a sound prompt and no take (you see the cost first)",
            prominent: fxMissing > 0, shown: !h3))
        put(ws, \.makeMusic, MovieButton(
            musicMissing > 0 ? "Make Music…" : "Retake Music…",
            enabled: !doc.isBusy && !music.isEmpty,
            help: "A piece of music for each scene without one (you see the cost first)",
            prominent: musicMissing > 0))
        put(ws, \.approveSound, MovieButton(
            approved ? "Approved" : "Approve Sound",
            enabled: !approved && !doc.isBusy,
            help: "Locks the sound in; the edit mixes it with the voices under the picture",
            prominent: true))
        self.sync("ws.mixDialogue", ws, \.mixDialogue, m.mix.dialogue) { doc.movie.mix.dialogue = $0 }
        self.sync("ws.mixEffects", ws, \.mixEffects, m.mix.effects) { doc.movie.mix.effects = $0 }
        self.sync("ws.mixMusic", ws, \.mixMusic, m.mix.music) { doc.movie.mix.music = $0 }
        self.sync("ws.mixDuck", ws, \.mixDuck, m.mix.duck) { doc.movie.mix.duck = $0 }
        let mix = doc.movie.mix
        self.onChange("mix", "\(mix.dialogue)|\(mix.effects)|\(mix.music)|\(mix.duck)") {
            if doc.isApproved(.edit) { doc.reopen(.edit) }
        }

        let cues = music.map { cue -> (String, AnyObject) in
            let id = "cue:" + cue.id
            let item: MovieMusicItem = self.item(id) { MovieMusicItem(id: cue.id) }
            self.watch(id, item.__observers(named: "*"))
            let scene = m.scenes.first { $0.id == cue.scene }?.heading ?? cue.scene
            put(item, \.heading, cue.part > 1 ? "\(scene) · part \(cue.part)" : scene)
            put(item, \.seconds, MovieFormat.seconds(MovieSound.cueSeconds(cue, in: m)))
            put(item, \.makeTitle, cue.takes.isEmpty ? "Make Music…" : "Another Take…")
            put(item, \.hasTakes, !cue.takes.isEmpty)
            self.sync(id + ".prompt", item, \.prompt, cue.prompt) { v in
                if let i = doc.movie.music.firstIndex(where: { $0.id == cue.id }) { doc.movie.music[i].prompt = v }
            }
            let owner = "music:" + cue.id
            let takes = self.takeItems(doc, owner: owner, takes: cue.takes, selected: cue.selected, pixels: 0, sound: true)
            self.store.setList(owner + ".takes", takes.map(\.0), items: takes)
            return (id, item)
        }
        self.store.setList("music", cues.map(\.0), items: cues)

        let effects = shots.map { shot -> (String, AnyObject) in
            let sid = shot.id.uuidString
            let id = "shot:" + sid
            let item: MovieShotItem = self.item(id) { MovieShotItem(id: sid) }
            self.watch(id, item.__observers(named: "*"))
            put(item, \.number, (index[shot.id] ?? 0) + 1)
            put(item, \.durationText, MovieFormat.seconds(shot.duration))
            put(item, \.canEffects, MovieSound.effectsPrompt(shot) != nil)
            put(item, \.hasSounds, !shot.sounds.isEmpty)
            put(item, \.effectsHelp, shot.sounds.isEmpty ? "Make this shot's sound effects (you see the cost first)"
                : "Another take of this shot's sound effects (you see the cost first)")
            self.sync(id + ".sfx", item, \.sfx, shot.sfx) { v in
                if let i = doc.movie.shots.firstIndex(where: { $0.id == shot.id }) { doc.movie.shots[i].sfx = v }
            }
            let owner = "effects:" + sid
            let takes = self.takeItems(doc, owner: owner, takes: shot.sounds, selected: shot.selectedSound, pixels: 0, sound: true)
            self.store.setList(owner + ".takes", takes.map(\.0), items: takes)
            return (id, item)
        }
        self.store.setList("effects", effects.map(\.0), items: effects)
    }

    // MARK: Their buttons

    func performSound(_ action: MoviesAction, _ doc: MovieDocument) -> Bool? {
        guard let movies else { return nil }
        switch action {
        case .press("makeVoices"):
            guard doc.stage == .voices, !doc.isBusy, !movies.speakingCharacters(doc.movie).isEmpty else { return false }
            movies.requestVoiceSamples(doc)
            return true
        case .press("speakLines"):
            let speaking = movies.speakingCharacters(doc.movie)
            guard doc.stage == .voices, !doc.isBusy, doc.movie.lineCount(in: doc.sequence) > 0,
                  !speaking.contains(where: { $0.selectedVoiceSampleFile == nil }) else { return false }
            movies.requestLines(doc)
            return true
        case .press("approveVoices"):
            guard doc.stage == .voices, !doc.isApproved(.voices), !doc.isBusy else { return false }
            doc.approve(.voices)
            doc.stage = .video
            return true
        case .press("makeEffects"):
            guard doc.stage == .sound, !doc.isBusy, !doc.movie.videoEngine.makesSound,
                  doc.scopeShots.contains(where: { MovieSound.effectsPrompt($0) != nil }) else { return false }
            movies.requestEffects(doc)
            return true
        case .press("makeMusic"):
            let scenes = Set(doc.scopeScenes.map(\.id))
            guard doc.stage == .sound, !doc.isBusy, doc.movie.music.contains(where: { scenes.contains($0.scene) }) else { return false }
            movies.requestMusic(doc)
            return true
        case .press("approveSound"):
            guard doc.stage == .sound, !doc.isApproved(.sound), !doc.isBusy else { return false }
            doc.approve(.sound)
            doc.stage = .edit
            return true
        case .editTemplate("voice"):
            let engine = doc.movie.voiceEngine
            movies.editMovieTemplate(MovieVoices.TemplateName.sample(engine), for: doc) { MovieVoices.sampleTemplate(engine: engine) }
            return true
        case .editTemplate("line"):
            let engine = doc.movie.voiceEngine
            movies.editMovieTemplate(MovieVoices.TemplateName.line(engine), for: doc) { MovieVoices.lineTemplate(engine: engine) }
            return true
        case .makeVoice(let id):
            guard !doc.isBusy, doc.movie.characters.contains(where: { $0.id == id }) else { return false }
            movies.requestVoiceSamples(doc, characters: [id])
            return true
        case .speakShot(let id):
            guard !doc.isBusy, let shot = UUID(uuidString: id), doc.movie.shots.contains(where: { $0.id == shot }) else { return false }
            movies.requestLines(doc, shots: [shot])
            return true
        case .makeCue(let id):
            guard !doc.isBusy, doc.movie.music.contains(where: { $0.id == id }) else { return false }
            movies.requestMusic(doc, scenes: [id])
            return true
        case .makeShotEffects(let id):
            guard !doc.isBusy, let shot = UUID(uuidString: id),
                  let s = doc.movie.shots.first(where: { $0.id == shot }), MovieSound.effectsPrompt(s) != nil else { return false }
            movies.requestEffects(doc, shots: [shot])
            return true
        default:
            return nil
        }
    }
}
