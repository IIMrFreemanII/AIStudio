import Foundation
import GraphRuntime
@testable import MovieCore
import Testing

// MARK: MiniMax H3's clip mode: Fast (Turbo, 8 steps) or Quality (49 steps)

private func decoder() -> JSONDecoder {
    let d = JSONDecoder()
    d.dateDecodingStrategy = .iso8601
    return d
}

@Test func clipModeSetsBothH3NodeTypesAndOnlyThose() throws {
    #expect(MovieH3.nodeTypes == ["RemoteH3Video", "RemoteH3References"])
    for template in [MovieH3.videoTemplate(), MovieH3.referencesTemplate()] {
        let quality = MovieH3.clipMode(false, template)
        for node in quality.graph.nodes {
            if MovieH3.nodeTypes.contains(node.type) {
                #expect(node.inputs["fast"] == .value(.bool(false)))
            } else {
                #expect(node.inputs["fast"] == nil, "\(node.type) has no clip mode")
            }
        }
        #expect(quality.slots == template.slots && quality.name == template.name)
        #expect(MovieH3.clipMode(true, quality).graph.nodes.filter { MovieH3.nodeTypes.contains($0.type) }
            .allSatisfy { $0.inputs["fast"] == .value(.bool(true)) })
    }
}

@Test func clipModeDecidesForAnEditedCopyToo() throws {
    var saved = MovieH3.videoTemplate()
    let i = try #require(saved.graph.nodes.firstIndex { $0.type == "RemoteH3Video" })
    saved.graph.nodes[i].inputs["fast"] = .value(.bool(true))
    saved.graph.nodes[i].inputs["steps"] = .value(.int(12))
    let quality = MovieH3.clipMode(false, saved)
    #expect(quality.graph.nodes[i].inputs["fast"] == .value(.bool(false)))
    #expect(quality.graph.nodes[i].inputs["steps"] == .value(.int(12)), "the user's other settings stay")
    // A copy without a `fast` input gets one.
    saved.graph.nodes[i].inputs["fast"] = nil
    #expect(MovieH3.clipMode(false, saved).graph.nodes[i].inputs["fast"] == .value(.bool(false)))
}

@Test func fastClipsAndTakeFastDecodeForOldMovies() throws {
    let old = """
    {"version":1,"id":"\(UUID().uuidString)","title":"Old","idea":"x","style":"cinematic","aspect":"wide",
     "targetSeconds":60,"logline":"","characters":[],"scenes":[],"shots":[],"approved":[],"costSpent":0,
     "created":"2026-11-01T00:00:00Z","modified":"2026-11-01T00:00:00Z"}
    """
    #expect(try decoder().decode(MovieProject.self, from: Data(old.utf8)).fastClips == true)
    #expect(MovieProject().fastClips == true)
    var m = MovieProject(title: "Final")
    m.fastClips = false
    let e = JSONEncoder()
    e.dateEncodingStrategy = .iso8601
    #expect(try decoder().decode(MovieProject.self, from: e.encode(m)).fastClips == false)

    let take = #"{"id":"\#(UUID().uuidString)","file":"shots/a.mp4","date":"2026-11-01T00:00:00Z"}"#
    #expect(try decoder().decode(Take.self, from: Data(take.utf8)).fast == nil)
    for fast in [true, false] {
        let t = Take(file: "shots/b.mp4", seed: 7, engine: VideoEngine.minimaxH3.rawValue, fast: fast)
        #expect(try decoder().decode(Take.self, from: e.encode(t)).fast == fast)
    }
    #expect(Take(file: "x.mp4").fast == nil)
}

@Test func qualityClipsAreTimedApart() {
    #expect(GPUTimings.timingTask("h3-video", fast: false) == "h3-video:quality")
    #expect(GPUTimings.timingTask("h3-references", fast: false) == "h3-references:quality")
    #expect(GPUTimings.timingTask("h3-video", fast: true) == "h3-video")
    #expect(GPUTimings.timingTask("h3-references", fast: true) == "h3-references")
    // The Qwen and other tasks keep their rules.
    #expect(GPUTimings.timingTask("qwen-image", fast: true) == "qwen-image:fast")
    #expect(GPUTimings.timingTask("qwen-image", fast: false) == "qwen-image")
    #expect(GPUTimings.timingTask("wan22-i2v", fast: false) == "wan22-i2v:quality")
    #expect(GPUTimings.timingTask("wan22-i2v", fast: true) == "wan22-i2v")
    #expect(GPUTimings.serverTask("h3-video:quality") == "h3-video")
    #expect(GPUTimings.defaults["h3-video:quality"] != nil && GPUTimings.defaults["h3-references:quality"] != nil)

    var t = GPUTimings()
    #expect(t.seconds(task: "h3-video:quality", megapixels: 128) > 4 * t.seconds(task: "h3-video", megapixels: 128))
    #expect(t.loadSeconds(task: "h3-video:quality") == 35)
    let now = Date()
    t.record(task: "h3-video", megapixels: 128, gpuSeconds: 40, loadSeconds: 30, at: now)
    t.record(task: "h3-video:quality", megapixels: 128, gpuSeconds: 250, loadSeconds: 0, at: now)
    #expect(t.seconds(task: "h3-video", megapixels: 128) == 40, "a Quality job doesn't pull Fast's time up")
    #expect(t.seconds(task: "h3-video:quality", megapixels: 128) == 250)
    #expect(t.loads.keys.sorted() == ["h3-video"] && t.lastJob.keys.sorted() == ["h3-video"], "one worker for both")
}

@Test func theFilmEstimateFollowsTheClipMode() {
    let timings = GPUTimings()
    var m = MovieProject(targetSeconds: 60)
    m.videoEngine = .minimaxH3
    let fast = FilmEstimate(movie: m, timings: timings)
    m.fastClips = false
    let quality = FilmEstimate(movie: m, timings: timings)
    func usd(_ e: FilmEstimate, _ label: String) -> Double { e.parts.first { $0.label == label }?.usd ?? 0 }
    #expect(usd(fast, "Clips (MiniMax H3)") > 0)
    #expect(usd(quality, "Clips (MiniMax H3)") == 0, "the Quality line has its own label")
    #expect(usd(quality, "Clips (MiniMax H3, Quality)") > usd(fast, "Clips (MiniMax H3)"))
}

@Test func theH3DraftTakesItsModeFromTheCaller() throws {
    func fast(_ t: MovieTemplate?) throws -> JSONValue? {
        let node = try #require(t?.graph.nodes.first { $0.type == "RemoteH3Video" })
        guard case .value(let v)? = node.inputs["fast"] else { return nil }
        return v
    }
    #expect(try fast(PromptPreview.videoTemplate(.minimaxVideo, start: false, fast: false)) == .bool(false))
    #expect(try fast(PromptPreview.videoTemplate(.minimaxVideo, start: false)) == .bool(true))
    #expect(try fast(PromptPreview.videoTemplate(.minimaxVideo, start: true, loras: 1, fast: true)) == .bool(true))
    // Wan and LTX take the mode too.
    let wan = try #require(PromptPreview.videoTemplate(.wan, start: true, fast: false)?.graph.nodes.first { $0.id == "video" })
    #expect(wan.inputs["fast"] == .value(.bool(false)))
    let ltx = try #require(PromptPreview.videoTemplate(.ltx23, start: false, fast: false)?.graph.nodes.first { $0.id == "video" })
    #expect(ltx.inputs["fast"] == .value(.bool(false)))
    let wanFast = try #require(PromptPreview.videoTemplate(.wan, start: false)?.graph.nodes.first { $0.id == "video" })
    #expect(wanFast.inputs["fast"] == .value(.bool(true)))
    #expect(PromptPreview.fastVideoModels == [.minimaxVideo, .wan, .ltx23] && !PromptPreview.fastModels.contains(.minimaxVideo))
}

// MARK: both engines' clip modes

@Test func clipModeSetsWanAndH3NodesOnly() throws {
    let t2v = MovieTemplate(name: "t2v", graph: Graph(nodes: [
        GraphNode(id: "video", type: "RemoteWanTextToVideo", inputs: [:], position: GraphPoint(x: 0, y: 0)),
    ]), slots: [:])
    let templates = [MovieShots.template(), t2v, MovieH3.videoTemplate(), MovieH3.referencesTemplate(),
                     MovieShots.talkingTemplate(for: .wanS2V), MovieShots.talkingTemplate(for: .longcat),
                     MovieShots.talkingTemplate(for: .infiniteTalk)]
    var withMode = 0
    for template in templates {
        let quality = MovieClips.clipMode(false, template)
        for node in quality.graph.nodes {
            if MovieClips.nodeTypes.contains(node.type) {
                #expect(node.inputs["fast"] == .value(.bool(false)), "\(node.type)")
                withMode += 1
            } else {
                #expect(node.inputs["fast"] == template.graph[node.id]?.inputs["fast"], "\(node.type) is untouched")
            }
        }
    }
    #expect(withMode >= 5)
    for type in ["RemoteWanImageToVideo", "RemoteWanTextToVideo", "RemoteH3Video", "RemoteH3References"] {
        #expect(MovieClips.nodeTypes.contains(type))
    }
    for type in ["RemoteWanSpeechToVideo", "RemoteLongCatAvatar", "RemoteInfiniteTalk", "LoadImage"] {
        #expect(!MovieClips.nodeTypes.contains(type))
    }
    let wan = MovieClips.clipMode(false, MovieShots.template())
    #expect(wan.graph.nodes.first { $0.type == "RemoteWanImageToVideo" }?.inputs["fast"] == .value(.bool(false)))
    #expect(wan.graph.nodes.first { $0.type == "LoadImage" }?.inputs["fast"] == nil)
}

@Test func theTimingTableCoversEveryModeTask() {
    for task in ["qwen-image", "qwen-image-edit", "chroma"] {
        #expect(GPUTimings.timingTask(task, fast: true) == task + ":fast")
        #expect(GPUTimings.timingTask(task, fast: false) == task)
        #expect(!GPUTimings.assumedFast(task))
        #expect(GPUTimings.modeTimed.contains(task))
    }
    for task in ["h3-video", "h3-references", "wan22-i2v", "wan22-t2v", "ltx23-video", "sd35-large"] {
        #expect(GPUTimings.timingTask(task, fast: true) == task)
        #expect(GPUTimings.timingTask(task, fast: false) == task + ":quality")
        #expect(GPUTimings.assumedFast(task))
        #expect(GPUTimings.qualityTimed.contains(task))
    }
    #expect(GPUTimings.timingTask("sdxl", fast: true) == "sdxl" && GPUTimings.timingTask("sdxl", fast: false) == "sdxl")
    #expect(!GPUTimings.assumedFast("sdxl"))
    for task in ["wan22-i2v", "wan22-t2v", "ltx23-video", "sd35-large"] {
        let fast = GPUTimings.defaults[task], quality = GPUTimings.defaults[task + ":quality"]
        #expect(fast != nil && quality != nil)
        #expect((quality?.seconds ?? 0) > (fast?.seconds ?? 1), "\(task) Quality is slower")
    }
    #expect((GPUTimings.defaults["chroma:fast"]?.seconds ?? 99) < (GPUTimings.defaults["chroma"]?.seconds ?? 0))
}

@Test func aWanFilmEstimateFollowsTheClipMode() {
    let timings = GPUTimings()
    var m = MovieProject(targetSeconds: 60)
    m.videoEngine = .wan22
    let fast = FilmEstimate(movie: m, timings: timings)
    m.fastClips = false
    let quality = FilmEstimate(movie: m, timings: timings)
    func usd(_ e: FilmEstimate, _ label: String) -> Double { e.parts.first { $0.label == label }?.usd ?? 0 }
    #expect(usd(fast, "Clips (Wan 2.2)") > 0)
    #expect(usd(quality, "Clips (Wan 2.2, Quality)") > usd(fast, "Clips (Wan 2.2)"))
}

// MARK: Fastest (AnyFlow 2.0, 4 steps)

@Test func clipModeForASpeedSetsFastestOnBothH3Nodes() {
    for template in [MovieH3.videoTemplate(), MovieH3.referencesTemplate()] {
        let fastest = MovieH3.clipMode(ClipSpeed.fastest, template)
        #expect(fastest.graph.nodes.contains { MovieH3.nodeTypes.contains($0.type) })
        for node in fastest.graph.nodes where MovieH3.nodeTypes.contains(node.type) {
            #expect(node.inputs["fast"] == .value(.bool(true)) && node.inputs["fastest"] == .value(.bool(true)))
        }
        let fast = MovieClips.clipMode(ClipSpeed.fast, fastest)
        for node in fast.graph.nodes where MovieH3.nodeTypes.contains(node.type) {
            #expect(node.inputs["fast"] == .value(.bool(true)) && node.inputs["fastest"] == .value(.bool(false)))
        }
        let quality = MovieClips.clipMode(ClipSpeed.quality, fastest)
        for node in quality.graph.nodes where MovieH3.nodeTypes.contains(node.type) {
            #expect(node.inputs["fast"] == .value(.bool(false)) && node.inputs["fastest"] == .value(.bool(false)))
        }
        // The Bool overload never adds `fastest`.
        for bool in [true, false] {
            #expect(MovieClips.clipMode(bool, template).graph.nodes.allSatisfy { $0.inputs["fastest"] == nil })
        }
    }
}

@Test func clipSpeedRoundTripsThroughTheMovieAndOldFilesAreFast() throws {
    var m = MovieProject(title: "Speed")
    let e = JSONEncoder()
    e.dateEncodingStrategy = .iso8601
    for speed in ClipSpeed.allCases {
        m.clipSpeed = speed
        #expect(m.clipSpeed == speed && m.fastClips == speed.fast && m.fastestClips == (speed == .fastest))
        #expect(try decoder().decode(MovieProject.self, from: e.encode(m)).clipSpeed == speed)
    }
    let old = """
    {"version":1,"id":"\(UUID().uuidString)","title":"Old","idea":"x","style":"cinematic","aspect":"wide",
     "targetSeconds":60,"logline":"","characters":[],"scenes":[],"shots":[],"approved":[],"costSpent":0,
     "created":"2026-11-01T00:00:00Z","modified":"2026-11-01T00:00:00Z"}
    """
    #expect(try decoder().decode(MovieProject.self, from: Data(old.utf8)).clipSpeed == .fast)
    let take = #"{"id":"\#(UUID().uuidString)","file":"shots/a.mp4","date":"2026-11-01T00:00:00Z"}"#
    #expect(try decoder().decode(Take.self, from: Data(take.utf8)).fastest == nil)
    let t = Take(file: "shots/b.mp4", engine: VideoEngine.minimaxH3.rawValue, fast: true, fastest: true)
    #expect(try decoder().decode(Take.self, from: e.encode(t)).fastest == true)
}

@Test func fastestClipsAreTimedApartForH3Only() {
    #expect(GPUTimings.timingTask("h3-video", fast: true, fastest: true) == "h3-video:fastest")
    #expect(GPUTimings.timingTask("h3-video", fast: false, fastest: true) == "h3-video:quality")
    #expect(GPUTimings.timingTask("h3-references", fast: true, fastest: true) == "h3-references:fastest")
    #expect(GPUTimings.timingTask("h3-references", fast: false, fastest: true) == "h3-references:quality")
    #expect(GPUTimings.timingTask("wan22-i2v", fast: true, fastest: true) == "wan22-i2v")
    #expect(GPUTimings.defaults["h3-references:fastest"] != nil)
    #expect(GPUTimings.serverTask("h3-video:fastest") == "h3-video")
    #expect(GPUTimings.defaults["h3-video:fastest"] != nil)
}

@Test func theH3DraftCanBeFastest() throws {
    let node = try #require(PromptPreview.videoTemplate(.minimaxVideo, start: false, fast: true, fastest: true)?
        .graph.nodes.first { $0.type == "RemoteH3Video" })
    #expect(node.inputs["fastest"] == .value(.bool(true)))
    let plain = try #require(PromptPreview.videoTemplate(.minimaxVideo, start: false)?.graph.nodes.first { $0.type == "RemoteH3Video" })
    #expect(plain.inputs["fastest"] == nil)
}
