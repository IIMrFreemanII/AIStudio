import CharacterCore
import Foundation
import LLMClient
import MovieCore
import NodesRemote
import Characters
import ChatKit

/// The media in a character chat: the photos, voice messages, videos and video messages a reply's tags ask for, made
/// on the chat's Cloud GPU server. A photo is SDXL or Chroma keeping the face of the chosen portrait; a voice message
/// clones the character's voice sample; a video animates a fresh photo (MiniMax H3, with its own sound); a video message lip-syncs a fresh
/// photo to a voice message (LongCat Avatar). Photos and voice run at once when they cost less than the limit;
/// videos and video messages always wait for the user's OK.
extension ChatsModel {
    /// What a photo or voice message may cost without asking (kept by the characters feature, whose Look section sets it).
    package var characterAutoMediaUSD: Double {
        get { host.charactersModel.characterAutoMediaUSD }
        set { host.charactersModel.characterAutoMediaUSD = newValue }
    }

    /// The server a chat's media is made on: the chat's own when it is a GPU server, else the first one.
    func photoServer(for doc: ChatDocument) -> String? {
        if let id = doc.transcript.serverID, host.connections.connection(id)?.kind == .gpu { return id }
        return host.connections.gpuServers.first?.id
    }

    /// The kinds the character may send: theirs whose tasks the server runs (all of theirs while its tasks aren't
    /// known; none without a server).
    func mediaKinds(_ c: Companion, server: String?) -> [CharacterCore.MediaKind] {
        guard let server else { return [] }
        guard case .gpuOnline(let info)? = host.connections.status[server] else { return c.sends }
        return c.sends.filter { k in
            CharacterMedia.jobs(k, character: c, text: "", hasVoiceSample: false).allSatisfy { info.task($0.task) != nil }
        }
    }

    // MARK: a reply's media

    /// Makes a `ChatMedia` for each tag of the turn's text and starts the ones that run at once (the rest wait for
    /// the user). Media the user didn't ask for counts against the character's daily initiative, and is skipped once
    /// that is used up.
    /// The user's message a reply answers: its parent, or in a group the user's message before the other characters'
    /// replies of the same round. "" when it follows the character's own reply (a check-in): media in it is unasked.
    func askingText(_ doc: ChatDocument, before turn: ChatTurn) -> String {
        var id = turn.parent
        while let p = id.flatMap({ doc.transcript.turn($0) }) {
            if p.role == .user { return p.text }
            guard p.role == .assistant, let who = p.speaker, who != turn.speaker else { return "" }
            id = p.parent
        }
        return ""
    }

    /// The video the user's message before `turn` carries (its last one), for a motion clip.
    func askingVideo(_ doc: ChatDocument, before turn: ChatTurn) -> String? {
        var id = turn.parent
        while let p = id.flatMap({ doc.transcript.turn($0) }) {
            if p.role == .user { return p.images.last { Self.isClip($0) } }
            guard p.role == .assistant, let who = p.speaker, who != turn.speaker else { return nil }
            id = p.parent
        }
        return nil
    }

    static func isClip(_ name: String) -> Bool { ["mp4", "mov", "m4v"].contains((name as NSString).pathExtension.lowercased()) }

    func startCharacterMedia(_ doc: ChatDocument, turnID: UUID, character c: Companion) {
        guard let turn = doc.transcript.turn(turnID), turn.error == nil, turn.speaker == c.id, turn.media == nil else { return }
        let requests = MediaTags.parse(turn.text).requests
        guard !requests.isEmpty else { return }
        let server = photoServer(for: doc)
        let kinds = mediaKinds(c, server: server)
        let asking = askingText(doc, before: turn)
        let clip = askingVideo(doc, before: turn)
        var left = CharacterCost.initiativeLeft(c, memory: host.charactersModel.characterStore.memory(c.id))
        var own = 0
        let media = requests.map { request -> ChatMedia in
            // A video after the user sent a clip copies its moves (when the server can); a motion tag without a clip
            // is an ordinary video.
            var r = request
            var source: String?
            if r.kind == .video || r.kind == .motion {
                if let clip, kinds.contains(.motion) { r.kind = .motion; source = clip } else { r.kind = .video }
            }
            let kind = r.kind.rawValue
            guard let server else {
                return ChatMedia(kind: kind, prompt: r.text, status: .failed, error: "No GPU server for media")
            }
            guard kinds.contains(r.kind) else {
                return ChatMedia(kind: kind, prompt: r.text, status: .skipped,
                                 error: c.sends.contains(r.kind) ? "The GPU server can't make these" : "Turned off for \(c.name)")
            }
            let asked = MediaAsk.asked(r.kind, in: asking)
            let estimate = host.charactersModel.mediaEstimate(r.kind, character: c, text: r.text, server: server)
            switch CharacterCost.decide(r.kind, estimate: estimate, autoLimit: characterAutoMediaUSD, asked: asked,
                                        initiativeLeft: left) {
            case .skip(let why):
                return ChatMedia(kind: kind, prompt: r.text, status: .skipped, error: why)
            case let decision:
                if !asked { left -= 1; own += 1 }
                return ChatMedia(kind: kind, prompt: r.text, status: decision == .run ? .running : .waiting,
                                 estimateUSD: estimate, source: source)
            }
        }
        if own > 0 {
            var m = host.charactersModel.characterStore.memory(c.id)
            for _ in 0..<own { m.noteOwnMedia() }
            try? host.charactersModel.characterStore.saveMemory(m, for: c.id)
        }
        doc.transcript.update(turnID) { $0.media = media }
        saveChat(doc)
        let running = media.filter { $0.status == .running }.map(\.id)
        guard !running.isEmpty else { return }
        Task { @MainActor [weak self, weak doc] in
            for id in running {
                guard let self, let doc else { return }
                await self.makeMedia(doc, turnID: turnID, mediaID: id, character: c)
            }
        }
    }

    /// The character who can copy a clip's moves in this chat: a one-character chat whose character sends motion
    /// videos and whose GPU server makes them (nil otherwise).
    package func motionCharacter(_ doc: ChatDocument) -> Companion? {
        let people = characters(of: doc)
        guard people.count == 1, let c = people.first else { return nil }
        return mediaKinds(c, server: photoServer(for: doc)).contains(.motion) ? c : nil
    }

    /// "Have them do this" on a clip the user sent: the character's turn with a motion video of that clip, waiting for
    /// the user's OK (its cost shows on it, as every video's does).
    package func requestMotion(_ doc: ChatDocument, clip: String, character c: Companion) {
        guard !doc.isStreaming, let server = photoServer(for: doc) else { return }
        let estimate = host.charactersModel.mediaEstimate(.motion, character: c, text: "", server: server)
        var t = ChatTurn(role: .assistant, text: "<video>the moves from your clip</video>", model: doc.transcript.modelID)
        t.speaker = c.id
        t.media = [ChatMedia(kind: CharacterCore.MediaKind.motion.rawValue, prompt: "", status: .waiting,
                             estimateUSD: estimate, source: clip)]
        doc.transcript.append(t)
        saveChat(doc)
    }

    /// The user said yes to waiting media.
    package func approveMedia(_ doc: ChatDocument, turnID: UUID, mediaID: UUID) {
        guard let c = doc.transcript.turn(turnID)?.speaker.flatMap({ host.charactersModel.character($0) }) ?? characters(of: doc).first,
              doc.transcript.turn(turnID)?.media?.first(where: { $0.id == mediaID })?.status == .waiting else { return }
        setMedia(doc, turnID, mediaID) { $0.status = .running; $0.error = nil }
        Task { @MainActor [weak self, weak doc] in
            guard let self, let doc else { return }
            await self.makeMedia(doc, turnID: turnID, mediaID: mediaID, character: c)
        }
    }

    /// The user said no to waiting media.
    package func skipMedia(_ doc: ChatDocument, turnID: UUID, mediaID: UUID) {
        setMedia(doc, turnID, mediaID) { $0.status = .skipped }
    }

    // MARK: Quality redo

    /// Whether a finished photo or video that `c` sent can be made again in Quality: it was made in Fast (its recipe
    /// says so), and its kind has two modes (a Chroma base-model photo, an H3 video). Media made before recipes
    /// existed have none, so they can't.
    package func canRedoInQuality(_ m: ChatMedia, character c: Companion) -> Bool {
        guard m.status == .done, let r = m.recipe, r.fast, let kind = CharacterCore.MediaKind(rawValue: m.kind) else { return false }
        switch kind {
        case .photo: return c.photosHaveModes && c.artModel.variant == nil
        case .video: return true
        default: return false
        }
    }

    /// Makes the same photo or video again in Quality (same prompt, seed and, for a video, start picture) as a new
    /// media item after the Fast one, which stays. It goes through the usual cost gate: a video always waits for the
    /// user's OK, a photo only when it costs more than the automatic limit.
    package func redoInQuality(_ doc: ChatDocument, turnID: UUID, mediaID: UUID) {
        guard !doc.isStreaming, let turn = doc.transcript.turn(turnID),
              let old = turn.media?.first(where: { $0.id == mediaID }),
              let c = turn.speaker.flatMap({ host.charactersModel.character($0) }) ?? characters(of: doc).first,
              canRedoInQuality(old, character: c), var recipe = old.recipe,
              let kind = CharacterCore.MediaKind(rawValue: old.kind), let server = photoServer(for: doc) else { return }
        recipe.fast = false
        recipe.fastest = nil
        let job = kind == .photo ? CharacterMedia.photoJob(c, fast: false) : CharacterMedia.clipJob(c, speed: .quality)
        let estimate = host.charactersModel.mediaEstimate(jobs: [job], server: server)
        let decision = CharacterCost.decide(kind, estimate: estimate, autoLimit: characterAutoMediaUSD, asked: true,
                                            initiativeLeft: 0)
        let media = ChatMedia(kind: old.kind, prompt: old.prompt, status: decision == .run ? .running : .waiting,
                              estimateUSD: estimate, recipe: recipe)
        var t = ChatTurn(role: .assistant, text: "<\(old.kind)>\(old.prompt)</\(old.kind)>", model: doc.transcript.modelID)
        t.speaker = c.id
        t.media = [media]
        doc.transcript.append(t)
        saveChat(doc)
        guard media.status == .running else { return }
        let newTurn = t.id
        Task { @MainActor [weak self, weak doc] in
            guard let self, let doc else { return }
            await self.makeMedia(doc, turnID: newTurn, mediaID: media.id, character: c)
        }
    }

    /// The speed a recipe was (or is to be) made in; nil without one.
    static func videoSpeed(_ r: ChatMedia.Recipe?) -> ClipSpeed? {
        r.map { $0.fast ? ($0.fastest == true ? .fastest : .fast) : .quality }
    }

    private func setMedia(_ doc: ChatDocument, _ turnID: UUID, _ mediaID: UUID, _ change: (inout ChatMedia) -> Void) {
        guard doc.transcript.turn(turnID)?.media?.contains(where: { $0.id == mediaID }) == true else { return }
        doc.transcript.update(turnID) { t in
            guard let i = t.media?.firstIndex(where: { $0.id == mediaID }) else { return }
            change(&t.media![i])
        }
        saveChat(doc)
    }

    /// Makes one request and puts it in the chat and the album. Every GPU job is charged to the character as it
    /// finishes, so a later step that goes wrong doesn't lose what the earlier ones cost.
    private func makeMedia(_ doc: ChatDocument, turnID: UUID, mediaID: UUID, character c: Companion) async {
        guard let media = doc.transcript.turn(turnID)?.media?.first(where: { $0.id == mediaID }),
              let kind = CharacterCore.MediaKind(rawValue: media.kind) else { return }
        var cost: Double?
        var recipe: ChatMedia.Recipe?
        // Each step's progress shows on the media's line while it's made (cold starts can take minutes).
        func phase(_ step: String) -> @MainActor (String) -> Void {
            { [weak doc] text in doc?.mediaPhase[mediaID] = step.isEmpty ? text : "\(step): \(text)" }
        }
        defer { doc.mediaPhase[mediaID] = nil }
        func charge(_ c2: Double?) {
            guard let c2 else { return }
            cost = (cost ?? 0) + c2
            var m = host.charactersModel.characterStore.memory(c.id)
            m.spentUSD += c2
            try? host.charactersModel.characterStore.saveMemory(m, for: c.id)
        }
        do {
            guard let server = photoServer(for: doc) else { throw CharacterMediaError.noServer }
            if kind != .voice { try CharacterArt.check(media.prompt) }
            let scene = scene(of: doc)
            let base = "\(kind.rawValue)-\(mediaID.uuidString.prefix(8).lowercased())"
            let folder = chatStore.filesFolder(doc.id)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file: URL
            switch kind {
            case .photo:
                file = folder.appendingPathComponent("\(base).png")
                // A Quality redo carries the Fast photo's prompt and seed.
                let fast = CharacterMedia.photoJob(c, fast: media.recipe?.fast).fast
                let seed = media.recipe?.seed ?? CharactersModel.mediaSeed()
                let prompt = media.recipe?.prompt
                    ?? CharacterArt.photoPrompt(c, request: media.prompt, scene: scene, context: host.charactersModel.artContext(c))
                charge(try await host.charactersModel.drawPhoto(c, prompt: prompt, server: server, to: file, title: "\(c.name)'s photo",
                                           seed: seed, fast: fast, progress: phase("")))
                recipe = .init(prompt: prompt, seed: seed, fast: fast)
            case .voice:
                let (audio, spent) = try await speak(c, text: media.prompt, server: server, to: folder, base: base,
                                                     phase: phase)
                charge(spent)
                file = audio
            case .video:
                // A Quality redo reuses the Fast clip's start picture, prompt and seed.
                let kept = media.recipe?.start.map { folder.appendingPathComponent($0) }
                    .flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
                let still = kept ?? folder.appendingPathComponent("\(base)-start.png")
                if kept == nil {
                    charge(try await host.charactersModel.drawPhoto(c, prompt: CharacterMedia.videoStillPrompt(c, request: media.prompt, scene: scene, context: host.charactersModel.artContext(c)),
                                               server: server, to: still, title: "\(c.name)'s video (picture)",
                                               progress: phase("picture")))
                }
                let speed = Self.videoSpeed(media.recipe) ?? c.videoSpeed
                let seed = media.recipe?.seed ?? CharactersModel.mediaSeed()
                let prompt = media.recipe?.prompt ?? CharacterMedia.clipPrompt(c, request: media.prompt)
                let render = CharacterMedia.videoRender(c, prompt: prompt, start: still, seed: seed, server: server)
                let run = try await host.charactersModel.host.runCharacterGraph(template: CharacterMedia.videoTemplate(speed: speed), render: render,
                                                                 title: "\(c.name)'s video", progress: phase("clip"))
                recipe = .init(prompt: prompt, seed: seed, fast: speed.fast, fastest: speed == .fastest ? true : nil,
                               start: still.lastPathComponent)
                charge(host.charactersModel.host.recordCharacterJobs(run.jobs, work: CharacterMedia.clipWork))
                file = try copyOutput(run, "video", to: folder, base: base)
            case .motion:
                guard let source = media.source, FileManager.default.fileExists(atPath: folder.appendingPathComponent(source).path)
                else { throw CharacterMediaError.noClip }
                let clip = folder.appendingPathComponent(source)
                let seconds = CharacterMedia.motionSeconds(await MovieComposer.duration(of: clip) ?? CharacterMedia.maxMotionSeconds)
                let still = folder.appendingPathComponent("\(base)-start.png")
                charge(try await host.charactersModel.drawPhoto(c, prompt: CharacterMedia.motionStillPrompt(c, request: media.prompt, scene: scene, context: host.charactersModel.artContext(c)),
                                           server: server, to: still, title: "\(c.name)'s video (picture)",
                                           extraNegative: CharacterMedia.motionStillNegative,
                                           faceStrength: CharacterMedia.motionFaceStrength,
                                           size: CharacterMedia.motionStillSize, progress: phase("picture")))
                // MiniMax H3 from references: the still as <Picture 1>, the user's clip as <Video 1> (its moves).
                let speed = c.videoSpeed, seed = CharactersModel.mediaSeed()
                let prompt = CharacterMedia.motionClipPrompt(c, scene: CharacterMedia.motionScene(media.prompt))
                let render = CharacterMedia.motionRender(c, prompt: prompt, still: still, clip: clip, seconds: seconds,
                                                         seed: seed, server: server)
                let run = try await host.charactersModel.host.runCharacterGraph(template: CharacterMedia.motionTemplate(speed: speed), render: render,
                                                                 title: "\(c.name)'s video", progress: phase("moves"))
                recipe = .init(prompt: prompt, seed: seed, fast: speed.fast, fastest: speed == .fastest ? true : nil,
                               start: still.lastPathComponent)
                charge(host.charactersModel.host.recordCharacterJobs(run.jobs, work: CharacterMedia.motionWork(seconds: seconds)))
                file = try copyOutput(run, "video", to: folder, base: base)
            case .talk:
                let still = folder.appendingPathComponent("\(base)-start.png")
                charge(try await host.charactersModel.drawPhoto(c, prompt: CharacterMedia.talkStillPrompt(c, scene: scene, context: host.charactersModel.artContext(c)), server: server,
                                           to: still, title: "\(c.name)'s video message (picture)", progress: phase("picture")))
                let (voice, spent) = try await speak(c, text: media.prompt, server: server, to: folder, base: "\(base)-voice",
                                                     phase: phase)
                charge(spent)
                let seconds = await MovieComposer.duration(of: voice) ?? CharacterMedia.speechSeconds(media.prompt)
                guard seconds <= CharacterMedia.maxTalkSeconds + 0.05 else { throw CharacterMediaError.tooLong(seconds) }
                let render = CharacterMedia.talkRender(c, prompt: CharacterMedia.talkPrompt(c), start: still, voice: voice,
                                                       seed: CharactersModel.mediaSeed(), server: server)
                let run = try await host.charactersModel.host.runCharacterGraph(template: CharacterMedia.talkTemplate(), render: render,
                                                                 title: "\(c.name)'s video message", progress: phase("clip"))
                let s = CharacterMedia.videoSize
                charge(host.charactersModel.host.recordCharacterJobs(run.jobs, work: MovieShots.talkingWork(width: s.width, height: s.height, seconds: seconds)))
                file = try copyOutput(run, "video", to: folder, base: base)
            }
            guard doc.transcript.turn(turnID) != nil else { return }
            let album = host.charactersModel.characterStore.albumFolder(c.id)
            try FileManager.default.createDirectory(at: album, withIntermediateDirectories: true)
            let copy = album.appendingPathComponent(file.lastPathComponent)
            try? FileManager.default.removeItem(at: copy)
            try FileManager.default.copyItem(at: file, to: copy)
            var m = host.charactersModel.characterStore.memory(c.id)
            m.album.append(AlbumItem(file: file.lastPathComponent, kind: kind, prompt: media.prompt, scene: scene?.title,
                                     chatID: doc.id))
            try? host.charactersModel.characterStore.saveMemory(m, for: c.id)
            setMedia(doc, turnID, mediaID) { $0.status = .done; $0.file = file.lastPathComponent; $0.costUSD = cost; $0.error = nil
                $0.recipe = recipe ?? $0.recipe }
        } catch {
            let text = (error as? CustomStringConvertible)?.description ?? error.localizedDescription
            setMedia(doc, turnID, mediaID) { $0.status = .failed; $0.error = text; $0.costUSD = cost }
        }
    }

    /// Says `text` in the character's voice (cloned from their chosen sample, made first when they have none) into
    /// `folder` as `base` plus the file's own extension; returns the file and the cost of its jobs. `phase` makes each
    /// step's progress callback.
    private func speak(_ c: Companion, text: String, server: String, to folder: URL, base: String,
                       phase: (String) -> @MainActor (String) -> Void) async throws -> (URL, Double?) {
        var cost: Double?
        var sample = host.charactersModel.voiceSampleURL(c)
        var who = c
        if sample == nil {
            let made = try await host.charactersModel.makeVoiceSample(for: c.id, server: server, progress: phase("voice sample"))
            cost = made.cost
            who = host.charactersModel.character(c.id) ?? c
            sample = host.charactersModel.voiceSampleURL(who)
        }
        guard let sample else { throw CharacterMediaError.noVoice }
        let render = CharacterMedia.voiceLineRender(who, text: text, sample: sample, seed: CharactersModel.mediaSeed(), server: server)
        let run = try await host.charactersModel.host.runCharacterGraph(template: CharacterMedia.voiceLineTemplate(who), render: render,
                                                         title: "\(c.name)'s voice message", progress: phase("voice"))
        let file = try copyOutput(run, "audio", to: folder, base: base)
        let seconds = await MovieComposer.duration(of: file) ?? CharacterMedia.speechSeconds(text)
        if let c2 = host.charactersModel.host.recordCharacterJobs(run.jobs, work: MovieVoices.work(seconds: seconds)) { cost = (cost ?? 0) + c2 }
        return (file, cost)
    }

    /// Copies the graph's first output of `kind` (a file) to `folder` as `base` plus its extension.
    private func copyOutput(_ run: CharacterGraphRun, _ kind: String, to folder: URL, base: String) throws -> URL {
        guard let made = run.files.first(where: { $0.kind == kind })?.url else { throw CharacterMediaError.noOutput(kind) }
        let ext = made.pathExtension.isEmpty ? (kind == "audio" ? "wav" : "mp4") : made.pathExtension
        let file = folder.appendingPathComponent("\(base).\(ext)")
        try? FileManager.default.removeItem(at: file)
        try FileManager.default.copyItem(at: made, to: file)
        return file
    }

    // MARK: voice samples

}

