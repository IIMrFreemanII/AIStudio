import Foundation
import Testing
@testable import AIStudioLibrary

@Suite struct Object3DTests {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("object3d-\(UUID().uuidString)")
    var store: Object3DStore { Object3DStore(root: root) }

    func date(_ s: Double) -> Date { Date(timeIntervalSince1970: s) }

    func write(_ name: String, _ text: String = "x") throws -> URL {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let u = root.appendingPathComponent("src-\(UUID().uuidString)-\(name)")
        try Data(text.utf8).write(to: u)
        return u
    }

    func version(_ n: Int, parent: Int? = nil) -> Object3DVersion {
        Object3DVersion(number: n, glb: "v\(n)/model.glb", usdz: "v\(n)/model.usdz", parent: parent, origin: .generated)
    }

    @Test func saveLoadRoundTrip() throws {
        let ref = Object3DPicture(file: "references/a.png", added: date(5.5), source: "a.png")
        let con = Object3DPicture(file: "concepts/b.jpg", added: Date(), source: "a red chair")
        var p = Object3DProject(name: "Chair", brief: "A chair", created: Date(), references: [ref], concepts: [con],
                                chosenConcept: con.id, costSpent: 1.25, chatID: UUID())
        var v = version(1)
        v.faces = 100; v.vertices = 60; v.textured = true; v.size = [1, 2, 3]; v.costUSD = 0.3
        v.pins = [Object3DPin(position: [0.1, 0.2, 0.3], note: "melted", created: Date())]
        p.append(v)
        p.modified = Date()
        try store.save(p)
        #expect(try store.load(p.id) == p)
    }

    @Test func lenientDecodingUsesDefaults() throws {
        let id = UUID()
        try FileManager.default.createDirectory(at: store.folder(id), withIntermediateDirectories: true)
        try Data(#"{"id": "\#(id.uuidString)"}"#.utf8).write(to: store.file(id))
        let p = try store.load(id)
        #expect(p.id == id && p.name == "Untitled Object" && p.brief == "")
        #expect(p.references.isEmpty && p.concepts.isEmpty && p.versions.isEmpty)
        #expect(p.costSpent == 0 && p.current == nil && p.chosenConcept == nil && p.chatID == nil)
    }

    @Test func versionsAppendLinearly() {
        var p = Object3DProject()
        #expect(p.nextVersionNumber == 1 && p.currentVersion == nil)
        p.append(version(1))
        p.append(version(2, parent: 1))
        #expect(p.nextVersionNumber == 3 && p.current == 2)
        p.append(version(3, parent: 1))
        #expect(p.versions.map(\.number) == [1, 2, 3])
        #expect(p.current == 3 && p.currentVersion?.parent == 1)
        p.current = 1
        #expect(p.currentVersion?.number == 1)
        p.current = nil
        #expect(p.currentVersion?.number == 3)
    }

    @Test func removePictureClearsChosenConcept() {
        let ref = Object3DPicture(file: "references/a.png")
        let con = Object3DPicture(file: "concepts/b.png")
        var p = Object3DProject(references: [ref], concepts: [con], chosenConcept: con.id)
        #expect(p.concept == con)
        #expect(p.removePicture(ref.id) == ref)
        #expect(p.chosenConcept == con.id)
        #expect(p.removePicture(con.id) == con)
        #expect(p.chosenConcept == nil && p.concept == nil && p.concepts.isEmpty)
        #expect(p.removePicture(UUID()) == nil)
    }

    @Test func pinsAreSetPerVersion() {
        var p = Object3DProject()
        p.append(version(1))
        let pin = Object3DPin(position: [1, 2, 3], note: "here")
        p.setPins([pin], of: 1)
        p.setPins([pin], of: 9)
        #expect(p.pins(of: 1) == [pin])
        #expect(p.pins(of: 9).isEmpty)
        #expect(p.versions.count == 1)
    }

    @Test func addPictureCopiesWithNewNameAndLowercasedExtension() throws {
        let id = UUID()
        let src = try write("Photo.JPG")
        let pic = try store.addPicture(src, to: .concepts, of: id)
        #expect(pic.file == "concepts/\(pic.id.uuidString).jpg")
        #expect(pic.source == src.lastPathComponent)
        #expect(FileManager.default.fileExists(atPath: store.url(id, relative: pic.file).path))
        let bare = root.appendingPathComponent("noext-\(UUID().uuidString)")
        try Data("x".utf8).write(to: bare)
        let ref = try store.addPicture(bare, to: .references, of: id, note: "dropped")
        #expect(ref.file == "references/\(ref.id.uuidString).png" && ref.source == "dropped")
        store.removeFile(ref.file, of: id)
        store.removeFile(ref.file, of: id)
        #expect(!FileManager.default.fileExists(atPath: store.url(id, relative: ref.file).path))
    }

    @Test func storeModelCopiesIntoVersionFolder() throws {
        let id = UUID()
        let glb = try write("a.glb", "one"), usdz = try write("a.usdz")
        let r = try store.storeModel(glb: glb, usdz: usdz, of: id, version: 3)
        #expect(r.glb == "v3/model.glb" && r.usdz == "v3/model.usdz")
        #expect(FileManager.default.fileExists(atPath: store.versionFolder(id, 3).appendingPathComponent("model.usdz").path))
        let glb2 = try write("b.glb", "two")
        let r2 = try store.storeModel(glb: glb2, usdz: nil, of: id, version: 3)
        #expect(r2.usdz == nil)
        #expect(try String(contentsOf: store.url(id, relative: r2.glb), encoding: .utf8) == "two")
    }

    @Test func listIsNewestFirstWithExistingFilesOnly() throws {
        var a = Object3DProject(name: "A", created: date(10), modified: date(10))
        var b = Object3DProject(name: "B", created: date(10), modified: date(20))
        let pic = try store.addPicture(try write("r.png"), to: .references, of: a.id)
        a.references = [pic]
        let m = try store.storeModel(glb: try write("m.glb"), usdz: try write("m.usdz"), of: a.id, version: 1)
        a.append(Object3DVersion(number: 1, glb: m.glb, usdz: m.usdz, origin: .imported))
        b.append(version(1))  // files never stored
        try store.save(a)
        try store.save(b)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("junk"), withIntermediateDirectories: true)
        let list = store.list()
        #expect(list.map(\.name) == ["B", "A"])
        #expect(list[0].model == nil && list[0].picture == nil && list[0].versions == 1)
        #expect(list[1].model == store.url(a.id, relative: "v1/model.usdz"))
        #expect(list[1].picture == store.url(a.id, relative: pic.file))
    }

    @Test func deleteRemovesTheFolder() throws {
        let p = Object3DProject()
        try store.save(p)
        try store.delete(p.id, useTrash: false)
        #expect(!FileManager.default.fileExists(atPath: store.folder(p.id).path))
        try store.delete(p.id, useTrash: false)
        #expect(store.list().isEmpty)
    }

    // MARK: Views

    func sampleView(_ side: Object3DViewSide, _ file: String = "views/a.png", method: Object3DViewMethod = .qwen,
                    from: UUID? = nil) -> Object3DView {
        Object3DView(side: side, file: file, method: method, made: Date(timeIntervalSince1970: 7.25), from: from)
    }

    @Test func viewsRoundTripThroughJSON() throws {
        var p = Object3DProject(name: "Chair", multiView: true)
        p.setView(sampleView(.back))
        p.setView(sampleView(.front, "concepts/c.png", method: .concept, from: UUID()))
        var v = version(1)
        v.pictureViews = ["front", "back"]
        p.append(v)
        try store.save(p)
        let loaded = try store.load(p.id)
        #expect(loaded == p)
        #expect(loaded.views.map(\.side) == [.front, .back] && loaded.multiView)
        #expect(loaded.versions[0].pictureViews == ["front", "back"])
    }

    @Test func oldJSONWithoutViewsDecodesWithDefaults() throws {
        let id = UUID()
        try FileManager.default.createDirectory(at: store.folder(id), withIntermediateDirectories: true)
        let json = #"{"id": "\#(id.uuidString)", "versions": [{"number": 1, "glb": "v1/model.glb"}]}"#
        try Data(json.utf8).write(to: store.file(id))
        let p = try store.load(id)
        #expect(p.views.isEmpty && p.multiView == false && p.usesViews == false)
        #expect(p.versions[0].pictureViews == nil)
    }

    @Test func setViewReplacesAndKeepsSideOrder() {
        var p = Object3DProject()
        #expect(p.setView(sampleView(.right)) == nil)
        p.setView(sampleView(.front))
        p.setView(sampleView(.back, "views/b.png"))
        #expect(p.views.map(\.side) == [.front, .back, .right])
        let old = p.setView(sampleView(.back, "views/new.png", method: .own))
        #expect(old?.file == "views/b.png")
        #expect(p.views.count == 3 && p.view(.back)?.file == "views/new.png" && p.view(.back)?.method == .own)
        #expect(p.view(.left) == nil)
    }

    @Test func removeViewAndSideViews() {
        var p = Object3DProject(multiView: true)
        #expect(p.usesViews == false)
        p.setView(sampleView(.front))
        #expect(p.sideViews.isEmpty && p.usesViews == false)
        p.setView(sampleView(.left)); p.setView(sampleView(.right))
        #expect(p.sideViews.map(\.side) == [.left, .right] && p.usesViews)
        p.multiView = false
        #expect(p.usesViews == false)
        #expect(p.removeView(.left)?.side == .left)
        #expect(p.removeView(.left) == nil)
        #expect(p.views.map(\.side) == [.front, .right])
    }

    @Test func removingAConceptRemovesItsFrontViewOnly() {
        let con = Object3DPicture(file: "concepts/c.png")
        let other = Object3DPicture(file: "concepts/d.png")
        var p = Object3DProject(concepts: [con, other])
        p.setView(sampleView(.front, con.file, method: .concept, from: con.id))
        p.setView(sampleView(.back, "views/b.png", from: con.id))
        p.removePicture(other.id)
        #expect(p.views.count == 2)
        p.removePicture(con.id)
        #expect(p.views.map(\.side) == [.back])
    }

    @Test func addPictureToViewsWritesIntoViewsFolder() throws {
        let id = UUID()
        let pic = try store.addPicture(try write("v.png"), to: .views, of: id)
        #expect(pic.file.hasPrefix("views/") && pic.file.hasSuffix(".png"))
        #expect(FileManager.default.fileExists(atPath: store.url(id, relative: pic.file).path))
    }
}
