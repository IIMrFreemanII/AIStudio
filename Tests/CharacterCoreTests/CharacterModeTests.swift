import Foundation
import GraphRuntime
import MovieCore
import Testing
@testable import CharacterCore

private func hero() -> Character { Character(name: "Ava", age: 28, gender: "woman", look: "red hair") }

private func node(_ t: MovieTemplate, _ type: String) -> GraphNode? { t.graph.nodes.first { $0.type == type } }

/// Fast / Quality for a character's photos (Chroma) and videos (Wan 2.2).
@Suite struct CharacterModeTests {
    @Test func oldCharacterJSONKeepsToday() throws {
        let json = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","name":"Ava"}"#
        let c = try JSONDecoder().decode(Character.self, from: Data(json.utf8))
        #expect(c.fastPhotos == false)
        #expect(c.fastVideos == true)
    }

    @Test func modesRoundTrip() throws {
        var c = hero()
        #expect(c.fastPhotos == false && c.fastVideos == true)
        c.fastPhotos = true
        c.fastVideos = false
        let back = try JSONDecoder().decode(Character.self, from: JSONEncoder().encode(c))
        #expect(back.fastPhotos == true)
        #expect(back.fastVideos == false)
        #expect(back == c)
    }

    @Test func chromaTemplateCarriesTheMode() {
        for fast in [true, false] {
            let t = CharacterArt.template(.chroma, loras: 1, fast: fast)
            let gen = node(t, "RemoteChroma")
            #expect(gen?.inputs["fast"] == .value(.bool(fast)))
            #expect(gen?.inputs["steps"] == .value(.int(0)))
            #expect(gen?.inputs["guidance"] == .value(.double(0)))
        }
        #expect(node(CharacterArt.template(.chroma, loras: 0), "RemoteChroma")?.inputs["fast"] == .value(.bool(false)))
        #expect(node(CharacterArt.template(.sdxl, loras: 0, fast: true), "RemoteSDXL")?.inputs["fast"] == nil)
        #expect(node(CharacterArt.template(.minimax, loras: 0, fast: true), "RemoteH3Image")?.inputs["fast"] == nil)
    }

    @Test func videoHelperSetsFastOnWanOnly() {
        let base = MovieShots.template(name: "character-video")
        for fast in [true, false] {
            let t = CharacterMedia.videoMode(fast, base)
            var seen = 0
            for (new, old) in zip(t.graph.nodes, base.graph.nodes) {
                if CharacterMedia.wanNodeTypes.contains(new.type) {
                    #expect(new.inputs["fast"] == .value(.bool(fast)))
                    seen += 1
                } else {
                    #expect(new.inputs == old.inputs)
                }
            }
            #expect(seen >= 1)
        }
        #expect(node(CharacterMedia.videoTemplate(fast: false), "RemoteWanImageToVideo")?.inputs["fast"] == .value(.bool(false)))
        // Wan-Animate has no mode.
        let motion = CharacterMedia.motionTemplate()
        #expect(CharacterMedia.videoMode(false, motion).graph.nodes.map(\.inputs) == motion.graph.nodes.map(\.inputs))
    }

    @Test func jobsCarryTheModes() {
        var c = hero()
        c.artModel.family = .chroma
        // Today's behaviour: Quality photos, Fast videos.
        let video = CharacterMedia.jobs(.video, character: c, text: "", hasVoiceSample: true)
        #expect(video.map(\.task) == ["chroma", "wan22-i2v"])
        #expect(video.map(\.fast) == [false, true])
        c.fastPhotos = true
        c.fastVideos = false
        let both = CharacterMedia.jobs(.video, character: c, text: "", hasVoiceSample: true)
        #expect(both.map(\.fast) == [true, false])
        #expect(both[0].timing == GPUTimings.timingTask("chroma", fast: true))
        #expect(both[1].timing == GPUTimings.timingTask("wan22-i2v", fast: false))
        // Models with one mode, and a Chroma fine-tune, are not "fast" photos.
        c.artModel.variant = "some-finetune"
        #expect(CharacterMedia.photoJob(c).fast == false)
        c.artModel = ArtModel(family: .sdxl)
        #expect(CharacterMedia.photoJob(c).fast == true)
        #expect(CharacterMedia.photoJob(c).timing == "sdxl")
    }

    @Test func qualityVideoAsksForADifferentTiming() {
        let c = hero()
        let fast = CharacterMedia.clipJob(c, fast: true)
        let quality = CharacterMedia.clipJob(c, fast: false)
        #expect(fast.timing != quality.timing)
        #expect(fast.task == quality.task)
        // The estimate follows the job's timing name: learned Quality seconds make a Quality redo cost more.
        var timings = GPUTimings()
        timings.record(task: fast.timing, megapixels: fast.work, gpuSeconds: 10, loadSeconds: 0)
        timings.record(task: quality.timing, megapixels: quality.work, gpuSeconds: 100, loadSeconds: 0)
        let f = CharacterMedia.estimate(jobs: [fast], timings: timings, price: { _ in 0.01 }, warm: { _ in true })
        let q = CharacterMedia.estimate(jobs: [quality], timings: timings, price: { _ in 0.01 }, warm: { _ in true })
        #expect(f != nil && q != nil)
        #expect((q ?? 0) > (f ?? 0))
    }
}
