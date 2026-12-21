import Foundation
import MetalGraphicsLib
import MetalGraphicsTesting
@testable import MGChat
import MGSurfaces
import XCTest

/// The code editor's text between main and the window (phase 5.5): a main that keeps the text and its revision, as
/// `FileBuffer` does, and the window's document and editor, here on the main thread as a headless window's are.
/// Typing, main's own edits and resets, a reload while typing, the parse's tokens, and the editor's look.
@MainActor
final class CodingSideCodeTests: XCTestCase {
    /// Main's side: the text, its revision, every edit it took or refused.
    @MainActor
    private final class Main {
        let text: NSMutableString
        var revision = 1
        var taken = 0
        var refused = 0
        var status = SideCodeStatus()
        var replies = 0
        let sync: SideCodeSync

        init(_ text: String) {
            self.text = NSMutableString(string: text)
            self.sync = SideCodeSync(text: text, revision: 1)
            self.sync.takeEdit = { [unowned self] base, changes in
                guard base == self.revision else {
                    self.refused += 1
                    return nil
                }
                for change in changes.sorted(by: { $0.range.lowerBound > $1.range.lowerBound }) {
                    self.text.replaceCharacters(in: NSRange(location: change.range.lowerBound, length: change.range.count), with: change.text)
                }
                self.revision += 1
                self.taken += 1
                return self.revision
            }
            self.sync.currentText = { [unowned self] in (self.text as String, self.revision) }
            self.sync.onStatus = { [unowned self] status in self.status = status }
            self.sync.onReply = { [unowned self] in self.replies += 1 }
        }

        /// A reload: main's text replaced wholesale.
        func reload(_ text: String) {
            self.text.setString(text)
            self.revision += 1
            self.sync.reset()
        }

        /// `code.edit`: main's edit, a step the editor can undo.
        func edit(_ range: Range<Int>, _ text: String) {
            let base = self.revision
            self.text.replaceCharacters(in: NSRange(location: range.lowerBound, length: range.count), with: text)
            self.revision += 1
            self.sync.edited(base: base, SideCodeChange(range, text), undoable: true)
        }
    }

    /// The replacements a document reports.
    private final class Recorder: TextDocumentListener {
        var ranges: [Range<Int>] = []
        func document(_ document: TextDocument, didApply changes: ChangeSet, origin: EditOrigin) {
            self.ranges += changes.changes.map(\.range)
        }
    }

    private static let source = (1 ... 12).map { "let value\($0) = \($0) // line \($0)" }.joined(separator: "\n")

    /// Lets the main queue run what was posted to it (the window's drains, main's receipts).
    private func settle() async {
        for _ in 0 ..< 6 { try? await Task.sleep(nanoseconds: 3_000_000) }
    }

    private func make(_ text: String = CodingSideCodeTests.source, editable: Bool = true) -> (Main, SideCodeView) {
        let main = Main(text)
        var settings = SideCodeSettings()
        settings.editable = editable
        settings.code = true
        settings.path = "Sources/App/main.swift"
        settings.replies = true
        main.sync.setSettings(settings)
        let view = main.sync.editorView()
        return (main, view)
    }

    private func inSync(_ main: Main, _ view: SideCodeView, _ line: UInt = #line) async {
        await self.settle()
        let info = await main.sync.read(text: true)
        XCTAssertEqual(info?.text, main.text as String, line: line)
        XCTAssertEqual(info?.revision, main.revision, line: line)
        XCTAssertEqual(info?.pending, 0, line: line)
        XCTAssertEqual(view.editor.document.string, main.text as String, line: line)
    }

    func testTypingReachesMainAndIsTaken() async {
        let (main, view) = self.make()
        view.editor.select(0 ..< 0)
        XCTAssertTrue(view.editor.perform(.insertText("// hi\n")))
        XCTAssertTrue(view.editor.perform(.insertText("x")))
        await self.inSync(main, view)
        XCTAssertTrue((main.text as String).hasPrefix("// hi\nxlet value1"))
        XCTAssertEqual(main.taken, 2)
        XCTAssertEqual(main.refused, 0)
        XCTAssertEqual(main.status.selection, 7 ..< 7)
        XCTAssertTrue(main.status.canUndo)
        // Undo is the editor's, and comes back like typing.
        XCTAssertTrue(view.editor.perform(.undo))
        await self.inSync(main, view)
        XCTAssertEqual(main.text as String, Self.source)
    }

    func testAReadOnlyEditorTakesNoTyping() async {
        let (main, view) = self.make(editable: false)
        view.editor.select(0 ..< 0)
        view.editor.perform(.insertText("x"))
        await self.inSync(main, view)
        XCTAssertEqual(main.text as String, Self.source)
        XCTAssertEqual(main.taken, 0)
    }

    func testMainsEditIsAStepTheEditorUndoes() async {
        let (main, view) = self.make()
        main.edit(0 ..< 0, "/// doc\n")
        await self.inSync(main, view)
        XCTAssertTrue(view.editor.state.canUndo)
        XCTAssertTrue(view.editor.perform(.undo))
        await self.inSync(main, view)
        XCTAssertEqual(main.text as String, Self.source)
    }

    func testAReloadWhileTypingLeavesTheEditorOnMainsText() async {
        let (main, view) = self.make()
        view.editor.select(0 ..< 0)
        // Typed, and before main hears of it, main reloads: the edit, made on the old text, is dropped (its epoch is
        // gone), and the document is set to main's text.
        view.editor.perform(.insertText("~"))
        view.editor.perform(.insertText("~"))
        let reloaded = Self.source.replacingOccurrences(of: "line 1\n", with: "line one\n")
        main.reload(reloaded)
        await self.inSync(main, view)
        XCTAssertEqual(main.text as String, reloaded)
        XCTAssertEqual(main.taken, 0)
        XCTAssertEqual(main.refused, 0, "dropped by epoch, not refused one by one")
        // Typing goes on from there.
        view.editor.select(0 ..< 0)
        view.editor.perform(.insertText("!"))
        await self.inSync(main, view)
        XCTAssertTrue((main.text as String).hasPrefix("!let value1"))
    }

    func testAnEditOfMainsWhileTypingIsCarriedByTheReset() async {
        let (main, view) = self.make()
        view.editor.select(0 ..< 0)
        view.editor.perform(.insertText("~"))
        // Main's edit lands first: the typed edit is on an old revision, so main refuses it and resets the document.
        main.edit(3 ..< 3, "X")
        await self.inSync(main, view)
        XCTAssertEqual(main.refused, 1)
        XCTAssertTrue((main.text as String).hasPrefix("letX value1"))
    }

    func testAResetKeepsTheCaretsLineAndColumnAndReplacesOnlyWhatDiffers() async {
        let (main, view) = self.make()
        let document = view.editor.document
        view.editor.select(document.offset(line: 5, column: 4) ..< document.offset(line: 5, column: 4))
        let recorder = Recorder()
        document.addListener(recorder)
        // A merge from disk changes line 2, above the caret, and makes it longer.
        main.reload(Self.source.replacingOccurrences(of: "let value2 = 2", with: "let value2 = 2_000_000"))
        await self.inSync(main, view)
        let caret = view.editor.state.selection.primary.head
        XCTAssertEqual(document.position(of: caret).line, 5)
        XCTAssertEqual(document.position(of: caret).column, 4)
        // Only what differs is replaced: a few units of line 2.
        XCTAssertEqual(recorder.ranges.count, 1)
        XCTAssertEqual(recorder.ranges.first.map { document.line(containing: $0.lowerBound) }, 1)
        XCTAssertLessThan(recorder.ranges.first?.count ?? 99, 3)
    }

    func testTheParseIsTakenAtItsRevisionOnly() async {
        let (main, view) = self.make()
        let document = view.editor.document
        let keywords = (0 ..< document.lineCount).map { DocumentToken(document.lineStart($0) ..< document.lineStart($0) + 3, .keyword) }
        main.sync.setTokens(keywords, folds: [0 ..< 40], revision: main.revision)
        await self.settle()
        XCTAssertEqual(document.spans(ofLine: 4), [TextSpan(start: 0, end: 3, token: .keyword)])
        XCTAssertEqual(view.editor.foldingRanges, [0 ..< 40])
        // A parse of an older text is not applied.
        main.sync.setTokens([DocumentToken(0 ..< 3, .comment)], folds: [], revision: main.revision - 1)
        await self.settle()
        XCTAssertEqual(document.spans(ofLine: 0), [TextSpan(start: 0, end: 3, token: .keyword)])
        let info = await main.sync.read()
        XCTAssertEqual(info?.styledLines, 12)
        XCTAssertEqual(info?.folds, 1)
    }

    func testADocumentMadeLaterStartsFromMainsText() async {
        let main = Main("one\ntwo\n")
        main.edit(0 ..< 3, "ONE")
        main.reload("ONE\ntwo\nthree\n")
        main.sync.reveal(lines: 2 ... 2)
        XCTAssertFalse(main.sync.isShown)
        let view = main.sync.editorView()
        XCTAssertEqual(view.editor.document.string, "ONE\ntwo\nthree\n")
        XCTAssertEqual(view.editor.state.selection.primary.range, 4 ..< 7)
        await self.inSync(main, view)
    }

    func testTheMenuAndReplyAskForTheSelectionsLines() async {
        let (main, view) = self.make()
        let document = view.editor.document
        view.editor.select(document.lineStart(1) ..< document.lineStart(3))
        XCTAssertEqual(view.replyLines, 2 ... 3)
        XCTAssertEqual(view.menuEntries().map(\.title), ["Reply to Lines 2–3", "Copy Path and Lines 2–3"])
        view.menuEntries()[0].action()
        await self.settle()
        XCTAssertEqual(main.replies, 1)
        view.editor.select(document.lineStart(4) ..< document.lineStart(4))
        XCTAssertEqual(view.menuEntries().map(\.title), ["Reply to Line 5", "Copy Path and Line 5"])
    }

    func testFindAndReplyKeys() async {
        let (main, view) = self.make()
        let h = UIHarness(size: float2(520, 320)) { view }
        h.settle()
        if let focusable = h.all(FocusableElement.self).first(where: \.mounted) { h.click(on: focusable) }
        h.press("f", characters: "f", modifiers: .command)
        h.settle()
        XCTAssertFalse(h.all(FindBar.self).filter(\.mounted).isEmpty, "⌘F shows the find bar")
        h.press(.escape)
        h.settle()
        XCTAssertTrue(h.all(FindBar.self).filter(\.mounted).isEmpty, "Esc closes it")
        h.press("l", characters: "l", modifiers: .command)
        await self.settle()
        XCTAssertEqual(main.replies, 1, "⌘L replies")
    }

    // MARK: Goldens

    func testTheEditorLooksAsRecorded() async {
        let (main, view) = self.make()
        let document = view.editor.document
        var tokens: [DocumentToken] = []
        for line in 0 ..< document.lineCount {
            let start = document.lineStart(line)
            let text = document.lineText(line)
            tokens.append(DocumentToken(start ..< start + 3, .keyword))
            if let eq = text.firstIndex(of: "=") {
                let at = text.utf16.distance(from: text.startIndex, to: eq) + 2
                let digits = text.dropFirst(at).prefix { $0.isNumber }.count
                tokens.append(DocumentToken(start + at ..< start + at + digits, .number))
            }
            if let slash = text.range(of: "//") {
                tokens.append(DocumentToken(start + text.utf16.distance(from: text.startIndex, to: slash.lowerBound) ..< start + text.utf16.count, .comment))
            }
        }
        main.sync.setTokens(tokens, folds: [], revision: main.revision)
        await self.settle()
        view.editor.select(document.lineStart(2) ..< document.lineRange(3).upperBound)
        let h = UIHarness(size: float2(440, 260)) { view }
        h.context.setTheme(.light)
        defer { h.context.setTheme(.light) }
        h.settle()
        assertSnapshot(h.snapshot(), named: "side-code-editor-light", testCase: self)
        h.context.setTheme(.dark)
        h.settle()
        assertSnapshot(h.snapshot(), named: "side-code-editor-dark", testCase: self)
    }
}
