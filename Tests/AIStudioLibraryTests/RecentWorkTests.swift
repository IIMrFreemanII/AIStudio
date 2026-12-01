import Foundation
import Testing
@testable import AIStudioLibrary

@Suite struct RecentWorkTests {
    let root = URL(fileURLWithPath: "/tmp/recent")
    func date(_ s: Double) -> Date { Date(timeIntervalSince1970: s) }
    func out(_ name: String, _ folder: String?, _ t: Double, image: Bool = true) -> RecentWork.Output {
        RecentWork.Output(url: root.appendingPathComponent(name), date: date(t), folder: folder, isImage: image)
    }

    @Test func mergesSavedFilesAndOutputFoldersNewestFirst() {
        let saved = [WorkflowEntry(url: root.appendingPathComponent("Fox.json"), modified: date(100)),
                     WorkflowEntry(url: root.appendingPathComponent("Old.json"), modified: date(10))]
        let outputs = [out("fox-1.png", "Fox", 300), out("fox-2.mp4", "Fox", 400, image: false),
                       out("sdxl-1.png", "SDXL · Cloud GPU", 200), out("loose.png", nil, 999)]
        let list = RecentWork.workflows(saved: saved, outputs: outputs)
        #expect(list.map(\.name) == ["Fox", "SDXL · Cloud GPU", "Old"])
        // The saved file keeps opening the workflow; its outputs lend the date and the newest picture (not the video).
        #expect(list[0].file?.lastPathComponent == "Fox.json")
        #expect(list[0].date == date(400))
        #expect(list[0].picture?.lastPathComponent == "fox-1.png")
        #expect(list[0].output?.lastPathComponent == "fox-2.mp4")
        // Only outputs: it opens from the newest output.
        #expect(list[1].file == nil && list[1].output?.lastPathComponent == "sdxl-1.png")
        #expect(list[2].picture == nil && list[2].output == nil)
    }

    @Test func keepsTheLimit() {
        let outputs = (0..<9).map { out("\($0).png", "W\($0)", Double($0)) }
        let list = RecentWork.workflows(saved: [], outputs: outputs, limit: 4)
        #expect(list.map(\.name) == ["W8", "W7", "W6", "W5"])
    }

    @Test func generationsAreNewestFirstOncePerFileAndSkipMissingFiles() {
        typealias G = RecentWork.Generation
        let chat = UUID(), movie = UUID()
        let items = [G(url: root.appendingPathComponent("a.png"), date: date(10), isVideo: false, title: "A", source: .workflow("W")),
                     G(url: root.appendingPathComponent("b.mp4"), date: date(30), isVideo: true, title: "B", source: .movie(movie)),
                     G(url: root.appendingPathComponent("gone.png"), date: date(40), isVideo: false, title: "Gone", source: .chat(chat)),
                     G(url: root.appendingPathComponent("c.jpg"), date: date(20), isVideo: false, title: "C", source: .chat(chat)),
                     G(url: root.appendingPathComponent("./c.jpg"), date: date(5), isVideo: false, title: "C again", source: .chat(chat))]
        let exists: (URL) -> Bool = { $0.lastPathComponent != "gone.png" }
        #expect(RecentWork.generations(items, exists: exists).map(\.title) == ["B", "C", "A"])
        #expect(RecentWork.generations(items, limit: 2, exists: exists).map(\.title) == ["B", "C"])
    }

    @Test func modelGenerationsAreRecognisedAndKept() {
        typealias G = RecentWork.Generation
        func g(_ name: String, _ t: Double, _ source: G.Source) -> G {
            G(url: root.appendingPathComponent(name), date: date(t), isVideo: false, title: name, source: source)
        }
        let object = UUID()
        #expect(g("a.glb", 1, .workflow(nil)).isModel3D)
        #expect(g("b.USDZ", 1, .workflow(nil)).isModel3D)
        #expect(!g("c.png", 1, .workflow(nil)).isModel3D)
        let kept = RecentWork.generations([g("v1.glb", 10, .object3d(object)), g("c.png", 20, .workflow(nil))], exists: { _ in true })
        #expect(kept.map(\.title) == ["c.png", "v1.glb"])
        #expect(kept.last?.source == .object3d(object))
    }

    @Test func newestPictureLooksTwoLevelsDownInOrder() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("recent-\(UUID().uuidString)")
        let keyframes = base.appendingPathComponent("keyframes"), shots = base.appendingPathComponent("shots/s1")
        let empty = base.appendingPathComponent("empty")
        for d in [keyframes, shots, empty] { try fm.createDirectory(at: d, withIntermediateDirectories: true) }
        defer { try? fm.removeItem(at: base) }
        func write(_ url: URL, _ t: Double) throws {
            try Data([0]).write(to: url)
            try fm.setAttributes([.modificationDate: date(t)], ofItemAtPath: url.path)
        }
        try write(keyframes.appendingPathComponent("a.png"), 10)
        try write(keyframes.appendingPathComponent("b.jpg"), 20)
        try write(keyframes.appendingPathComponent("notes.txt"), 30)
        try write(shots.appendingPathComponent("c.png"), 40)
        #expect(RecentWork.newestPicture(in: [empty, keyframes])?.lastPathComponent == "b.jpg")
        #expect(RecentWork.newestPicture(in: [base])?.lastPathComponent == "c.png")
        #expect(RecentWork.newestPicture(in: [empty]) == nil)
    }
}
