import Foundation
import GraphRuntime
import MovieCore
import Testing
@testable import CharacterCore

private func hero() -> Character { Character(name: "Ava", age: 28, gender: "woman", look: "red hair") }

private func node(_ t: MovieTemplate, _ type: String) -> GraphNode? { t.graph.nodes.first { $0.type == type } }

/// Fast / Quality for a character's photos (Chroma); Fastest / Fast / Quality for their videos (MiniMax H3).
@Suite struct CharacterModeTests {
    @Test func oldCharacterJSONKeepsToday() throws {
        let json = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","name":"Ava"}"#
        let c = try JSONDecoder().decode(Character.self, from: Data(json.utf8))
        #expect(c.fastPhotos == false)
        #expect(c.fastVideos == true)
        #expect(c.videoSpeed == .fastest)  // Fastest is the default, for characters saved before it too
        let quality = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","name":"Ava","fastVideos":false}"#
        #expect(try JSONDecoder().decode(Character.self, from: Data(quality.utf8)).videoSpeed == .quality)
    }

    @Test func modesRoundTrip() throws {
        var c = hero()
        #expect(c.fastPhotos == false && c.videoSpeed == .fastest)
        c.fastPhotos = true
        for speed in ClipSpeed.allCases {
            c.videoSpeed = speed
            #expect(c.fastVideos == speed.fast && c.fastestVideos == (speed == .fastest))
            let back = try JSONDecoder().decode(Character.self, from: JSONEncoder().encode(c))
            #expect(back.fastPhotos == true)
            #expect(back.videoSpeed == speed)
            #expect(back == c)
        }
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

    @Test func videoTemplateIsH3WithTheMode() {
        let base = MovieH3.videoTemplate(name: "character-video")
        for speed in ClipSpeed.allCases {
            let t = CharacterMedia.videoTemplate(speed: speed)
            #expect(t.graph.nodes.map(\.type) == base.graph.nodes.map(\.type))
            #expect(node(t, "RemoteH3Video")?.inputs["fast"] == .value(.bool(speed.fast)))
            #expect(node(t, "RemoteH3Video")?.inputs["fastest"] == .value(.bool(speed == .fastest)))
            #expect(node(t, "RemoteWanImageToVideo") == nil)
            for (new, old) in zip(t.graph.nodes, base.graph.nodes) where new.type != "RemoteH3Video" {
                #expect(new.inputs == old.inputs)
            }
        }
    }

    @Test func jobsCarryTheModes() {
        var c = hero()
        c.artModel.family = .chroma
        // Today's behaviour: Quality photos, Fastest videos.
        let video = CharacterMedia.jobs(.video, character: c, text: "", hasVoiceSample: true)
        #expect(video.map(\.task) == ["chroma", "h3-video"])
        #expect(video.map(\.fast) == [false, true])
        #expect(video[1].timing == "h3-video:fastest")
        let motion = CharacterMedia.jobs(.motion, character: c, text: "", hasVoiceSample: true)
        #expect(motion[1].task == "h3-references" && motion[1].timing == "h3-references:fastest")
        c.videoSpeed = .fast
        #expect(CharacterMedia.clipJob(c).timing == "h3-video")  // Fast is H3's plain name
        c.fastPhotos = true
        c.videoSpeed = .quality
        let both = CharacterMedia.jobs(.video, character: c, text: "", hasVoiceSample: true)
        #expect(both.map(\.fast) == [true, false])
        #expect(both[0].timing == GPUTimings.timingTask("chroma", fast: true))
        #expect(both[1].timing == GPUTimings.timingTask("h3-video", fast: false))
        // Models with one mode, and a Chroma fine-tune, are not "fast" photos.
        c.artModel.variant = "some-finetune"
        #expect(CharacterMedia.photoJob(c).fast == false)
        c.artModel = ArtModel(family: .sdxl)
        #expect(CharacterMedia.photoJob(c).fast == true)
        #expect(CharacterMedia.photoJob(c).timing == "sdxl")
    }

    @Test func qualityVideoAsksForADifferentTiming() {
        let c = hero()
        let fast = CharacterMedia.clipJob(c, speed: .fastest)
        let quality = CharacterMedia.clipJob(c, speed: .quality)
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
