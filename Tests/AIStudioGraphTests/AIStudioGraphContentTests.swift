import AppGraph
@testable import AIStudioGraph
import Foundation
import XCTest

/// AIStudio's app graph from snapshots of its models: what the Agent app's `graph_*` tools and the `appgraph.*`
/// commands read.
@MainActor
final class AIStudioGraphContentTests: XCTestCase {
    typealias C = AIStudioGraphContent

    /// A provider over fixed snapshots, as the app's read the models.
    private final class Fixed: AppGraphProvider {
        let key = "fixed"
        var workflows: [C.Workflow] = []
        var results: [C.Result] = []
        var chats: [C.Chat] = []
        var characters: [C.Character] = []
        var movies: [C.Movie] = []
        var objects: [C.Object3D] = []
        func stamp() async -> AppGraphStamp? { AppGraphStamp(workflows, results, chats, characters, movies, objects) }
        func contribute(into builder: inout AppGraphBuilder) async {
            C.workflows(workflows, results: results, into: &builder)
            C.chats(chats, into: &builder)
            C.studios(characters: characters, movies: movies, objects: objects, into: &builder)
        }
    }

    private let tab = UUID(uuidString: "00000000-0000-0000-0000-0000000000A1")!
    private let mira = UUID(uuidString: "00000000-0000-0000-0000-0000000000C1")!
    private let chat = UUID(uuidString: "00000000-0000-0000-0000-0000000000D1")!
    private let movie = UUID(uuidString: "00000000-0000-0000-0000-0000000000E1")!
    private let lamp = UUID(uuidString: "00000000-0000-0000-0000-0000000000F1")!

    private func fixture() -> Fixed {
        let f = Fixed()
        f.workflows = [C.Workflow(
            id: tab, name: "Portrait", file: "Portrait.json", active: true, edited: true,
            nodes: [.init(id: "1", type: "CheckpointLoader"), .init(id: "2", type: "TextEncode", title: "Prompt"),
                    .init(id: "3", type: "Sampler", status: "running 4/20"), .init(id: "4", type: "SaveImage")],
            links: [.init(from: "1", output: "model", to: "3", input: "model"), .init(from: "2", output: "cond", to: "3", input: "positive"),
                    .init(from: "3", output: "image", to: "4", input: "image")],
            outputs: [.init(node: "4", kind: "image", file: "portrait-001.png")])]
        f.results = [C.Result(file: "Portrait/portrait-000.png", kind: "image", prompt: "a lighthouse at dusk", favorite: true,
                              workflow: "Portrait")]
        f.chats = [C.Chat(id: chat, title: "Talk with Mira", type: "character", turns: 3, active: false, characters: [mira])]
        f.characters = [C.Character(id: mira, name: "Mira", age: 31, gender: "woman", portraits: 2)]
        f.movies = [C.Movie(id: movie, title: "The Lighthouse", stage: "script", approved: ["idea", "story"], characters: ["Mira"],
                            scenes: [.init(id: "s1", heading: "EXT. CLIFF - NIGHT", shots: 3)])]
        f.objects = [C.Object3D(id: lamp, name: "Desk Lamp", versions: 2, current: 2, chat: chat)]
        return f
    }

    func testEveryDocumentIsANodeWithItsLinks() async {
        let graph = await AppGraphSession(providers: [fixture()]).current()
        let workflow = C.workflowID(tab)
        XCTAssertEqual(graph.node(workflow)?.label, "Portrait")
        XCTAssertEqual(graph.node(workflow)?.attribute("edited"), "yes")
        XCTAssertEqual(graph.node(C.nodeID(tab, "2"))?.label, "Prompt", "a node's title wins over its type")
        XCTAssertEqual(graph.node(C.nodeID(tab, "3"))?.attribute("status"), "running 4/20")
        XCTAssertEqual(graph.node(C.resultID("Portrait/portrait-000.png"))?.label, "a lighthouse at dusk")
        XCTAssertEqual(graph.node(C.characterID(mira))?.label, "Mira")
        XCTAssertEqual(graph.node(C.sceneID(movie, "s1"))?.attribute("shots"), "3")
        XCTAssertEqual(graph.node(C.objectID(lamp))?.attribute("versions"), "2")
        func linked(_ a: String, _ b: String, _ relation: String) -> Bool {
            guard let i = graph.index(of: a), let j = graph.index(of: b) else { return false }
            return graph.links(i).contains { $0.other == j && $0.edge.relation == relation && $0.outgoing }
        }
        XCTAssertTrue(linked("mg://workflows", workflow, "contains"))
        XCTAssertTrue(linked(C.nodeID(tab, "1"), C.nodeID(tab, "3"), "feeds"))
        XCTAssertTrue(linked(C.nodeID(tab, "3"), C.nodeID(tab, "4"), "feeds"))
        XCTAssertTrue(linked(C.nodeID(tab, "4"), "\(workflow)/output/0", "produced"))
        XCTAssertTrue(linked(workflow, C.resultID("Portrait/portrait-000.png"), "made"), "a result links to the open workflow it came from")
        XCTAssertTrue(linked(C.chatID(chat), C.characterID(mira), "talks_as"))
        XCTAssertTrue(linked(C.objectID(lamp), C.chatID(chat), "has_chat"))
        XCTAssertTrue(linked(C.movieID(movie), C.sceneID(movie, "s1"), "contains"))
        XCTAssertEqual(graph.summaryLines.count, 3)
        XCTAssertTrue(graph.summaryLines[0].hasPrefix("workflows: 1 open (1 edited), 4 nodes; results: 1"), graph.summaryLines[0])
    }

    func testQueriesFindDocumentsByWordsAndExplainPathAndReport() async {
        let session = AppGraphSession(providers: [fixture()])
        let sampler = await session.query("Sampler")
        XCTAssertTrue(sampler.text.contains(C.nodeID(tab, "3")), sampler.text)
        let mira = await session.query("Mira", kinds: ["character"])
        XCTAssertTrue(mira.text.contains(C.characterID(self.mira)), mira.text)
        let explained = await session.explain(C.movieID(movie))
        XCTAssertTrue(explained.text.contains("EXT. CLIFF - NIGHT"), explained.text)
        let path = await session.path(from: C.objectID(lamp), to: C.characterID(self.mira))
        XCTAssertTrue(path.text.contains(C.chatID(chat)), "the lamp's chat talks as Mira: \(path.text)")
        let report = await session.report(since: nil)
        XCTAssertTrue(report.contains("studios: 1 characters, 1 movies open, 1 3D objects open"), report)
    }

    func testAnUnchangedModelIsNotReadAgainAndAChangeIsSeen() async {
        let fixed = fixture()
        let session = AppGraphSession(providers: [fixed])
        let first = await session.current()
        _ = await session.current()
        XCTAssertEqual(session.contributions["fixed"], 1, "the same stamp reuses the fragment")
        fixed.workflows[0].nodes.append(.init(id: "5", type: "Upscale"))
        let second = await session.current()
        XCTAssertEqual(session.contributions["fixed"], 2)
        XCTAssertGreaterThan(second.version, first.version)
        XCTAssertNotNil(second.node(C.nodeID(tab, "5")))
    }

    func testTheHistoryIsCutAtItsLimitAndCountsTheRest() async {
        var b = AppGraphBuilder()
        let results = (0..<(C.resultLimit + 50)).map { C.Result(file: "r\($0).png", kind: "image") }
        C.workflows([], results: Array(results.prefix(C.resultLimit)), total: results.count, into: &b)
        let graph = AppGraphBuilder.merge([b], version: 1)
        XCTAssertEqual(graph.nodes.filter { $0.kind == "result" }.count, C.resultLimit)
        XCTAssertEqual(graph.node("mg://results")?.attribute("count"), "\(C.resultLimit + 50)")
    }
}
