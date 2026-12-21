import Foundation
import Testing
@testable import CodeEditing

/// The code editor's buffer (phase 5.5): main's text and its revision, the editor's edits taken or refused by it, and
/// the disk: a save, a reload, a merge, a conflict, line endings, and the parse handed on.
@MainActor
@Suite struct FileBufferTests {
    private func file(_ text: String, _ name: String = "edit.swift") -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("filebuffer-\(UUID().uuidString.prefix(8))")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(name)
        try? text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func disk(_ url: URL) -> String { (try? String(contentsOf: url, encoding: .utf8)) ?? "" }

    private func loaded(_ url: URL) async -> FileBuffer {
        let buffer = FileBuffer(url: url, relPath: url.lastPathComponent, editable: true, watch: false)
        await buffer.load()
        return buffer
    }

    @Test func theEditorsTypingIsTakenOnItsRevisionAndSaved() async {
        let url = self.file("let a = 1\nlet b = 2\n")
        let buffer = await self.loaded(url)
        let inode = FileStamp.of(url)?.inode
        let revision = buffer.revision
        #expect(buffer.applyEditorEdit(base: revision, [(NSRange(location: 0, length: 0), "// hi\n")]))
        #expect(buffer.revision == revision + 1)
        #expect(buffer.state == .dirty)
        // On the revision it was before: refused, the text as it was.
        #expect(!buffer.applyEditorEdit(base: revision, [(NSRange(location: 0, length: 0), "x")]))
        #expect(buffer.text == "// hi\nlet a = 1\nlet b = 2\n")
        buffer.save()
        #expect(self.disk(url) == buffer.text)
        #expect(buffer.state == .clean)
        #expect(FileStamp.of(url)?.inode == inode)
    }

    @Test func severalChangesAreAppliedLastFirst() async {
        let buffer = await self.loaded(self.file("abc def"))
        #expect(buffer.applyEditorEdit(base: buffer.revision, [(NSRange(location: 0, length: 1), "A"), (NSRange(location: 4, length: 1), "D")]))
        #expect(buffer.text == "Abc Def")
    }

    @Test func aReloadWhileTypingRefusesTheEditOnTheOldText() async throws {
        let url = self.file("let a = 1\n")
        let buffer = await self.loaded(url)
        var changes: [FileBufferChange] = []
        buffer.onTextChange = { changes.append($0) }
        let typedOn = buffer.revision
        try "let a = 2\n".write(to: url, atomically: true, encoding: .utf8)
        buffer.checkDisk()
        #expect(buffer.text == "let a = 2\n")
        #expect(changes == [.reset])
        #expect(!buffer.applyEditorEdit(base: typedOn, [(NSRange(location: 0, length: 0), "x")]))
        #expect(buffer.text == "let a = 2\n")
    }

    @Test func disjointEditsMergeAndOverlappingOnesConflict() async throws {
        let url = self.file("one\ntwo\nthree\nfour\n")
        let buffer = await self.loaded(url)
        #expect(buffer.applyEditorEdit(base: buffer.revision, [(NSRange(location: 3, length: 0), "!")]))
        try "one\ntwo\nthree\nFOUR\n".write(to: url, atomically: true, encoding: .utf8)
        buffer.checkDisk()
        #expect(buffer.text == "one!\ntwo\nthree\nFOUR\n")
        #expect(self.disk(url) == buffer.text, "the merge is saved")
        #expect(buffer.applyEditorEdit(base: buffer.revision, [(NSRange(location: 0, length: 3), "ONE")]))
        try "uno!\ntwo\nthree\nFOUR\n".write(to: url, atomically: true, encoding: .utf8)
        buffer.checkDisk()
        guard case .conflict = buffer.state else {
            Issue.record("overlapping edits are a conflict (\(buffer.state))")
            return
        }
        #expect(buffer.text.hasPrefix("ONE!"), "the buffer keeps its text until the user chooses")
        buffer.useDisk()
        #expect(buffer.text == "uno!\ntwo\nthree\nFOUR\n")
        #expect(buffer.state == .clean)
    }

    @Test func linesEndInNewlinesHereAndAsTheFileHadThemOnDisk() async {
        let url = self.file("a\r\nb\r\n")
        let buffer = await self.loaded(url)
        #expect(buffer.text == "a\nb\n")
        #expect(buffer.applyEditorEdit(base: buffer.revision, [(NSRange(location: 1, length: 0), "!")]))
        buffer.save()
        #expect(self.disk(url) == "a!\r\nb\r\n")
    }

    @Test func anEditFromCodeIsAnUndoableChangeForTheEditor() async {
        let buffer = await self.loaded(self.file("let a = 1\n"))
        var changes: [FileBufferChange] = []
        buffer.onTextChange = { changes.append($0) }
        let base = buffer.revision
        #expect(buffer.edit(replacing: NSRange(location: 0, length: 0), with: "/// doc\r\n"))
        #expect(changes == [.replaced(range: NSRange(location: 0, length: 0), text: "/// doc\n", base: base, undoable: true)])
        #expect(buffer.revision == base + 1)
        #expect(buffer.isDirty)
    }

    @Test func aReadOnlyBufferTakesNoEdits() async {
        let url = self.file("let a = 1\n")
        let buffer = FileBuffer(url: url, relPath: nil, editable: false, watch: false)
        await buffer.load()
        #expect(!buffer.applyEditorEdit(base: buffer.revision, [(NSRange(location: 0, length: 0), "x")]))
        #expect(!buffer.edit(replacing: NSRange(location: 0, length: 0), with: "x"))
    }

    @Test func theParseIsHandedOnForTheRevisionItRead() async throws {
        let buffer = await self.loaded(self.file("struct A {\n    let a = 1\n}\n"))
        for _ in 0 ..< 100 where buffer.highlights == nil { try await Task.sleep(nanoseconds: 20_000_000) }
        let h = try #require(buffer.highlights)
        #expect(h.revision == buffer.revision)
        #expect(h.spans.contains { $0.token == .keyword })
        #expect(h.folds == [9 ..< 25])
    }

    @Test func foldsAreBracketPairsAcrossLinesOutsideStringsAndComments() {
        let text = "f(a) {\n  let s = \"{\"\n  // }\n  g([\n    1,\n  ])\n}\n"
        let skip = [NSRange(location: 17, length: 3), NSRange(location: 23, length: 4)]
        #expect(CodeFolding.ranges(text, skip: skip) == [5 ..< 46, 31 ..< 44, 32 ..< 43])
    }
}
