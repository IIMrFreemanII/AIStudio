import AppKit
import AVFoundation
import MGDesign
import MLXDiffusionCore
import MovieCore
import SwiftUI
import StudioUI

// MARK: voices

/// Voices: a voice for each character who speaks (designed from their voice description), then every line spoken in
/// it. Talking shots are animated from these lines next, so their lips follow the words.
package struct MovieVoicesPage: View {
    @Environment(MoviesModel.self) private var model
    @Bindable package var doc: MovieDocument

    package var body: some View {
        let approved = doc.isApproved(.voices)
        let speaking = model.speakingCharacters(doc.movie)
        let lines = doc.movie.lineCount(in: doc.sequence)
        let silent = doc.movie.silentLines(in: doc.sequence)
        let noVoice = speaking.filter { $0.selectedVoiceSampleFile == nil }.count
        let index = doc.movie.shotIndex
        MoviePage(title: "Voices" + (doc.scopeTitle.map { " · " + $0 } ?? ""),
                  subtitle: lines == 0 ? "No one speaks in this film: nothing to voice."
                      : doc.movie.videoEngine.makesSound
                      ? "MiniMax H3 speaks the lines inside each clip, in the voice you choose for each character here."
                      : "\(lines - silent) of \(lines) lines are spoken. Each character's lines use the voice you choose for them.") {
            MGPicker(selection: $doc.movie.voiceEngine, options: VoiceEngine.allCases.map { ($0, $0.title) },
                     maxWidth: 220)
                .disabled(doc.isBusy)
                .mgHelp("Qwen3-TTS: 10 languages; a line keeps its character's voice but not its delivery. Breeze TTS "
                        + "2: English and Chinese, says each line as its delivery directs; for research and "
                        + "non-commercial use only. Either can speak in a voice the other made.")
                .mgTestAnchor("movie-voice-engine")
            Button(noVoice > 0 ? "Make Voices…" : "Retake Voices…") { model.requestVoiceSamples(doc) }
                .buttonStyle(.mg(noVoice > 0 ? .prominent : .bordered))
                .disabled(doc.isBusy || speaking.isEmpty)
                .mgHelp(noVoice > 0 ? "A voice for each speaking character without one (you see the cost first)"
                        : "A new voice take for every speaking character")
                .mgTestAnchor("movie-make-voices")
            if lines > 0 {
            Button(silent > 0 ? (silent == lines ? "Speak Lines…" : "Speak Missing Lines…") : "Retake Lines…") {
                model.requestLines(doc)
            }
            .buttonStyle(.mg(noVoice == 0 && silent > 0 ? .prominent : .bordered))
            .disabled(doc.isBusy || lines == 0 || noVoice > 0)
            .mgHelp(noVoice > 0 ? "Choose a voice for every speaking character first"
                    : silent > 0 ? "Speaks each line without a take, in its character's voice (you see the cost first)"
                    : "A new take of every line")
            .mgTestAnchor("movie-speak-lines")
            }
            Button("Edit Template") {
                let engine = doc.movie.voiceEngine
                model.editMovieTemplate(MovieVoices.TemplateName.sample(engine), for: doc) {
                    MovieVoices.sampleTemplate(engine: engine)
                }
            }
            .buttonStyle(.mg(.borderless))
            .mgHelp("Opens the graph voices are designed with as a workflow; this movie uses your edited copy")
            .mgContextMenu {
                MGMenuItem.button("Edit Line Template") {
                    let engine = doc.movie.voiceEngine
                    model.editMovieTemplate(MovieVoices.TemplateName.line(engine), for: doc) {
                        MovieVoices.lineTemplate(engine: engine)
                    }
                }
            }
            Button(approved ? "Approved" : "Approve Voices") {
                doc.approve(.voices)
                doc.stage = .video
            }
            .buttonStyle(.mg(.prominent))
            .disabled(approved || doc.isBusy)
            .mgHelp(doc.movie.videoEngine.makesSound ? "Locks the voices in; the clips speak the lines next"
                    : silent > 0 ? "\(silent) line\(silent == 1 ? "" : "s") without a take will be silent (and not lip-synced)"
                    : "Locks the lines in; talking shots are animated from them next")
            .mgTestAnchor("movie-approve-voices")
        } content: {
            LazyVStack(alignment: .leading, spacing: 22) {
                if speaking.isEmpty {
                    MGEmptyState(symbol: "waveform", title: "No dialogue",
                                 message: "No shot has lines. Add them on the Shot List page, or approve and go on.")
                        .frame(maxWidth: .infinity, minHeight: 200)
                } else {
                    Text("CAST").font(.mg(size: 10, weight: .semibold)).foregroundStyle(MG.tertiaryLabel)
                    ForEach(speaking) { c in
                        if let i = doc.movie.characters.firstIndex(where: { $0.id == c.id }) {
                            VoiceCard(doc: doc, character: $doc.movie.characters[i])
                        }
                    }
                    Text("LINES").font(.mg(size: 10, weight: .semibold)).foregroundStyle(MG.tertiaryLabel)
                        .padding(.top, 6)
                    ForEach(doc.scopeShots.filter { !$0.dialogue.isEmpty }) { shot in
                        ShotLinesCard(doc: doc, shot: shot, number: (index[shot.id] ?? 0) + 1)
                    }
                }
            }
        }
    }
}

private struct VoiceCard: View {
    @Environment(MoviesModel.self) private var model
    let doc: MovieDocument
    @Binding var character: MovieCharacter

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Text(character.name).font(.mgHeadline)
                Spacer()
                Button(character.voiceSamples.isEmpty ? "Make Voice…" : "Another Take…") {
                    model.requestVoiceSamples(doc, characters: [character.id])
                }
                .buttonStyle(.mg(.bordered)).controlSize(.small).disabled(doc.isBusy)
                .mgHelp("A voice for \(character.name) from the description (you see the cost first)")
            }
            MovieField(label: "Voice", hint: "edit, then make another take") {
                TextField("Age, pitch, accent, texture (warm low voice, slight rasp)", text: $character.voice,
                          axis: .vertical)
                    .lineLimit(1...3).font(.mgCallout)
            }
            if character.voiceSamples.isEmpty {
                Text("No voice yet").font(.mgFootnote).foregroundStyle(MG.tertiaryLabel)
            } else {
                SoundTakeStrip(doc: doc, takes: character.voiceSamples, selected: character.selectedVoiceSample,
                               name: "\(character.name)'s voice",
                               select: { model.selectVoiceSample(doc, character: character.id, take: $0) })
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: MGRadius.lg, style: .continuous).fill(MG.card))
        .overlay(RoundedRectangle(cornerRadius: MGRadius.lg, style: .continuous).strokeBorder(MG.separator))
        .mgTestAnchor("movie-voice-card")
        .mgScrollTarget("movie-voice:\(character.id)")
    }
}

private struct ShotLinesCard: View {
    @Environment(MoviesModel.self) private var model
    let doc: MovieDocument
    let shot: Shot
    let number: Int

    var body: some View {
        let needed = MovieVoices.neededDuration(shot, incoming: MovieVoices.incoming(doc.movie)[shot.id] ?? 0,
                                                canCarry: MovieVoices.canCarry(number - 1, in: doc.movie))
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("\(number)").font(.mg(size: 12, weight: .bold)).monospacedDigit()
                    .frame(minWidth: 22, minHeight: 22)
                    .background(Circle().fill(MG.accent.opacity(0.15)))
                    .foregroundStyle(MG.accent)
                Text([shot.framing, MovieFormat.seconds(shot.duration)].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
                if shot.talking {
                    Label("Lip-sync", systemImage: "mouth").font(.mgFootnote).foregroundStyle(MG.accent)
                        .mgHelp(doc.movie.lipSync ? "The speaker is on screen: this shot is animated from its lines"
                                : "Lip-sync is off for this movie (Shots page)")
                }
                if let needed, needed > shot.duration + 0.05 {
                    Label("Lines need \(MovieFormat.seconds((needed * 10).rounded(.up) / 10))", systemImage: "exclamationmark.triangle")
                        .font(.mgFootnote).foregroundStyle(MG.warning)
                }
                Spacer(minLength: 2)
                Button { model.requestLines(doc, shots: [shot.id]) } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.mg(.icon)).disabled(doc.isBusy)
                    .mgHelp("Speak this shot's lines again (you see the cost first)")
            }
            ForEach(shot.dialogue) { line in
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(doc.movie.character(line.character)?.name ?? line.character).font(.mgSubheadline)
                        Text(line.text).font(.mgCallout)
                        if !line.delivery.isEmpty {
                            Text("(\(line.delivery))").font(.mgFootnote).foregroundStyle(MG.tertiaryLabel)
                        }
                        LineCutMarks(line: line)
                    }
                    if !line.takes.isEmpty {
                        SoundTakeStrip(doc: doc, takes: line.takes, selected: line.selectedTake,
                                       name: "Shot \(number) · \(doc.movie.character(line.character)?.name ?? line.character)",
                                       select: { model.selectLine(doc, shot: shot.id, line: line.id, take: $0) })
                    }
                }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: MGRadius.lg, style: .continuous).fill(MG.card))
        .overlay(RoundedRectangle(cornerRadius: MGRadius.lg, style: .continuous).strokeBorder(MG.separator))
        .mgTestAnchor("movie-lines-card")
        .mgScrollTarget("movie-lines:\(shot.id.uuidString)")
    }
}

/// A line's marks: off screen or voice-over, and a J or L cut.
package struct LineCutMarks: View {
    package let line: DialogueLine

    package var body: some View {
        HStack(spacing: 6) {
            if line.mode != .onScreen {
                Text(line.mode.mark).font(.mg(size: 9.5, weight: .semibold)).foregroundStyle(MG.accent)
                    .mgHelp(line.mode == .offScreen ? "Spoken off screen: heard, not lip-synced"
                            : "Voice-over: heard over the picture, not lip-synced")
            }
            if line.lead > 0 {
                Text("J −\(MovieFormat.seconds(line.lead))").font(.mg(size: 9.5, weight: .semibold)).foregroundStyle(MG.secondaryLabel)
                    .mgHelp("A J cut: it starts over the end of the shot before")
            }
            if line.carry {
                Text("L →").font(.mg(size: 9.5, weight: .semibold)).foregroundStyle(MG.secondaryLabel)
                    .mgHelp("An L cut: it runs on over the next shot")
            }
        }
    }
}

// MARK: sound

/// Sound: each shot's effects (from its sound prompt, as long as the shot) and each scene's music, plus how loud
/// each kind plays in the film.
package struct MovieSoundPage: View {
    @Environment(MoviesModel.self) private var model
    @Bindable package var doc: MovieDocument

    package var body: some View {
        let approved = doc.isApproved(.sound)
        let shots = doc.scopeShots
        let index = doc.movie.shotIndex
        let withFX = shots.filter { MovieSound.effectsPrompt($0) != nil }
        let fxMissing = withFX.filter { $0.sounds.isEmpty }.count
        let sceneIDs = Set(doc.scopeScenes.map(\.id))
        let music = doc.movie.music.filter { sceneIDs.contains($0.scene) }
        let musicMissing = music.filter { $0.takes.isEmpty }.count
        let h3 = doc.movie.videoEngine.makesSound
        MoviePage(title: "Sound" + (doc.scopeTitle.map { " · " + $0 } ?? ""),
                  subtitle: h3 ? "The clips carry their own effects (MiniMax H3); music for "
                      + "\(music.count - musicMissing) of \(music.count) scenes, which is optional."
                      : "Effects for \(withFX.count - fxMissing) of \(withFX.count) shots, music for "
                      + "\(music.count - musicMissing) of \(music.count) scenes. Both are optional.") {
            if !h3 {
            Button(fxMissing > 0 ? "Make Effects…" : "Retake Effects…") { model.requestEffects(doc) }
                .buttonStyle(.mg(fxMissing > 0 ? .prominent : .bordered))
                .disabled(doc.isBusy || withFX.isEmpty)
                .mgHelp(withFX.isEmpty ? "No shot has a sound prompt (add one below)"
                        : "Sound effects for each shot with a sound prompt and no take (you see the cost first)")
                .mgTestAnchor("movie-make-effects")
            }
            Button(musicMissing > 0 ? "Make Music…" : "Retake Music…") { model.requestMusic(doc) }
                .buttonStyle(.mg(musicMissing > 0 ? .prominent : .bordered))
                .disabled(doc.isBusy || music.isEmpty)
                .mgHelp("A piece of music for each scene without one (you see the cost first)")
                .mgTestAnchor("movie-make-music")
            Button(approved ? "Approved" : "Approve Sound") {
                doc.approve(.sound)
                doc.stage = .edit
            }
            .buttonStyle(.mg(.prominent))
            .disabled(approved || doc.isBusy)
            .mgHelp("Locks the sound in; the edit mixes it with the voices under the picture")
            .mgTestAnchor("movie-approve-sound")
        } content: {
            LazyVStack(alignment: .leading, spacing: 22) {
                MixControls(doc: doc)
                Text("MUSIC").font(.mg(size: 10, weight: .semibold)).foregroundStyle(MG.tertiaryLabel)
                ForEach($doc.movie.music) { $cue in
                    if sceneIDs.contains(cue.scene) { MusicCueCard(doc: doc, cue: $cue) }
                }
                Text("EFFECTS").font(.mg(size: 10, weight: .semibold)).foregroundStyle(MG.tertiaryLabel)
                    .padding(.top, 6)
                ForEach(shots.map(\.id), id: \.self) { id in
                    if let i = index[id] { EffectsCard(doc: doc, shot: $doc.movie.shots[i], number: i + 1) }
                }
            }
        }
        .onAppear {
            let cues = MovieSound.cues(for: doc.movie)
            if cues != doc.movie.music { doc.movie.music = cues }
        }
    }
}

/// The mix: how loud dialogue, effects and music play, and how far the music dips under the lines.
package struct MixControls: View {
    @Bindable package var doc: MovieDocument

    package var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("MIX").font(.mg(size: 10, weight: .semibold)).foregroundStyle(MG.tertiaryLabel)
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                row("Dialogue", value: $doc.movie.mix.dialogue, help: "How loud the lines play")
                row("Effects", value: $doc.movie.mix.effects, help: "How loud each shot's sound effects play")
                row("Music", value: $doc.movie.mix.music, help: "How loud the music plays when no one speaks")
                row("Under dialogue", value: $doc.movie.mix.duck,
                    help: "The music's level while someone speaks, as a share of its own (it dips and comes back)")
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: MGRadius.lg, style: .continuous).fill(MG.card))
        .overlay(RoundedRectangle(cornerRadius: MGRadius.lg, style: .continuous).strokeBorder(MG.separator))
        .onChange(of: doc.movie.mix) { _, _ in
            if doc.isApproved(.edit) { doc.reopen(.edit) }
        }
    }

    private func row(_ label: String, value: Binding<Double>, help: String) -> some View {
        GridRow {
            Text(label).font(.mgCallout).foregroundStyle(MG.secondaryLabel)
            Slider(value: value, in: 0...1).frame(width: 220)
            Text("\(Int((value.wrappedValue * 100).rounded())) %").font(.mgFootnote).monospacedDigit()
                .foregroundStyle(MG.secondaryLabel).frame(width: 44, alignment: .trailing)
        }
        .mgHelp(help)
    }
}

private struct MusicCueCard: View {
    @Environment(MoviesModel.self) private var model
    let doc: MovieDocument
    @Binding var cue: MusicCue

    var body: some View {
        let scene = doc.movie.scenes.first { $0.id == cue.scene }?.heading ?? cue.scene
        let heading = cue.part > 1 ? "\(scene) · part \(cue.part)" : scene
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(heading).font(.mgHeadline)
                Text(MovieFormat.seconds(MovieSound.cueSeconds(cue, in: doc.movie))).font(.mgFootnote)
                    .foregroundStyle(MG.secondaryLabel)
                Spacer()
                Button(cue.takes.isEmpty ? "Make Music…" : "Another Take…") {
                    model.requestMusic(doc, scenes: [cue.id])
                }
                .buttonStyle(.mg(.bordered)).controlSize(.small).disabled(doc.isBusy)
                .mgHelp("Music for this scene (you see the cost first)")
            }
            TextField("Style: genre, instruments, mood", text: $cue.prompt, axis: .vertical)
                .lineLimit(1...3).font(.mgCallout)
            if !cue.takes.isEmpty {
                SoundTakeStrip(doc: doc, takes: cue.takes, selected: cue.selected, name: "Music · \(heading)",
                               select: { model.selectMusic(doc, scene: cue.id, take: $0) })
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: MGRadius.lg, style: .continuous).fill(MG.card))
        .overlay(RoundedRectangle(cornerRadius: MGRadius.lg, style: .continuous).strokeBorder(MG.separator))
        .mgTestAnchor("movie-music-card")
        .mgScrollTarget("movie-music:\(cue.id)")
    }
}

private struct EffectsCard: View {
    @Environment(MoviesModel.self) private var model
    let doc: MovieDocument
    @Binding var shot: Shot
    let number: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("\(number)").font(.mg(size: 12, weight: .bold)).monospacedDigit()
                    .frame(minWidth: 22, minHeight: 22)
                    .background(Circle().fill(MG.accent.opacity(0.15)))
                    .foregroundStyle(MG.accent)
                TextField("What it sounds like (rain on a tin roof, distant thunder)", text: $shot.sfx)
                    .font(.mgCallout)
                Text(MovieFormat.seconds(shot.duration)).font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
                Button { model.requestEffects(doc, shots: [shot.id]) } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.mg(.icon)).disabled(doc.isBusy || MovieSound.effectsPrompt(shot) == nil)
                    .mgHelp(shot.sounds.isEmpty ? "Make this shot's sound effects (you see the cost first)"
                            : "Another take of this shot's sound effects (you see the cost first)")
            }
            if !shot.sounds.isEmpty {
                SoundTakeStrip(doc: doc, takes: shot.sounds, selected: shot.selectedSound, name: "Shot \(number) effects",
                               select: { model.selectSound(doc, shot: shot.id, take: $0) })
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: MGRadius.lg, style: .continuous).fill(MG.card))
        .overlay(RoundedRectangle(cornerRadius: MGRadius.lg, style: .continuous).strokeBorder(MG.separator))
        .mgTestAnchor("movie-effects-card")
        .mgScrollTarget("movie-effects:\(shot.id.uuidString)")
    }
}

// MARK: shared

/// A row of sound takes: each with its waveform (click to play from there), play/pause and replay; click "Take N" to
/// choose it; its menu opens it in the viewer, reveals or deletes it.
package struct SoundTakeStrip: View {
    @Environment(MoviesModel.self) private var model
    package let doc: MovieDocument
    package let takes: [Take]
    package let selected: UUID?
    /// What the takes are of, for the viewer's titles ("Maya's voice", "Shot 3 effects").
    package var name = "Sound"
    package let select: (UUID) -> Void

    package var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(Array(takes.enumerated()), id: \.element.id) { i, take in
                    let url = model.movieStore.url(doc.id, relative: take.file)
                    let chosen = take.id == selected
                    HStack(spacing: 6) {
                        SoundTakeBar(url: url, seconds: take.seconds)
                        Button { select(take.id) } label: {
                            HStack(spacing: 4) {
                                Text("Take \(i + 1)").font(.mgFootnote)
                                if chosen { Image(systemName: "checkmark.circle.fill").foregroundStyle(MG.accent) }
                            }
                        }
                        .buttonStyle(.plain)
                        .disabled(doc.isBusy)
                        .mgHelp(chosen ? "Chosen" + costText(take) : "Choose this take" + costText(take))
                        Button { open(take.id) } label: { Image(systemName: "arrow.up.left.and.arrow.down.right") }
                            .buttonStyle(.mg(.icon)).controlSize(.small)
                            .mgHelp("Open in the viewer")
                    }
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(Capsule().fill(chosen ? MG.accent.opacity(0.12) : MG.fill))
                    .overlay(Capsule().strokeBorder(chosen ? MG.accent : MG.separator, lineWidth: chosen ? 1.5 : 1))
                    .mgContextMenu {
                        MGMenuItem.button("Choose") { select(take.id) }
                        MGMenuItem.button("Open in Viewer") { open(take.id) }
                        MGMenuItem.button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                        MGMenuItem.divider
                        MGMenuItem.button("Move to Trash", destructive: true) { model.deleteSoundTake(doc, take: take.id) }
                    }
                }
            }
            .padding(2)
        }
    }

    private func open(_ id: UUID) {
        model.openMovieViewer(doc, takes: takes, name: name, take: id)
    }

    private func costText(_ take: Take) -> String {
        take.costUSD.map { " · " + CostEstimate.format($0) } ?? ""
    }
}

/// One take's sound as a small waveform with its play progress. Click or drag to move the playhead (while it plays,
/// it plays on from there; stopped, play starts from there); play/pause, replay. Clicked, it takes the keyboard:
/// Space plays or pauses it.
package struct SoundTakeBar: View {
    package let url: URL
    /// The take's length as measured when it was made (nil: the file's, once loaded).
    package var seconds: Double?
    @State private var player = MovieSoundPlayer.shared
    @State private var peaks: [Float] = []
    /// Where the playhead is being dragged to (a fraction of the take), until it's let go.
    @State private var scrub: Double?
    @FocusState private var focused: Bool

    package var body: some View {
        let current = player.current == url
        let length = current && player.duration > 0 ? player.duration : (seconds ?? 0)
        let position = scrub.map { $0 * length } ?? (current ? player.position : 0)
        HStack(spacing: 6) {
            Button { focused = true; player.toggle(url) } label: {
                Image(systemName: current && player.isPlaying ? "pause.fill" : "play.fill")
            }
            .buttonStyle(.mg(.icon))
            .mgHelp(current && player.isPlaying ? "Pause (Space)" : "Play (Space)")
            GeometryReader { geo in
                let at = { (x: CGFloat) in Double(min(max(x / max(geo.size.width, 1), 0), 1)) }
                Waveform(peaks: peaks, progress: length > 0 ? position / length : 0)
                    .overlay(alignment: .leading) {
                        if current || scrub != nil {
                            Rectangle().fill(MG.accent).frame(width: 2)
                                .offset(x: geo.size.width * (length > 0 ? position / length : 0) - 1)
                        }
                    }
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0)
                        .onChanged { v in focused = true; scrub = at(v.location.x) }
                        .onEnded { v in
                            player.seek(url, fraction: at(v.location.x))
                            scrub = nil
                        })
            }
            .frame(width: 150, height: 22)
            .mgHelp("Click or drag to move the playhead; Space plays or pauses")
            Text("\(MoviePlayback.clock(position)) / \(MoviePlayback.clock(length))")
                .font(.mgFootnote).monospacedDigit().foregroundStyle(MG.secondaryLabel)
            Button { focused = true; player.restart(url) } label: { Image(systemName: "arrow.counterclockwise") }
                .buttonStyle(.mg(.icon))
                .mgHelp("Play from the start")
        }
        .padding(.horizontal, 3).padding(.vertical, 1)
        .overlay(RoundedRectangle(cornerRadius: MGRadius.sm, style: .continuous)
            .strokeBorder(MG.accent.opacity(focused ? 0.8 : 0), lineWidth: 1.5))
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onKeyPress(.space) { player.toggle(url); return .handled }
        .task(id: url) { peaks = await player.peaks(url) }
    }
}

/// Plays one take at a time (starting another stops the first), from any point, with its position for the bars.
@MainActor @Observable
package final class MovieSoundPlayer: NSObject, AVAudioPlayerDelegate {
    package static let shared = MovieSoundPlayer()
    /// The take loaded (playing, paused, or played to its end).
    package private(set) var current: URL?
    package private(set) var isPlaying = false
    package private(set) var position: Double = 0
    package private(set) var duration: Double = 0
    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private var clock: Timer?
    @ObservationIgnored private var waveforms: [URL: [Float]] = [:]

    /// Loads `url` unless it's the take loaded (stopping another); false when it can't be read.
    @discardableResult
    private func load(_ url: URL) -> Bool {
        if current == url, player != nil { return true }
        stop()
        guard let p = try? AVAudioPlayer(contentsOf: url) else { return false }
        p.delegate = self
        p.prepareToPlay()
        player = p
        current = url
        duration = p.duration
        return true
    }

    /// Plays `url` from `seconds` (loading it if another take was loaded).
    func play(_ url: URL, from seconds: Double = 0) {
        guard load(url), let player else { return }
        player.currentTime = seconds >= duration ? 0 : seconds
        player.play()
        isPlaying = true
        position = player.currentTime
        startClock()
    }

    /// Play or pause `url`; a take played to its end starts over.
    package func toggle(_ url: URL) {
        guard current == url, let player else { play(url); return }
        if isPlaying {
            player.pause()
            isPlaying = false
            position = player.currentTime
            stopClock()
        } else {
            play(url, from: MoviePlayback.resume(at: position, of: duration))
        }
    }

    package func restart(_ url: URL) { play(url, from: 0) }

    /// Moves `url`'s playhead to `fraction` of the way through: playing on from there if it was playing, else
    /// only placed there (play starts from it).
    package func seek(_ url: URL, fraction: Double) {
        let wasPlaying = current == url && isPlaying
        guard load(url), let player else { return }
        let t = MoviePlayback.time(at: fraction, of: duration)
        if wasPlaying {
            play(url, from: t)
        } else {
            player.currentTime = min(t, duration)
            position = t
        }
    }

    func stop() {
        player?.stop()
        player = nil
        current = nil
        isPlaying = false
        position = 0
        duration = 0
        stopClock()
    }

    /// A take's waveform for its bar, read once.
    func peaks(_ url: URL) async -> [Float] {
        if let p = waveforms[url] { return p }
        let p = await MediaIO.waveform(url, buckets: 60)
        waveforms[url] = p
        return p
    }

    private func startClock() {
        stopClock()
        clock = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let player = self.player, self.isPlaying else { return }
                self.position = player.currentTime
            }
        }
    }

    private func stopClock() {
        clock?.invalidate()
        clock = nil
    }

    package nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            // Played to its end: the bar stays full; play again starts over.
            self.isPlaying = false
            self.position = self.duration
            self.stopClock()
        }
    }
}
