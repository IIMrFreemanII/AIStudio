import AIStudioAppCore
import AppKit
import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import LLMClient
import MovieCore
import MovieStudio
import NodesRemote

extension SmokeTest {
    /// `--smoke-movie <gpu server url>`: a movie from an idea to an approved shot list against the GPU server's
    /// fake LLM (`AISTUDIO_FAKE_LLM=1`, which answers the planner's prompts with a canned script and shots): the
    /// cost gate comes first, the script and shots land in the movie; with `AISTUDIO_FAKE_MODELS=1` too, the cast's
    /// sheets and the keyframes (the fake edit marks how many pictures it got), the clips (the fake Wan starts on its
    /// start picture and ends on its end picture), the edit and its MP4; it saves, reopens and goes to the Trash.
    static func runMovie(_ model: AppModel, url: String) async -> Bool {
        func say(_ s: String) { print("[smoke-movie] \(s)"); fflush(stdout) }
        var ok = true
        func check(_ cond: Bool, _ what: String) {
            say((cond ? "ok   " : "FAIL ") + what)
            if !cond { ok = false }
        }

        let conn = ServerConnection(name: "Smoke GPU", kind: .gpu, baseURL: url)
        model.connections.save(conn, token: "smoke")
        await model.connections.test(conn.id)
        guard case .gpuOnline? = model.connections.status[conn.id] else { say("server not reachable"); return false }
        let llm = model.llm
        guard let client = llm.client(conn.id) else { say("no client"); return false }
        await llm.refresh(conn.id)
        var mid = llm.listings[conn.id]?.models.first { $0.repo == "fake/tiny" || $0.id == "fake/tiny" }?.id
        if mid == nil {
            guard let st = try? await client.install(LLMInstallRequest(url: "fake/tiny")) else { say("install failed"); return false }
            mid = st.id
            for _ in 0..<150 {
                await llm.refresh(conn.id)
                if llm.listings[conn.id]?.models.contains(where: { $0.id == mid && $0.installed == true }) == true { break }
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
        guard let mid, llm.model(LLMKey(serverID: conn.id, modelID: mid))?.installed == true else {
            say("model didn't install"); return false
        }

        // Estimates from the default job times: the fake server's jobs take no time, and what earlier runs learned
        // from them would make every task look as cheap as the next.
        try? FileManager.default.removeItem(at: model.gpuTimingsURL)

        /// With AISTUDIO_SMOKE_SNAPSHOTS=<folder>: the main window as it is, in dark and in light.
        func snapshots(_ name: String) async {
            guard let dir = ProcessInfo.processInfo.environment["AISTUDIO_SMOKE_SNAPSHOTS"],
                  let w = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil && $0.frame.width > 600 }) else { return }
            let old = w.appearance
            for (scheme, look) in [("dark", NSAppearance.Name.darkAqua), ("light", .aqua)] {
                w.appearance = NSAppearance(named: look)
                try? await Task.sleep(for: .milliseconds(700))
                guard let v = w.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { continue }
                v.cacheDisplay(in: v.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?
                    .write(to: URL(fileURLWithPath: dir).appendingPathComponent("movie-\(name)-\(scheme).png"))
            }
            w.appearance = old
        }

        func waitForGate(_ doc: MovieDocument) async {
            for _ in 0..<100 where doc.pendingGate == nil && doc.error == nil { try? await Task.sleep(for: .milliseconds(100)) }
        }
        /// Returns the most renders seen running at once (the job bar's lines). The limit is generous: on a busy Mac the
        /// fake renders take minutes, and a step that starts while the last job still runs finds no gate.
        @discardableResult
        func waitForJob(_ doc: MovieDocument, seconds: Int = 300) async -> Int {
            var most = 0
            for _ in 0..<(seconds * 10) where doc.job != nil {
                most = max(most, doc.job?.lines.count ?? 0)
                try? await Task.sleep(for: .milliseconds(100))
            }
            return most
        }

        // Idea → the gate → the script.
        let doc = model.moviesModel.newMovie()
        check(model.activeMovieID == doc.id && model.frontItem == .movie(doc.id), "the new movie is in front")
        check(model.openItems.contains(.movie(doc.id)), "it's in the Window menu's list")
        check(doc.movie.videoEngine == .minimaxH3 && doc.movie.lipSyncEngine == .longcat,
              "a new movie makes its clips with H3 and lip-syncs with LongCat")
        // The fake server walks the Wan 2.2 + S2V path first, then the other lip-sync models and H3.
        doc.movie.videoEngine = .wan22
        doc.movie.lipSyncEngine = .wanS2V
        doc.movie.llm = MovieLLM(serverID: conn.id, modelID: mid)
        doc.movie.idea = "A girl keeps a lighthouse lit through a storm."
        doc.movie.targetSeconds = 30
        model.moviesModel.requestStory(doc)
        await waitForGate(doc)
        guard let gate = doc.pendingGate else { say("FAIL no cost gate for the story: \(doc.error ?? "")"); return false }
        check(gate.estimate.lines.count == 1 && gate.estimate.lines[0].count == 2, "the gate lists two requests (bible, outline)")
        check(doc.job == nil && doc.movie.scenes.isEmpty, "nothing runs before Run")
        doc.pendingGate = nil
        gate.run()
        await waitForJob(doc)
        check(doc.error == nil, "the story was written\(doc.error.map { ": \($0)" } ?? "")")
        check(doc.movie.title == "The Last Lantern" && doc.movie.characters.count == 2 && doc.movie.locations.count == 2
              && doc.movie.characters[0].goal == "keep the light burning" && !doc.movie.premise.isEmpty,
              "the bible came in: title, premise, 2 characters with goals, 2 places")
        check(doc.movie.sequences.map(\.title) == ["The Lamp Dies", "The Run"] && doc.movie.scenes.map(\.id) == ["s1", "s2"]
              && doc.movie.scenes.map(\.location) == ["lighthouse", "cliff"] && !doc.movie.scenes.contains(where: \.isWritten),
              "the outline: 2 sequences of one scene each, at their places, not written yet")
        check(MoviePlanner.sceneSeconds(for: doc.movie) == ["s1": 15, "s2": 15], "the scenes' seconds add up to the length")
        check(doc.movie.approved == [.idea] && doc.stage == .story, "the idea is approved and the story is shown")
        check(doc.sequence == "q1", "a film in sequences opens its per-sequence pages on the first")
        check(doc.movie.voiceEngine == .breeze, "an English script gets Breeze, which follows each line's delivery")
        doc.movie.voiceEngine = .qwen3  // this pass starts with Qwen3-TTS; Breeze gets its own below
        await snapshots("story")
        doc.show(sequence: nil)  // this pass makes the whole film at once; the sequences get their own pass below

        // Story approved → the script, a scene at a time, then the critique of each sequence.
        doc.movie.approve(.story)
        model.moviesModel.requestScript(doc)
        await waitForGate(doc)
        guard let scriptGate = doc.pendingGate else { say("FAIL no cost gate for the script: \(doc.error ?? "")"); return false }
        check(scriptGate.estimate.lines.first?.count == 4, "2 scenes + 2 critiques: \(scriptGate.estimate.lines.map(\.count))")
        doc.pendingGate = nil
        scriptGate.run()
        await waitForJob(doc)
        check(doc.error == nil, "the script was written\(doc.error.map { ": \($0)" } ?? "")")
        check(doc.movie.scenes.allSatisfy(\.isWritten) && doc.movie.scenes[1].dialogue.first?.text == "Grandpa, the light!",
              "every scene is written")
        check(doc.movie.scenes[0].action.contains("gutters") && doc.movie.critiqueNotes["q1"]?.contains("slower") == true,
              "the critique revised scene 1 and left its notes: \(doc.movie.critiqueNotes)")
        check(doc.stage == .script && !doc.movie.isApproved(.script), "the script waits for approval")
        await snapshots("script")

        // Script approved → the shot list, one request per scene.
        doc.movie.approve(.script)
        model.moviesModel.requestShots(doc)
        await waitForGate(doc)
        guard let shotGate = doc.pendingGate else { say("FAIL no cost gate for the shots"); return false }
        check(shotGate.estimate.lines.first?.count == 2, "the gate counts one request per scene")
        doc.pendingGate = nil
        shotGate.run()
        await waitForJob(doc)
        check(doc.error == nil, "the shot list was written\(doc.error.map { ": \($0)" } ?? "")")
        // The fake's shots run 7 s against the scenes' 15: asked again, then noted on the page.
        check(doc.shotNotes.count == 2 && doc.shotNotes["s1"]?.contains("run 7 s") == true,
              "a shot list far off the scene's length is noted: \(doc.shotNotes)")
        check(doc.movie.shots.count == 4 && doc.movie.shots.map(\.scene) == ["s1", "s1", "s2", "s2"],
              "two shots per scene, in scene order")
        guard doc.movie.shots.count == 4 else { say("FAILED"); return false }
        check(doc.movie.shots[1].talking && doc.movie.shots[1].dialogue.first?.character == "mara",
              "the talking shot has Mara's line")
        check(doc.movie.shots[1].continuesPrevious && !doc.movie.shots[2].continuesPrevious,
              "continues within a scene, never across into the next one")
        doc.stage = .shots
        await snapshots("shotlist")
        doc.movie.approve(.shots)

        // Cast: one reference sheet per character (Qwen-Image), behind its gate.
        let spentOnWriting = doc.movie.costSpent
        model.moviesModel.requestSheets(doc)
        await waitForGate(doc)
        guard let sheetGate = doc.pendingGate else { say("FAIL no cost gate for the sheets: \(doc.error ?? "")"); return false }
        check(sheetGate.estimate.lines.map(\.count) == [2, 2] && sheetGate.estimate.usd > 0
              && sheetGate.estimate.lines.last?.label == "2 plates of places",
              "the cast gate counts a sheet per character and a plate per place, with a price: \(sheetGate.estimate.lines.map(\.label))")
        check(doc.job == nil && doc.movie.characters.allSatisfy { $0.sheets.isEmpty }, "no sheet before Run")
        doc.pendingGate = nil
        sheetGate.run()
        await waitForJob(doc)
        check(doc.error == nil, "the sheets were made\(doc.error.map { ": \($0)" } ?? "")")
        let store = model.movieStore
        let sheetFiles = doc.movie.characters.compactMap(\.selectedSheetFile).map { store.url(doc.id, relative: $0) }
        check(doc.movie.castIsReady && sheetFiles.count == 2 && sheetFiles.allSatisfy { pixelSize($0) == "1664x928" },
              "each character has a chosen 1664×928 sheet on disk")
        check(doc.movie.costSpent > spentOnWriting && doc.movie.characters.allSatisfy { ($0.sheets.first?.costUSD ?? 0) > 0 },
              "the sheets' cost is on the takes and the movie")
        let plateFiles = doc.movie.locations.compactMap(\.selectedPlateFile).map { store.url(doc.id, relative: $0) }
        check(plateFiles.count == 2 && plateFiles.allSatisfy { pixelSize($0) == "1344x768" },
              "each place has a chosen 1344×768 plate on disk")
        doc.stage = .cast
        await snapshots("places")
        doc.movie.approve(.cast)

        // Keyframes: edits of the sheets (and of the shot before, for a continuing shot), in film order.
        model.moviesModel.requestKeyframes(doc)
        await waitForGate(doc)
        guard let keyGate = doc.pendingGate else { say("FAIL no cost gate for the keyframes: \(doc.error ?? "")"); return false }
        check(keyGate.estimate.lines.map(\.label) == ["Keyframes with the cast"] && keyGate.estimate.lines[0].count == 4,
              "the keyframe gate counts four edits")
        doc.pendingGate = nil
        keyGate.run()
        await waitForJob(doc)
        check(doc.error == nil, "the keyframes were made\(doc.error.map { ": \($0)" } ?? "")")
        let keys = doc.movie.shots.map { $0.selectedKeyframeFile.map { store.url(doc.id, relative: $0) } }
        check(doc.movie.keyframesAreReady && keys.allSatisfy { $0.flatMap(pixelSize) == "1344x768" },
              "every shot has a chosen 1344×768 keyframe")
        // The fake edit's bottom row: the number of pictures / 4 (Mara's sheet and the place's plate; plus the shot
        // before for shot 2).
        let rows = keys.map { $0.flatMap { bottomRow($0) } ?? -1 }
        check(abs(rows[0] - 0.5) < 0.02 && abs(rows[1] - 0.75) < 0.02 && abs(rows[2] - 0.5) < 0.02,
              "shot 1 from the sheet and the plate, shot 2 from those and shot 1; a new scene starts afresh: \(rows)")
        let timings = GPUTimings.load(model.gpuTimingsURL)
        check(timings.jobs.keys.contains { $0.hasPrefix("qwen-image-edit@") } && timings.lastJob["qwen-image"] != nil,
              "the jobs' times were learned")
        // Another take of one shot: chosen only when picked.
        let first = doc.movie.shots[0]
        model.moviesModel.requestKeyframes(doc, shots: [first.id])
        await waitForGate(doc)
        if let g = doc.pendingGate { doc.pendingGate = nil; g.run(); await waitForJob(doc) }
        check(doc.movie.shots[0].keyframes.count == 2 && doc.movie.shots[0].selectedKeyframe == first.selectedKeyframe,
              "a retake adds a take and keeps the chosen one")
        doc.movie.approve(.keyframes)
        model.moviesModel.selectKeyframe(doc, shot: first.id, take: doc.movie.shots[0].keyframes[1].id)
        check(!doc.movie.isApproved(.keyframes) && doc.movie.isApproved(.cast),
              "choosing another take reopens Keyframes only")
        doc.movie.approve(.keyframes)
        check(doc.movie.currentStage == .voices && !doc.movie.isUnlocked(.video), "Voices come next, before the shots")

        // Voices: one designed voice per speaking character, then every line cloned from it (Qwen3-TTS).
        doc.stage = .voices  // on screen as a user would have it (the Shot List page would see the shots stretch)
        check(model.moviesModel.speakingCharacters(doc.movie).map(\.id) == ["mara"], "Mara is the one who speaks")
        model.moviesModel.requestLines(doc)
        check(doc.error?.contains("Mara") == true && doc.pendingGate == nil, "lines wait for a voice")
        doc.error = nil
        model.moviesModel.requestVoiceSamples(doc)
        await waitForGate(doc)
        guard let voiceGate = doc.pendingGate else { say("FAIL no cost gate for the voices: \(doc.error ?? "")"); return false }
        check(voiceGate.estimate.lines.map(\.count) == [1] && voiceGate.estimate.lines[0].gpu == "L40S",
              "the voice gate counts one Qwen3-TTS job on an L40S")
        doc.pendingGate = nil
        voiceGate.run()
        await waitForJob(doc)
        check(doc.error == nil, "the voice was made\(doc.error.map { ": \($0)" } ?? "")")
        let mara = doc.movie.character("mara")
        check(mara?.selectedVoiceSampleFile.map { FileManager.default.fileExists(atPath: store.url(doc.id, relative: $0).path) } ?? false
              && (mara?.voiceSamples.first?.seconds ?? 0) > 1, "Mara has a chosen voice on disk, measured")
        model.moviesModel.requestLines(doc)
        await waitForGate(doc)
        guard let lineGate = doc.pendingGate else { say("FAIL no cost gate for the lines: \(doc.error ?? "")"); return false }
        check(lineGate.estimate.lines.map(\.count) == [2], "the line gate counts both lines")
        doc.pendingGate = nil
        lineGate.run()
        await waitForJob(doc)
        check(doc.error == nil, "the lines were spoken\(doc.error.map { ": \($0)" } ?? "")")
        check(doc.movie.silentLines == 0 && doc.movie.shots.flatMap(\.dialogue).allSatisfy {
            ($0.takes.first?.seconds ?? 0) > 0.5 && $0.takes.first?.gainDB != nil }, "every line has a measured take")
        check(MovieVoices.layout(doc.movie.shots[1]).first?.start == MovieVoices.leadIn, "the line starts after a lead-in")

        // Breeze TTS 2: another voice take for Mara, then a new take of each line, cloned from her chosen (Qwen3-TTS)
        // voice and directed by its delivery. The chosen takes stay; it goes back to Qwen3-TTS afterwards.
        doc.movie.voiceEngine = .breeze
        let qwenLineTakes = doc.movie.shots.flatMap(\.dialogue).map(\.selectedTake)
        model.moviesModel.requestVoiceSamples(doc)
        await waitForGate(doc)
        if let gate = doc.pendingGate {
            check(gate.estimate.lines.map(\.count) == [1] && gate.estimate.notes.contains { $0.contains("Breeze TTS 2") }
                  && gate.estimate.notes.contains { $0.contains("non-commercial") },
                  "the Breeze voice gate names it and its non-commercial licence")
            doc.pendingGate = nil
            gate.run()
            await waitForJob(doc)
            check(doc.error == nil && doc.movie.character("mara")?.voiceSamples.count == 2
                  && doc.movie.character("mara")?.selectedVoiceSample == mara?.selectedVoiceSample,
                  "Breeze made a second voice take; the chosen one stays\(doc.error.map { ": \($0)" } ?? "")")
        } else { check(false, "no cost gate for a Breeze voice: \(doc.error ?? "")") }
        model.moviesModel.requestLines(doc)
        await waitForGate(doc)
        if let gate = doc.pendingGate {
            check(gate.estimate.lines.map(\.count) == [2] && gate.estimate.notes.contains { $0.contains("delivery") },
                  "the Breeze line gate counts both lines and says it follows their delivery")
            doc.pendingGate = nil
            gate.run()
            await waitForJob(doc)
            let dialogue = doc.movie.shots.flatMap(\.dialogue)
            check(doc.error == nil && dialogue.allSatisfy { $0.takes.count == 2 && ($0.takes.last?.seconds ?? 0) > 0.5 }
                  && dialogue.map(\.selectedTake) == qwenLineTakes,
                  "Breeze spoke a measured new take of each line; the chosen ones stay\(doc.error.map { ": \($0)" } ?? "")")
        } else { check(false, "no cost gate for Breeze lines: \(doc.error ?? "")") }
        doc.movie.voiceEngine = .qwen3
        doc.movie.approve(.voices)
        check(doc.movie.currentStage == .video && doc.movie.isUnlocked(.video),
              "then the shots: \(doc.movie.currentStage) \(doc.movie.approved.map(\.rawValue).sorted())")
        // The fake voice plays the reference first, so its lines are long: the shots stretched to fit them.
        check(doc.movie.shots[1].duration >= (MovieVoices.neededDuration(doc.movie.shots[1]) ?? 99) - 0.001
              && doc.movie.shots[1].duration > 3, "a talking shot grew to fit its line: \(doc.movie.shots[1].duration) s")

        doc.stage = .video
        // Shots: a clip per shot (Wan 2.2 image to video), the continuing one from the clip before's last frame.
        model.moviesModel.requestClips(doc)
        await waitForGate(doc)
        guard let clipGate = doc.pendingGate else { say("FAIL no cost gate for the clips: \(doc.error ?? "")"); return false }
        // A server that runs jobs in parallel (AISTUDIO_PARALLEL_JOBS on the fake one) gets each kind's two jobs at once.
        let parallel = model.moviesModel.movieParallelJobs(conn.id)
        let gpus = parallel > 1 ? "2× H100" : "H100"
        check(clipGate.estimate.lines.map(\.count) == [2, 2] && clipGate.estimate.lines.allSatisfy { $0.gpu == gpus }
              && clipGate.estimate.usd > 0,
              "the clip gate counts two Wan I2V and two lip-synced S2V jobs on \(gpus), with a price: "
              + "\(clipGate.estimate.lines.map(\.gpu))")
        check(clipGate.estimate.lines[1].usd > clipGate.estimate.lines[0].usd * 2,
              "a talking clip is priced far above a plain one: \(clipGate.estimate.lines.map(\.usd))")
        if parallel > 1 {
            check(clipGate.estimate.notes.contains { $0.contains("at once") }, "it says jobs run at once")
        }
        check(clipGate.estimate.notes.contains { $0.contains("continue") } && clipGate.estimate.notes.contains { $0.contains("S2V") },
              "it says a shot continues the one before, and that talking shots are lip-synced")
        check(doc.job == nil && doc.movie.shots.allSatisfy { $0.videos.isEmpty }, "no clip before Run")
        doc.pendingGate = nil
        clipGate.run()
        let together = await waitForJob(doc)
        check(doc.error == nil, "the clips were made\(doc.error.map { ": \($0)" } ?? "")")
        // Shot 2 continues shot 1, so those two render in order; shots 3 and 4 alongside.
        if parallel > 1 { check(together > 1, "the clips rendered \(together) at a time") }
        check(doc.movie.videosAreReady, "every shot has a chosen clip")
        guard doc.movie.videosAreReady else { say("FAILED"); return false }
        let folder = store.folder(doc.id)
        let clipURLs = doc.movie.shots.map { folder.appendingPathComponent($0.selectedVideoFile!) }
        var lengths: [Double] = []
        for u in clipURLs { lengths.append(await MovieComposer.duration(of: u) ?? 0) }
        let talkLength = (doc.movie.shots[1].duration * 16).rounded(.up) / 16
        check(zip(lengths, [4.0625, talkLength, 4.0625, talkLength]).allSatisfy { abs($0 - $1) < 0.07 },
              "the clips are 65 frames (4 s shots) and, lip-synced, as long as their voice tracks: \(lengths)")
        let talkAudio = try? await AVURLAsset(url: clipURLs[1]).loadTracks(withMediaType: .audio)
        check(talkAudio?.isEmpty == false, "the lip-synced clip carries its voice")
        check(FileManager.default.fileExists(atPath: folder.appendingPathComponent(MovieShots.voiceTrackFile(
            for: doc.movie.shots[1])).path), "its voice track was written for the server")
        check(doc.movie.shots.allSatisfy { $0.selectedVideoTake?.poster.map { FileManager.default.fileExists(
            atPath: folder.appendingPathComponent($0).path) } ?? false }, "each clip has a poster")
        // The new Wan takes record the clip mode they were made in (S2V lip-sync takes have no Fast / Quality mode).
        check(doc.movie.shots.allSatisfy { shot in
            shot.selectedVideoTake?.fast == (MovieClips.hasMode(shot, in: doc.movie) ? doc.movie.fastClips : nil)
        }, "the Wan takes record fast == \(doc.movie.fastClips) (none for the S2V ones)")
        // The fake server: frame 0 is the start picture, the last frame the end picture.
        let end1 = try? await MovieComposer.frame(of: clipURLs[0], at: .last)
        let start2 = try? await MovieComposer.frame(of: clipURLs[1], at: .first)
        let end2 = try? await MovieComposer.frame(of: clipURLs[1], at: .last)
        let key2 = doc.movie.shots[1].selectedKeyframeFile.flatMap { loadImage(folder.appendingPathComponent($0)) }
        check(close(end1, start2), "shot 2 starts on shot 1's last frame")
        _ = (end2, key2)  // a lip-synced shot has no end frame: it follows its voice
        let start3 = try? await MovieComposer.frame(of: clipURLs[2], at: .first)
        let key3 = doc.movie.shots[2].selectedKeyframeFile.flatMap { loadImage(folder.appendingPathComponent($0)) }
        check(close(start3, key3), "a new scene's shot starts on its keyframe")
        let learned = GPUTimings.load(model.gpuTimingsURL).jobs.keys
        check(learned.contains { $0.hasPrefix("wan22-i2v@") } && learned.contains { $0.hasPrefix("wan22-s2v@") },
              "clip times were learned")
        // The other lip-sync models, on the talking shots only: a new take each, at their 25 fps, with the voice in.
        let talkingIDs = doc.movie.shots.filter { MovieShots.usesLipSync($0, in: doc.movie) }.map(\.id)
        for engine in [LipSyncEngine.longcat, .infiniteTalk] {
            doc.movie.lipSyncEngine = engine
            // The Shots page's picker re-fits the shots on a change: with InfiniteTalk the fake voices' lines are too
            // long for its talking shots, which it says (expected; a race with the sheet otherwise).
            try? await Task.sleep(for: .milliseconds(300))
            if engine == .infiniteTalk, doc.error?.contains("longer than the shot can be") == true { doc.error = nil }
            let before = doc.movie.shots.map(\.videos.count)
            model.moviesModel.requestClips(doc, shots: talkingIDs)
            await waitForGate(doc)
            guard let gate = doc.pendingGate else { say("FAIL no cost gate for \(engine.title): \(doc.error ?? "")"); return false }
            let counts = gate.estimate.lines.map(\.count)
            // InfiniteTalk dubs each shot's ordinary clip, so those are counted too.
            check(engine == .infiniteTalk ? counts == [2, 2] : counts.last == 2,
                  "the \(engine.title) gate counts the talking shots: \(counts)")
            check(gate.estimate.notes.contains { $0.contains(engine.title) }, "it names \(engine.title)")
            if engine == .infiniteTalk {
                // The fake voices' 9.3 s shots are past a clip's 7.5 s: the sheet says the last frame holds.
                check(gate.estimate.notes.contains { $0.contains("7.5 s") }, "it says the long shots hold their last frame")
            }
            doc.pendingGate = nil
            gate.run()
            // InfiniteTalk renders each talking shot twice (the clip, then the dub): past the default minute when the
            // Mac is busy, and the checks below (and H3's gate after) need the job over.
            let started = Date()
            await waitForJob(doc, seconds: 600)
            check(doc.job == nil, "the \(engine.title) job finished (\(Int(Date().timeIntervalSince(started))) s)")
            // Switching to InfiniteTalk (the Shots page's picker) re-fits the shots and warns that these lines are
            // longer than its talking shots can be; any other error is a failure.
            if engine == .infiniteTalk, doc.error?.contains("longer than the shot can be") == true { doc.error = nil }
            check(doc.error == nil, "\(engine.title) made the talking clips\(doc.error.map { ": \($0)" } ?? "")")
            for id in talkingIDs {
                guard let i = doc.movie.shots.firstIndex(where: { $0.id == id }) else { continue }
                let shot = doc.movie.shots[i]
                check(shot.videos.count == before[i] + 1, "shot \(i + 1) has a new \(engine.title) take")
                guard let file = shot.videos.last?.file else { continue }
                let url = folder.appendingPathComponent(file)
                let seconds = await MovieComposer.duration(of: url) ?? 0
                let tracks = try? await AVURLAsset(url: url).loadTracks(withMediaType: .video)
                let fps = try? await tracks?.first?.load(.nominalFrameRate)
                check(abs(seconds - shot.duration) < 0.08 && abs(Double(fps ?? 0) - 25) < 0.5,
                      "its take is as long as the shot at 25 fps: \(seconds) s, \(fps ?? 0) fps")
                let audio = try? await AVURLAsset(url: url).loadTracks(withMediaType: .audio)
                check(audio?.isEmpty == false, "it carries the voice")
            }
            let learned = GPUTimings.load(model.gpuTimingsURL).jobs.keys
            check(learned.contains { $0.hasPrefix("\(engine.task)@") }, "\(engine.title) times were learned")
        }
        doc.movie.lipSyncEngine = .wanS2V

        // MiniMax H3: every shot again, each clip with its own sound; the talking shots from references (the
        // keyframe, Mara's sheet and her voice). The chosen takes stay; it goes back to Wan 2.2 afterwards.
        doc.movie.videoEngine = .minimaxH3
        let beforeH3 = doc.movie.shots.map(\.videos.count), chosen = doc.movie.shots.map(\.selectedVideo)
        model.moviesModel.requestClips(doc, shots: doc.movie.shots.map(\.id))
        await waitForGate(doc)
        if let gate = doc.pendingGate {
            let counts = gate.estimate.lines.map(\.count)
            check(counts == [2, 2] && gate.estimate.lines.allSatisfy { $0.gpu == "B200" },
                  "the H3 gate counts two clips and two talking clips on a B200: \(counts)")
            check(gate.estimate.notes.contains { $0.contains("MiniMax H3") && $0.contains("US, EU, UK and Korea") },
                  "it names H3 and its licence")
            doc.pendingGate = nil
            gate.run()
            await waitForJob(doc, seconds: 600)  // the fake encodes four full-size 24 fps clips
            check(doc.job == nil, "the H3 clips finished")
            check(doc.error == nil, "H3 made the clips\(doc.error.map { ": \($0)" } ?? "")")
            for (i, shot) in doc.movie.shots.enumerated() {
                check(shot.videos.count == beforeH3[i] + 1 && shot.selectedVideo == chosen[i],
                      "shot \(i + 1) has a new H3 take; the chosen one stays")
                guard let file = shot.videos.last?.file else { continue }
                let asset = AVURLAsset(url: folder.appendingPathComponent(file))
                let seconds = await MovieComposer.duration(of: folder.appendingPathComponent(file)) ?? 0
                let track = try? await asset.loadTracks(withMediaType: .video).first
                let fps = try? await track?.load(.nominalFrameRate)
                let size = try? await track?.load(.naturalSize)
                let audio = try? await asset.loadTracks(withMediaType: .audio)
                check(seconds >= max(5, shot.duration) - 0.05 && abs(Double(fps ?? 0) - 24) < 0.5
                      && size == CGSize(width: 1344, height: 768) && audio?.isEmpty == false,
                      "its take is 1344×768 at 24 fps, at least 5 s and as long as the shot, with sound: \(seconds) s")
            }
            // The edit with these takes: each clip's own sound, for its shot's length.
            var h3 = doc.movie
            for i in h3.shots.indices { h3.shots[i].selectedVideo = h3.shots[i].videos.last?.id }
            let files = h3.shots.compactMap(\.selectedVideoFile)
            let t = MovieTimeline(movie: h3, durations: await MovieComposer.durations(of: files, in: folder))
            check(t.sounds.filter { $0.kind == .clip }.count == 4 && !t.sounds.contains { $0.kind == .dialogue }
                  && zip(t.clips, h3.shots).allSatisfy { abs($0.duration - $1.duration) < 0.01 }
                  && t.subtitles.count == 2,
                  "its edit plays each clip's own sound for the shot's length, with the lines as subtitles")
            let learned = GPUTimings.load(model.gpuTimingsURL).jobs.keys
            check(learned.contains { $0.hasPrefix("h3-video@") } && learned.contains { $0.hasPrefix("h3-references@") },
                  "H3 times were learned")

            // Final render in Quality: choose the fast H3 takes, then make them again with the same seeds.
            for i in doc.movie.shots.indices { doc.movie.shots[i].selectedVideo = doc.movie.shots[i].videos.last?.id }
            let fastTakes = doc.movie.shots.map { (count: $0.videos.count, take: $0.videos.last) }
            check(fastTakes.allSatisfy { $0.take?.fast == true && $0.take?.seed != nil }, "the H3 takes are Fast and keep their seeds")
            model.moviesModel.requestFinalRender(doc)
            await waitForGate(doc)
            if let gate = doc.pendingGate {
                check(gate.estimate.notes.contains { $0.contains("Quality mode") }, "the final render's sheet says Quality")
                doc.pendingGate = nil
                gate.run()
                await waitForJob(doc, seconds: 600)
                check(doc.job == nil, "the final render finished")
                check(doc.error == nil, "H3 made the Quality clips\(doc.error.map { ": \($0)" } ?? "")")
                for (i, shot) in doc.movie.shots.enumerated() {
                    guard let old = fastTakes[i].take else { continue }
                    let now = shot.selectedVideoTake
                    check(shot.videos.count == fastTakes[i].count + 1 && now?.id != old.id && now?.fast == false
                          && now?.seed == old.seed && shot.videos.contains { $0.id == old.id },
                          "shot \(i + 1)'s chosen take is a Quality one with the same seed; the Fast take stays")
                }
                let quality = GPUTimings.load(model.gpuTimingsURL).jobs.keys
                check(quality.contains { $0.hasPrefix("h3-video:quality@") }, "H3 Quality times were learned apart")
            } else { check(false, "no cost gate for the final render: \(doc.error ?? "")") }

            // Fastest (AnyFlow 2.0): one plain shot's clip; its sheet says so and its take is marked Fastest.
            if let plain = doc.movie.shots.first(where: { !MovieH3.usesReferences($0, in: doc.movie) }) {
                doc.movie.clipSpeed = .fastest
                model.moviesModel.requestClips(doc, shots: [plain.id])
                await waitForGate(doc)
                if let gate = doc.pendingGate {
                    check(gate.estimate.notes.contains { $0.contains("AnyFlow 2.0") }, "the Fastest sheet names AnyFlow 2.0")
                    doc.pendingGate = nil
                    gate.run()
                    await waitForJob(doc, seconds: 600)
                    check(doc.error == nil, "H3 made the Fastest clip\(doc.error.map { ": \($0)" } ?? "")")
                    let take = doc.movie.shots.first { $0.id == plain.id }?.videos.last
                    check(take?.fast == true && take?.fastest == true, "the plain shot's new take is marked Fastest")
                } else { check(false, "no cost gate for the Fastest clip: \(doc.error ?? "")") }
                doc.movie.clipSpeed = .fast
            }
            // Talking shots (H3 References with the speakers' voices) have Fastest too.
            if let talking = doc.movie.shots.first(where: { MovieH3.usesReferences($0, in: doc.movie) }) {
                doc.movie.clipSpeed = .fastest
                final class Seen: @unchecked Sendable { var jobs: [RemoteJobRecord] = [] }
                let seen = Seen()
                let watch = RemoteJobLog.observe { r in seen.jobs.append(r) }
                defer { RemoteJobLog.remove(watch) }
                model.moviesModel.requestClips(doc, shots: [talking.id])
                await waitForGate(doc)
                if let gate = doc.pendingGate {
                    check(gate.estimate.notes.contains { $0.contains("AnyFlow 2.0") } && !gate.estimate.notes.contains { $0.contains("run Fast") },
                          "the talking shot's Fastest sheet names AnyFlow 2.0")
                    doc.pendingGate = nil
                    gate.run()
                    await waitForJob(doc, seconds: 600)
                    check(doc.error == nil, "H3 References made the Fastest clip\(doc.error.map { ": \($0)" } ?? "")")
                    let take = doc.movie.shots.first { $0.id == talking.id }?.videos.last
                    check(take?.fast == true && take?.fastest == true, "the talking shot's new take is marked Fastest")
                    let fastest = seen.jobs.last
                    check(fastest?.task == "h3-references" && fastest?.fastest == true,
                          "the references job ran AnyFlow 2.0 (\(fastest?.task ?? "none"), fastest \(String(describing: fastest?.fastest)))")
                } else { check(false, "no cost gate for the talking Fastest clip: \(doc.error ?? "")") }
                doc.movie.clipSpeed = .fast
            } else { check(false, "the smoke movie has a talking H3 shot") }
            for i in doc.movie.shots.indices { doc.movie.shots[i].selectedVideo = chosen[i] }
        } else { check(false, "no cost gate for H3 clips: \(doc.error ?? "")") }
        doc.movie.videoEngine = .wan22
        // The Shots page's engine picker reopens the later stages when the engine changes: let it, then approve.
        try? await Task.sleep(for: .milliseconds(300))
        doc.movie.approve(.video)

        doc.stage = .sound
        // Sound: effects per shot (Stable Audio 3), music per scene (ACE-Step), both behind their gates.
        check(doc.movie.currentStage == .sound, "Sound comes next: \(doc.movie.currentStage)")
        doc.movie.music = MovieSound.cues(for: doc.movie)
        check(doc.movie.music.allSatisfy { $0.prompt.contains("main theme: a music-box melody") && $0.prompt.contains("Mara's motif") },
              "each cue carries the film's theme and Mara's motif: \(doc.movie.music.first?.prompt ?? "")")
        model.moviesModel.requestEffects(doc)
        await waitForGate(doc)
        guard let fxGate = doc.pendingGate else { say("FAIL no cost gate for the effects: \(doc.error ?? "")"); return false }
        check(fxGate.estimate.lines.map(\.count) == [4], "the effects gate counts four shots")
        doc.pendingGate = nil
        fxGate.run()
        await waitForJob(doc)
        check(doc.error == nil && doc.movie.shots.allSatisfy { $0.selectedSound != nil },
              "every shot has its effects\(doc.error.map { ": \($0)" } ?? "")")
        model.moviesModel.requestMusic(doc)
        await waitForGate(doc)
        guard let musicGate = doc.pendingGate else { say("FAIL no cost gate for the music: \(doc.error ?? "")"); return false }
        check(musicGate.estimate.lines.map(\.count) == [2], "the music gate counts two scenes")
        doc.pendingGate = nil
        musicGate.run()
        await waitForJob(doc)
        check(doc.error == nil && doc.movie.music.count == 2 && doc.movie.music.allSatisfy { ($0.selectedTake?.seconds ?? 0) >= 10 },
              "each scene has its music, at least 10 s\(doc.error.map { ": \($0)" } ?? "")")
        // A take's bar: stopped, a click halfway only moves the playhead; play starts there; a click while it plays
        // plays on from the new place; pause keeps the place.
        if let fx = doc.movie.shots[0].sounds.first(where: { $0.id == doc.movie.shots[0].selectedSound })?.file {
            let url = store.folder(doc.id).appendingPathComponent(fx)
            let player = MovieSoundPlayer.shared
            player.seek(url, fraction: 0.5)
            check(player.current == url && !player.isPlaying && abs(player.position - player.duration / 2) < 0.01,
                  "stopped, a click halfway moves the playhead without playing: \(player.position) of \(player.duration) s")
            player.toggle(url)
            check(player.isPlaying && abs(player.position - player.duration / 2) < 0.2, "play starts from there")
            player.seek(url, fraction: 0.25)
            check(player.isPlaying && abs(player.position - player.duration / 4) < 0.2, "a click while playing plays on from there")
            player.toggle(url)
            let paused = player.position
            check(!player.isPlaying && paused >= player.duration / 4 - 0.2, "pause keeps the place")
            player.restart(url)
            check(player.isPlaying && player.position < 0.2, "replay starts from the top")
            // The viewer: a shot's takes, titled, at the one asked for; opening it stops the bar's sound.
            model.moviesModel.openMovieViewer(doc, takes: doc.movie.shots[0].sounds, name: "Shot 1 effects",
                                  take: doc.movie.shots[0].selectedSound)
            check(model.chatViewer?.urls.first == url && model.chatViewer?.titles?.first == "Shot 1 effects · Take 1"
                  && player.current == nil, "a sound take opens in the viewer and the bar stops")
            model.chatViewer = nil
        }
        model.moviesModel.viewShotClips(doc, shot: doc.movie.shots[0].id)
        let clips = doc.movie.shots[0].videos
        check(model.chatViewer?.urls.count == clips.count && model.chatViewer?.titles?.last == "Shot 1 · Take \(clips.count)"
              && model.chatViewer.map { $0.urls[$0.index].lastPathComponent }
                == doc.movie.shots[0].selectedVideoFile.map { ($0 as NSString).lastPathComponent },
              "shot 1's clips open in the viewer at the chosen take: \(String(describing: model.chatViewer?.titles))")
        model.moviesModel.viewKeyframes(doc, shot: doc.movie.shots[0].id)
        check(model.chatViewer?.titles?.first == "Shot 1 keyframe · Take 1", "and its keyframes")
        if let c = doc.movie.characters.first {
            model.moviesModel.viewSheets(doc, character: c.id)
            check(model.chatViewer?.titles?.first == "\(c.name) sheet · Take 1", "and a character's sheets")
        }
        model.chatViewer = nil
        doc.movie.approve(.sound)
        check(doc.movie.currentStage == .edit, "then the edit")

        doc.stage = .edit
        // Edit: the timeline, a reorder, and the MP4 (free: on this Mac).
        let timeline = await model.moviesModel.movieTimeline(doc)
        check(timeline.clips.count == 4 && abs(timeline.duration - lengths.reduce(0, +)) < 0.01
              && timeline.clips[0].fadeIn == MovieTimeline.fade, "the timeline has the four clips, the first fading in")
        let ids = doc.movie.shots.map(\.id)
        model.moviesModel.moveShot(doc, ids[3], before: ids[2])
        check(doc.movie.shots.map(\.id) == [ids[0], ids[1], ids[3], ids[2]], "a clip dragged before another moves there")
        model.moviesModel.moveShot(doc, ids[2], before: ids[3])
        check(doc.movie.shots.map(\.id) == ids, "and back")
        doc.movie.shots[1].trimEnd = 1
        let trimmed = await model.moviesModel.movieTimeline(doc)
        check(abs(trimmed.duration - (timeline.duration - 1)) < 0.01, "a trim shortens the film")
        check(trimmed.sounds.filter { $0.kind == .dialogue }.count == 2 && trimmed.sounds.filter { $0.kind == .effects }.count == 4
              && trimmed.sounds.filter { $0.kind == .music }.count == 2 && trimmed.subtitles.count == 2,
              "the timeline has both lines, four effects, two pieces of music and two subtitles")
        if let music = trimmed.sounds.first(where: { $0.kind == .music }),
           let line = trimmed.sounds.first(where: { $0.kind == .dialogue }) {
            let points = trimmed.volume(for: music)
            let under = points.filter { $0.time >= line.start && $0.time <= line.end }.map(\.gain)
            check(!under.isEmpty && under.allSatisfy { $0 < music.gain * 0.5 }, "the music dips under the line")
        }
        let film = await model.moviesModel.exportMovie(doc)
        check(doc.error == nil && film != nil, "the film was exported\(doc.error.map { ": \($0)" } ?? "")")
        if let film {
            let audio = (try? await AVURLAsset(url: film).loadTracks(withMediaType: .audio)) ?? []
            check(!audio.isEmpty, "with sound")
            let srt = (try? String(contentsOf: film.deletingPathExtension().appendingPathExtension("srt"), encoding: .utf8)) ?? ""
            check(srt.hasPrefix("1\n00:00:") && srt.contains("Grandpa, the light!"), "and an .srt beside it")
            check(srt.contains(": Grandpa, the light!"), "that names who speaks")
            let chapters = (try? await MovieChapters.read(film)) ?? []
            check(chapters.map(\.title) == trimmed.chapters.map(\.title) && chapters.count == doc.movie.sequences.count
                  && chapters.count > 1, "and a chapter per sequence: \(chapters.map(\.title))")
        }
        doc.movie.mix.burnSubtitles = true
        let burned = await model.moviesModel.exportMovie(doc, to: store.folder(doc.id, .renders).appendingPathComponent("burned.mp4"))
        check(doc.error == nil && burned != nil, "an export with burned-in subtitles works\(doc.error.map { ": \($0)" } ?? "")")
        doc.movie.mix.burnSubtitles = false
        if let film {
            let asset = AVURLAsset(url: film)
            let track = try? await asset.loadTracks(withMediaType: .video).first
            let info = try? await track?.load(.naturalSize, .nominalFrameRate, .timeRange)
            check(info.map { $0.0 == CGSize(width: 832, height: 480) && abs($0.1 - 24) < 0.5
                && abs($0.2.duration.seconds - trimmed.duration) < 0.1 } ?? false,
                  "an 832×480 MP4 at 24 fps, as long as the timeline: \(String(describing: info))")
            check(film.path.hasPrefix(store.folder(doc.id, .renders).path), "in the movie's renders folder")
        }
        // Export in 4K (Fast): SeedVR2 copies of the chosen clips (the fake server resizes), a cost sheet that always
        // asks, then the film composed at 4K; a second 4K export reuses the copies and asks nothing.
        do {
            for (w, h) in [(832, 480), (1344, 768), (480, 832), (640, 640)] {
                let mine = Movie4K.size(of: (w, h)), theirs = Upscale.targetSize(width: w, height: h, target: "4k", maxLong: Upscale.videoMaxLong)
                check(theirs.map { $0.width == mine.width && $0.height == mine.height } == true,
                      "Movie4K.size agrees with Upscale.targetSize for \(w)×\(h): \(mine) vs \(String(describing: theirs))")
            }
            let size4K = Movie4K.size(of: doc.movie.videoSize)
            let chosen = doc.movie.shots.compactMap(\.selectedVideoTake)
            check(chosen.count == 4 && chosen.allSatisfy { $0.upscaled == nil }
                  && Movie4K.pending(doc.movie, fast: true, sequence: nil).count == 4, "no clip has a 4K copy yet")
            final class Run { var out: URL?; var finished = false }
            func start4K(_ to: URL) -> Run {
                let run = Run()
                Task { @MainActor in
                    run.out = await model.moviesModel.exportMovie(doc, to: to, codec: .hevc, fourK: true, fourKFast: true)
                    run.finished = true
                }
                return run
            }
            let url4K = store.folder(doc.id, .renders).appendingPathComponent("smoke-4k.mp4")
            let first = start4K(url4K)
            for _ in 0..<200 where doc.pendingGate == nil && !first.finished { try? await Task.sleep(for: .milliseconds(100)) }
            check(doc.pendingGate != nil, "a 4K export asks with a cost sheet first (\(doc.error ?? "no error"))")
            if let gate = doc.pendingGate {
                check(gate.estimate.title == "Export in 4K"
                      && gate.estimate.lines.filter { $0.label.hasPrefix("Upscale shot ") && $0.label.hasSuffix("to 4K · Fast") }.count == 4
                      && gate.estimate.lines.count == 5 && gate.estimate.lines.allSatisfy { $0.usd >= 0 },
                      "the sheet has a line per clip and one for the GPU's start and idle: \(gate.estimate.lines.map(\.label))")
                doc.pendingGate = nil  // what Run does: close the sheet, then run
                gate.run()
            }
            for _ in 0..<3000 where !first.finished { try? await Task.sleep(for: .milliseconds(100)) }
            check(first.finished && first.out == url4K && doc.error == nil,
                  "the 4K film was exported\(doc.error.map { ": \($0)" } ?? "")")
            let copies = doc.movie.shots.compactMap(\.selectedVideoTake)
            check(copies.count == 4 && copies.allSatisfy { t in
                t.upscaled.map { $0.fast && $0.file == Movie4K.file(for: t) && $0.width == size4K.width && $0.height == size4K.height
                    && FileManager.default.fileExists(atPath: folder.appendingPathComponent($0.file).path) } ?? false
            }, "every chosen clip got its 4K copy, saved next to it: \(copies.map { $0.upscaled?.file ?? "none" })")
            if let t = copies.first?.upscaled {
                let copy = AVURLAsset(url: folder.appendingPathComponent(t.file))
                let copySize = try? await copy.loadTracks(withMediaType: .video).first?.load(.naturalSize)
                check(copySize == CGSize(width: size4K.width, height: size4K.height), "a copy is \(size4K.width)×\(size4K.height): \(String(describing: copySize))")
            }
            let reloaded = try? store.load(doc.id)
            check(reloaded?.shots.compactMap(\.selectedVideoTake).allSatisfy { $0.upscaled != nil } == true,
                  "the copies are saved with the movie")
            if let out = first.out {
                let track = try? await AVURLAsset(url: out).loadTracks(withMediaType: .video).first
                let info = try? await track?.load(.naturalSize)
                check(info == CGSize(width: size4K.width, height: size4K.height), "the 4K film's video is \(size4K.width)×\(size4K.height): \(String(describing: info))")
                let audio = (try? await AVURLAsset(url: out).loadTracks(withMediaType: .audio)) ?? []
                check(!audio.isEmpty, "with sound")
            }
            check(Movie4K.pending(doc.movie, fast: true, sequence: nil).isEmpty
                  && Movie4K.pending(doc.movie, fast: false, sequence: nil).count == 4, "Fast copies satisfy a Fast export but not a Quality one")
            let url4Kb = store.folder(doc.id, .renders).appendingPathComponent("smoke-4k-again.mp4")
            let second = start4K(url4Kb)
            for _ in 0..<3000 where !second.finished && doc.pendingGate == nil { try? await Task.sleep(for: .milliseconds(100)) }
            check(doc.pendingGate == nil && second.finished && second.out == url4Kb,
                  "a second 4K export upscales nothing and asks nothing")
            if doc.pendingGate != nil { doc.pendingGate = nil }
            check(model.moviesModel.exportName(doc, fourK: true) == model.moviesModel.exportName(doc).dropLast(4) + " 4K.mp4", "the 4K file is named \"<title> 4K.mp4\"")
        }
        // A busy server: other work holds every Wan I2V GPU, so two retakes that could run at once go one at a time
        // (one always runs; the next waits until a GPU is free), and both still finish.
        if parallel > 1, let png = try? Data(contentsOf: folder.appendingPathComponent(doc.movie.shots[0].selectedKeyframeFile!)) {
            let gpu = GPUJobClient(baseURL: URL(string: url)!, token: "smoke")
            var blockers: [String] = []
            if let image = try? await gpu.uploadPNG(png) {
                for _ in 0..<parallel {
                    if let j = try? await gpu.submit(task: "wan22-i2v", params: ["steps": 60, "fast": false, "length": 5,
                                                                                 "width": 256, "height": 256],
                                                     inputs: ["image": image]) { blockers.append(j.id) }
                }
            }
            let held = (try? await gpu.info())?.freeSlots("wan22-i2v")
            check(blockers.count == parallel && held == 0, "other work holds every I2V GPU: \(blockers.count) jobs, \(String(describing: held)) free")
            let retakes = [doc.movie.shots[0].id, doc.movie.shots[2].id]
            let before = retakes.map { id in doc.movie.shots.first { $0.id == id }!.videos.count }
            model.moviesModel.requestClips(doc, shots: retakes)
            await waitForGate(doc)
            if let g = doc.pendingGate {
                doc.pendingGate = nil
                g.run()
                let together = await waitForJob(doc)
                check(doc.error == nil && together == 1, "on a busy server the retakes ran one at a time: \(together) at once\(doc.error.map { ", \($0)" } ?? "")")
                let after = retakes.map { id in doc.movie.shots.first { $0.id == id }!.videos.count }
                check(after == before.map { $0 + 1 }, "and both were made: \(before) → \(after)")
            } else {
                check(false, "no cost gate for the retakes: \(doc.error ?? "")")
            }
        }
        // Dialogue across cuts, on a copy: a line carried over the cut (L), one started early (J), one off screen.
        do {
            var m = doc.movie
            let take = m.shots[1].dialogue[0]
            var carried = DialogueLine(character: take.character, text: "Hold on.", takes: take.takes,
                                       selectedTake: take.selectedTake, carry: true)
            carried.id = UUID()
            m.shots[0].dialogue = [carried]
            let seconds = take.takes.first { $0.id == take.selectedTake }?.seconds ?? 0
            m.shots[0].duration = 2  // shorter than the line: it runs on over shot 2
            let t = MovieTimeline(movie: m, durations: [:])
            let c0 = t.clips[0], c1 = t.clips[1]
            let l0 = t.sounds.first { $0.id == "line-\(carried.id.uuidString)" }
            let l1 = t.sounds.first { $0.id == "line-\(take.id.uuidString)" }
            check(seconds > 2.5 && (l0?.end ?? 0) > c0.end + 0.3 && abs((l0?.duration ?? 0) - seconds) < 0.05,
                  "an L cut's line runs on over the next shot: \(l0.map { "\($0.start)–\($0.end)" } ?? "none") vs cut at \(c0.end)")
            check((l1?.start ?? 0) >= (l0?.end ?? 99) + MovieVoices.gap - 0.01 && (l1?.start ?? 0) > c1.start,
                  "the next shot's own line waits for it")
            var j = doc.movie
            j.shots[1].dialogue[0].lead = 1
            let tj = MovieTimeline(movie: j, durations: [:])
            let lj = tj.sounds.first { $0.id == "line-\(take.id.uuidString)" }
            check(abs((lj?.start ?? 0) - (tj.clips[1].start - 1)) < 0.05, "a J cut's line starts a second before its shot")
            let track = store.folder(doc.id).appendingPathComponent("audio/smoke-j.wav")
            try? MovieVoices.voiceTrack(j.shots[1], folder: store.folder(doc.id), duration: j.shots[1].duration, to: track)
            let trackSeconds = (try? AVAudioFile(forReading: track)).map { Double($0.length) / $0.fileFormat.sampleRate } ?? 0
            check(abs(trackSeconds - j.shots[1].duration) < 0.05, "its lip-sync track stays the shot's length")
            var o = doc.movie
            for k in o.shots[3].dialogue.indices { o.shots[3].dialogue[k].mode = .offScreen }
            check(!MovieShots.usesLipSync(o.shots[3], in: o) && MovieShots.usesLipSync(doc.movie.shots[3], in: doc.movie),
                  "an off-screen line isn't lip-synced")
            let to = MovieTimeline(movie: o, durations: [:])
            check(to.subtitles.contains { $0.shown.hasPrefix("(O.S.) ") }, "and its subtitle says it's off screen")
        }

        // A long film is made a sequence at a time: split this one in two, and each goes on by itself.
        if doc.movie.scenes.count >= 2 {
            let last = doc.movie.scenes[doc.movie.scenes.count - 1].id
            doc.movie.sequences = [MovieSequence(id: "q1", title: "Opening"), MovieSequence(id: "q2", title: "Ending", act: 3)]
            doc.movie.scenes[doc.movie.scenes.count - 1].sequence = "q2"
            for s in MovieStage.allCases where s.isPerSequence { doc.movie.approve(s, in: "q2") }
            check(doc.movie.isApproved(.sound) && doc.movie.editIsApprovable, "split in two sequences, both approved")
            doc.show(sequence: "q2")
            let q2 = doc.movie.shots(in: last).map(\.id)
            check(doc.scopeShots.map(\.id) == q2 && !q2.isEmpty, "sequence 2 shows its own \(q2.count) shots")
            doc.reopen(.keyframes)
            check(doc.movie.isApproved(.keyframes, in: "q1") && !doc.movie.isApproved(.keyframes, in: "q2")
                  && doc.movie.isApproved(.cast) && !doc.movie.isApproved(.edit) && !doc.movie.editIsApprovable
                  && doc.movie.currentStage(in: "q2") == .keyframes,
                  "reopening sequence 2's keyframes leaves sequence 1 and the cast: \(doc.movie.sequenceApproved)")
            doc.stage = .keyframes
            await snapshots("sequences")
            model.moviesModel.requestKeyframes(doc)
            await waitForGate(doc)
            if let g = doc.pendingGate {
                check(g.estimate.title.contains("Sequence 2") && g.estimate.lines.reduce(0) { $0 + $1.count } == q2.count,
                      "its cost sheet covers only sequence 2: \(g.estimate.title), \(g.estimate.lines.map(\.count))")
                doc.pendingGate = nil
            } else {
                check(false, "no cost gate for sequence 2's keyframes: \(doc.error ?? "")")
            }
            doc.job = nil
            for s in [MovieStage.keyframes, .voices, .video, .sound] { doc.approve(s) }
            check(doc.movie.editIsApprovable && doc.movie.isUnlocked(.edit), "approved again, the edit can be")
            // Exported, the film has a chapter per sequence; one sequence exports on its own.
            let renders = store.folder(doc.id, .renders)
            if let film = await model.moviesModel.exportMovie(doc, to: renders.appendingPathComponent("chapters.mp4")) {
                let chapters = (try? await MovieChapters.read(film)) ?? []
                check(chapters.map(\.title) == ["Act 1 · Opening", "Act 3 · Ending"] && chapters.first?.start == 0,
                      "the film has a chapter per sequence: \(chapters)")
                let audio = (try? await AVURLAsset(url: film).loadTracks(withMediaType: .audio)) ?? []
                check(!audio.isEmpty, "and keeps its sound")
            } else {
                check(false, "the film in sequences exports: \(doc.error ?? "")")
            }
            check(model.moviesModel.exportName(doc, sequence: "q2") == "\(doc.movie.title) – Ending.mp4", "a sequence's file is named after it")
            let alone = await model.moviesModel.movieTimeline(doc, sequence: "q2")
            if let ending = await model.moviesModel.exportMovie(doc, sequence: "q2") {
                let d = (try? await AVURLAsset(url: ending).load(.duration).seconds) ?? 0
                check(ending.lastPathComponent == model.moviesModel.exportName(doc, sequence: "q2") && abs(d - alone.duration) < 0.1
                      && alone.clips.count == q2.count,
                      "sequence 2 exports on its own: \(ending.lastPathComponent), \(d) s of \(alone.duration)")
                check((try? await MovieChapters.read(ending))?.isEmpty == true, "without chapters")
            } else {
                check(false, "sequence 2 exports: \(doc.error ?? "")")
            }
            doc.stage = .edit
            await snapshots("edit")
            doc.movie.budget = 0.5
            doc.stage = .idea
            await snapshots("budget")
            doc.movie.budget = nil
            doc.show(sequence: nil)
            doc.stage = .edit
        }
        doc.movie.approve(.edit)

        // Saved, closed, reopened as it was, then trashed.
        model.moviesModel.saveMovies()
        let id = doc.id
        let snapshot = doc.movie
        model.moviesModel.closeMovie(id)
        check(model.activeMovieID == nil && !model.openItems.contains(.movie(id)), "⌘W closed it")
        check(model.movieSummaries.first?.id == id && model.movieSummaries.first?.stage == .edit, "the list shows it at Edit")
        model.moviesModel.openMovie(id)
        check(model.activeMovie?.movie == snapshot, "it reopens exactly as saved")
        model.moviesModel.deleteMovie(id)
        check(!model.movieSummaries.contains { $0.id == id } && model.activeMovieID == nil, "deleted")

        model.connections.remove(conn.id)
        say(ok ? "PASS" : "FAILED")
        return ok
    }

    /// Whether two pictures look alike (8×8 averages within a few percent; H.264 and resizing blur them a little).
    private static func close(_ a: CGImage?, _ b: CGImage?) -> Bool {
        guard let a, let b, let x = tiny(a), let y = tiny(b) else { return false }
        let diff = zip(x, y).map { abs($0 - $1) }.reduce(0, +) / Double(x.count)
        if diff >= 0.08 { print("[smoke-movie]      pictures differ by \(diff)") }
        return diff < 0.08  // H.264 noise on a first frame reaches about 0.065; another picture is 0.25 or more
    }

    private static func tiny(_ image: CGImage) -> [Double]? {
        var px = [UInt8](repeating: 0, count: 8 * 8 * 4)
        guard let ctx = CGContext(data: &px, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 32,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: 8, height: 8))
        return px.enumerated().filter { $0.offset % 4 != 3 }.map { Double($0.element) / 255 }
    }

    private static func loadImage(_ url: URL) -> CGImage? {
        CGImageSourceCreateWithURL(url as CFURL, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
    }

    /// "1344x768".
    private static func pixelSize(_ url: URL) -> String? {
        Thumbnail.pixelSize(url.path).map { "\($0.width)x\($0.height)" }
    }

    /// The bottom-left pixel's red channel, 0…1.
    private static func bottomRow(_ url: URL) -> Double? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        var px = [UInt8](repeating: 0, count: 4)
        guard let ctx = CGContext(data: &px, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        // The image's bottom-left pixel lands on the 1×1 context (CG's origin is bottom left).
        ctx.interpolationQuality = .none
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return Double(px[0]) / 255
    }
}
