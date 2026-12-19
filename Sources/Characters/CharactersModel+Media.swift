import AIStudioLibrary
import CharacterCore
import Foundation
import ImageIO
import MovieCore
import NodesRemote
import Vision

/// A character's own media: photos drawn with their face, and their voice samples.
extension CharactersModel {
    /// What a photo or voice message may cost without asking (UserDefaults; 5 cents when unset). The key keeps its
    /// first name. Automated runs keep it in memory: they must not change the user's setting.
    package var characterAutoMediaUSD: Double {
        get {
            if isAutomatedRun { return Self.automatedAutoMediaUSD }
            return AppDefaults.shared.object(forKey: "characterAutoPhotoUSD") as? Double ?? 0.05
        }
        set {
            if isAutomatedRun { Self.automatedAutoMediaUSD = newValue }
            else { AppDefaults.shared.set(newValue, forKey: "characterAutoPhotoUSD") }
        }
    }

    private static var automatedAutoMediaUSD = 0.05

    /// What one more photo of `family` would cost on `server` (its job, plus loading the model when it's cold); nil
    /// when the price isn't known.
    package func photoEstimate(server: String, family: ArtModel.Family = .sdxl) -> Double? {
        var c = Companion(name: "", age: 18, gender: "")
        c.artModel.family = family
        return mediaEstimate(.photo, character: c, text: "", server: server)
    }

    /// What a request would cost on `server`: its jobs, plus loading each model that's cold (a voice sample is made
    /// first when the character has none). nil when a price isn't known.
    package func mediaEstimate(_ kind: CharacterCore.MediaKind, character c: Companion, text: String, server: String) -> Double? {
        guard let info = host.gpuInfo(server) else { return nil }
        let timings = GPUTimings.load(host.gpuTimingsURL)
        let idle = Double(info.idleSeconds ?? 120)
        return CharacterMedia.estimate(kind, character: c, text: text, hasVoiceSample: voiceSampleURL(c) != nil,
                                       timings: timings, price: { info.task($0)?.pricePerSecond },
                                       warm: { timings.isWarm(task: $0, idleSeconds: idle) })
    }

    /// What given jobs would cost on `server` (a Quality redo's).
    package func mediaEstimate(jobs: [CharacterMedia.Job], server: String) -> Double? {
        guard let info = host.gpuInfo(server) else { return nil }
        let timings = GPUTimings.load(host.gpuTimingsURL)
        let idle = Double(info.idleSeconds ?? 120)
        return CharacterMedia.estimate(jobs: jobs, timings: timings, price: { info.task($0)?.pricePerSecond },
                                       warm: { timings.isWarm(task: $0, idleSeconds: idle) })
    }

    /// The chosen voice sample's file, when it exists.
    package func voiceSampleURL(_ c: Companion) -> URL? {
        guard let name = c.selectedVoiceSample else { return nil }
        let url = characterStore.voiceFolder(c.id).appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    package static func mediaSeed() -> Int { Int.random(in: 0..<Int(Int32.max)) }

    /// Draws one picture of the character (with the chosen portrait's face, cropped to it unless `wholePortrait`;
    /// `face` instead, when given) into `file` (PNG); returns its cost.
    package func drawPhoto(_ c: Companion, prompt: String, server: String, to file: URL, title: String, seed: Int? = nil,
                   fast: Bool? = nil, wholePortrait: Bool = false, extraNegative: String = "", face given: URL? = nil,
                   keepHair: Bool = true,
                   faceStrength: Double = CharacterArt.faceStrength,
                   size: (width: Int, height: Int) = CharacterArt.photoSize,
                   progress: @escaping @MainActor (String) -> Void) async throws -> Double? {
        let face: URL?
        if let given { face = given } else { face = wholePortrait ? portraitURL(c) : await faceReference(c) }
        let render = CharacterArt.render(c, prompt: prompt, seed: seed ?? Self.mediaSeed(), server: server, face: face,
                                         keepHair: keepHair, extraNegative: extraNegative, context: artContext(c),
                                         faceStrength: faceStrength, size: size)
        // Chroma's mode is set on the graph here, so it follows the character's switch (or the redo's).
        let template = CharacterArt.template(c.artModel.family, loras: c.loras.count,
                                             fast: fast ?? CharacterMedia.photoJob(c).fast)
        let run = try await host.runCharacterGraph(template: template, render: render, title: title,
                                                         progress: progress)
        // The jobs cost money even if the picture then can't be saved.
        let cost = host.recordCharacterJobs(run.jobs, work: nil)
        guard let image = run.images.first else { throw CharacterMediaError.noImage }
        try MovieComposer.writePNG(image, to: file)
        return cost
    }

    /// Draws the still a motion clip starts from into `file`: standing, head to feet (`CharacterMedia.standsFullBody`,
    /// checked on this Mac by Vision), redrawn with a new seed and a weaker face reference when it isn't, up to
    /// `motionStillTries` times; the last one is kept either way. Returns the cost of all the tries.
    package func drawMotionStill(_ c: Companion, request: String, scene: Scenario?, server: String, to file: URL,
                                 progress: @escaping @MainActor (String) -> Void) async throws -> Double? {
        let prompt = CharacterMedia.motionStillPrompt(c, request: request, scene: scene, context: artContext(c))
        var spent: Double?
        for n in 0..<CharacterMedia.motionStillTries {
            let cost = try await drawPhoto(c, prompt: prompt, server: server, to: file, title: "\(c.name)'s video (picture)",
                                           extraNegative: CharacterMedia.motionStillNegative,
                                           faceStrength: CharacterMedia.motionFaceStrength(try: n),
                                           size: CharacterMedia.motionStillSize, progress: progress)
            if let cost { spent = (spent ?? 0) + cost }
            if let joints = await Self.bodyJoints(file), CharacterMedia.standsFullBody(joints) { break }
            if n + 1 < CharacterMedia.motionStillTries { progress("picture: not full body, drawing again") }
        }
        return spent
    }

    /// The body pose in a picture, by Vision's body-pose request: joints found with confidence ≥ 0.3, heights from
    /// the bottom. Nil when no person is found.
    package nonisolated static func bodyJoints(_ file: URL) async -> CharacterMedia.BodyJoints? {
        await Task.detached(priority: .userInitiated) { () -> CharacterMedia.BodyJoints? in
            guard let src = CGImageSourceCreateWithURL(file as CFURL, nil),
                  let image = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
            let request = VNDetectHumanBodyPoseRequest()
            try? VNImageRequestHandler(cgImage: image).perform([request])
            // The biggest person: the one with the most joints found.
            guard let body = request.results?.max(by: { ($0.availableJointNames.count) < ($1.availableJointNames.count) }),
                  let points = try? body.recognizedPoints(.all) else { return nil }
            func heights(_ names: [VNHumanBodyPoseObservation.JointName]) -> [Double] {
                names.compactMap { points[$0] }.filter { $0.confidence >= 0.3 }.map { Double($0.location.y) }
            }
            return CharacterMedia.BodyJoints(head: heights([.nose, .neck]).max(), hips: heights([.leftHip, .rightHip]),
                                             knees: heights([.leftKnee, .rightKnee]), ankles: heights([.leftAnkle, .rightAnkle]))
        }.value
    }

    /// Designs a voice from the character's description saying the sample sentence, on `server` (the first GPU
    /// server when nil); it's added to their samples and chosen when they have none chosen. Returns its file name
    /// and cost (also added to what the character has spent).
    @discardableResult
    package func makeVoiceSample(for id: UUID, server: String? = nil,
                         progress: @escaping @MainActor (String) -> Void = { _ in }) async throws -> (name: String, cost: Double?) {
        guard let c = character(id) else { throw PortraitError.noCharacter }
        return try await makeVoiceSample(for: c, server: server, progress: progress)
    }

    /// The same for `c` as given, saved or not yet (the file goes to its voice folder either way; the stored
    /// character, when there is one, gets it added).
    @discardableResult
    package func makeVoiceSample(for c: Companion, server: String? = nil,
                         progress: @escaping @MainActor (String) -> Void = { _ in }) async throws -> (name: String, cost: Double?) {
        let id = c.id
        guard let server = server ?? gpuServer else { throw PortraitError.noServer }
        let folder = characterStore.voiceFolder(id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let render = CharacterMedia.voiceSampleRender(c, seed: Self.mediaSeed(), server: server)
        let run = try await host.runCharacterGraph(template: CharacterMedia.voiceSampleTemplate(c), render: render,
                                                         title: "\(c.name)'s voice", progress: progress)
        let file = try copyOutput(run, "audio", to: folder, base: "voice-\(UUID().uuidString.prefix(8).lowercased())")
        let seconds = await MovieComposer.duration(of: file) ?? CharacterMedia.speechSeconds(MovieVoices.sampleText)
        let cost = host.recordCharacterJobs(run.jobs, work: MovieVoices.work(seconds: seconds))
        var m = characterStore.memory(id)
        m.spentUSD += cost ?? 0
        try? characterStore.saveMemory(m, for: id)
        try dropIfDiscarded(id)
        if var stored = characterStore.load(id) {
            stored.voiceSamples.append(file.lastPathComponent)
            if voiceSampleURL(stored) == nil { stored.selectedVoiceSample = file.lastPathComponent }
            saveCharacter(stored)
        }
        return (file.lastPathComponent, cost)
    }

    package func selectVoiceSample(_ name: String, for id: UUID) {
        guard var c = characterStore.load(id), c.voiceSamples.contains(name), c.selectedVoiceSample != name else { return }
        c.selectedVoiceSample = name
        saveCharacter(c)
    }

    /// Takes the sample out of the character and its file to the Trash.
    /// Also for a character not saved yet (only the file goes).
    package func deleteVoiceSample(_ name: String, for id: UUID) {
        if var c = characterStore.load(id), c.voiceSamples.contains(name) {
            c.voiceSamples.removeAll { $0 == name }
            if c.selectedVoiceSample == name { c.selectedVoiceSample = c.voiceSamples.last }
            saveCharacter(c)
        }
        let url = characterStore.voiceFolder(id).appendingPathComponent(name)
        if isAutomatedRun { try? FileManager.default.removeItem(at: url) }
        else { try? FileManager.default.trashItem(at: url, resultingItemURL: nil) }
    }

    /// Copies the graph's first file of `kind` to `folder` as `base` plus its extension.
    package func copyOutput(_ run: CharacterGraphRun, _ kind: String, to folder: URL, base: String) throws -> URL {
        guard let made = run.files.first(where: { $0.kind == kind })?.url else { throw CharacterMediaError.noOutput(kind) }
        let ext = made.pathExtension.isEmpty ? (kind == "audio" ? "wav" : "mp4") : made.pathExtension
        let file = folder.appendingPathComponent("\(base).\(ext)")
        try? FileManager.default.removeItem(at: file)
        try FileManager.default.copyItem(at: made, to: file)
        return file
    }
}

package enum CharacterMediaError: Error, CustomStringConvertible {
    case noServer, noVoice, noOutput(String), tooLong(Double), noClip, noImage
    package var description: String {
        switch self {
        case .noServer: "No GPU server for media"
        case .noImage: "the template gave no picture (it needs a Preview Image or Save Image at the end)"
        case .noClip: "The clip to copy is gone from this chat"
        case .noVoice: "They have no voice sample yet"
        case .noOutput(let kind): "The server sent back no \(kind)"
        case .tooLong(let s):
            "The words take \(String(format: "%.0f", s)) s to say; a video message holds \(Int(CharacterMedia.maxTalkSeconds)) s at most"
        }
    }
}
