import Foundation
import Testing
@testable import AIStudioLibrary

@Suite struct GenerationSearchTests {
    func date(_ s: Double) -> Date { Date(timeIntervalSince1970: s) }
    func match(_ file: String, _ t: Double, title: String = "Output", prompt: String? = nil, video: Bool = false) -> GenerationMatch {
        GenerationMatch(generation: RecentWork.Generation(url: URL(fileURLWithPath: "/tmp/g/\(file)"), date: date(t), isVideo: video,
                                                         title: title, source: .workflow(nil)), prompt: prompt)
    }
    var items: [GenerationMatch] {
        [match("a.png", 100, title: "Fox", prompt: "a red fox in the snow"),
         match("b.mp4", 300, title: "Café scene", prompt: "rain on a window", video: true),
         match("c.glb", 200, title: "Fox · v1"),
         match("sunset-beach.png", 50, prompt: nil)]
    }

    @Test func emptyQueryMatchesAllNewestFirst() {
        let r = GenerationSearch.filter(items, query: nil, kind: nil, since: nil, limit: 10)
        #expect(r.map(\.generation.url.lastPathComponent) == ["b.mp4", "c.glb", "a.png", "sunset-beach.png"])
        #expect(GenerationSearch.filter(items, query: "  ", kind: nil, since: nil, limit: 10).count == 4)
    }

    @Test func everyQueryWordIsRequiredCaseAndDiacriticsInsensitive() {
        #expect(GenerationSearch.filter(items, query: "FOX snow", kind: nil, since: nil, limit: 10).count == 1)
        #expect(GenerationSearch.filter(items, query: "fox rain", kind: nil, since: nil, limit: 10).isEmpty)
        #expect(GenerationSearch.filter(items, query: "cafe", kind: nil, since: nil, limit: 10).map(\.generation.title) == ["Café scene"])
    }

    @Test func matchesTitlePromptAndFileName() {
        #expect(GenerationSearch.filter(items, query: "window", kind: nil, since: nil, limit: 10).count == 1)   // prompt
        #expect(GenerationSearch.filter(items, query: "v1", kind: nil, since: nil, limit: 10).count == 1)       // title
        #expect(GenerationSearch.filter(items, query: "sunset", kind: nil, since: nil, limit: 10).count == 1)   // file name
    }

    @Test func kindSinceAndLimit() {
        #expect(GenerationSearch.filter(items, query: nil, kind: .video, since: nil, limit: 10).count == 1)
        #expect(GenerationSearch.filter(items, query: nil, kind: .model3d, since: nil, limit: 10).map(\.generation.url.lastPathComponent) == ["c.glb"])
        #expect(GenerationSearch.filter(items, query: nil, kind: .image, since: nil, limit: 10).count == 2)
        #expect(GenerationSearch.filter(items, query: nil, kind: nil, since: date(150), limit: 10).count == 2)
        #expect(GenerationSearch.filter(items, query: nil, kind: nil, since: date(200), limit: 10).count == 2)
        #expect(GenerationSearch.filter(items, query: nil, kind: nil, since: nil, limit: 2).map(\.generation.url.lastPathComponent) == ["b.mp4", "c.glb"])
    }

    // The shape of an embedded graph: nodes with `inputs`, literals as plain values, links as {node, output}.
    let graph = """
    {"version":1,"nodes":[
     {"id":"enc","type":"TextEncode","inputs":{"prompt":"a red fox","clip":{"node":"load","output":"clip"}}},
     {"id":"neg","type":"TextEncode","inputs":{"prompt":"blurry"}},
     {"id":"s","type":"Sampler","inputs":{"steps":20,"seed":5}},
     {"id":"tts","type":"TextToSpeech","inputs":{"text":"hello"}}]}
    """

    @Test func promptFromGraphJSON() {
        #expect(GenerationSearch.prompt(fromGraphJSON: graph) == "a red fox | blurry")
        let one = #"{"version":1,"nodes":[{"id":"e","type":"RemoteSDXL","inputs":{"prompt":"a cat","steps":8}}]}"#
        #expect(GenerationSearch.prompt(fromGraphJSON: one) == "a cat")
    }

    @Test func promptFieldsPickByNodeType() {
        #expect(GenerationSearch.prompt(fromGraphJSON: graph, fields: ["TextToSpeech": "text"]) == "hello")
    }

    @Test func noPromptOrBadJSON() {
        #expect(GenerationSearch.prompt(fromGraphJSON: #"{"version":1,"nodes":[{"id":"s","type":"Sampler","inputs":{"steps":20}}]}"#) == nil)
        #expect(GenerationSearch.prompt(fromGraphJSON: #"{"version":1,"nodes":[{"id":"e","type":"TextEncode","inputs":{"prompt":"  "}}]}"#) == nil)
        #expect(GenerationSearch.prompt(fromGraphJSON: "not json") == nil)
        #expect(GenerationSearch.prompt(fromGraphJSON: "") == nil)
    }
}
