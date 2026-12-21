import AppKit
import ChatKit
import CodeEditing
import Foundation
import MetalGraphicsLib
import MGChat

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// The code editor's text between a `FileBuffer` (main's, the truth) and the `TextDocument` a window shows it in: one
/// `SideCodeSync` per buffer, kept while the buffer lives (as `SideHosts` keeps native views), so a chat's surface made
/// again shows the same editor, with its history. The buffer's changes (a reload, a merge, `code.edit`) and its
/// tree-sitter parses go to the document; the document's edits, its selection and its undo state come back.
@MainActor
package enum SideCodeBridge {
    private final class Entry {
        weak var buffer: FileBuffer?
        let sync: SideCodeSync
        var settings: SideCodeSettings?
        init(_ buffer: FileBuffer, _ sync: SideCodeSync) {
            self.buffer = buffer
            self.sync = sync
        }
    }

    private static var entries: [ObjectIdentifier: Entry] = [:]

    package static func existing(_ buffer: FileBuffer) -> SideCodeSync? {
        guard let e = self.entries[ObjectIdentifier(buffer)], e.buffer === buffer else { return nil }
        return e.sync
    }

    /// The buffer's sync, made and wired the first time (once the buffer has loaded: the document starts from its text).
    package static func sync(for buffer: FileBuffer) -> SideCodeSync {
        if let sync = self.existing(buffer) { return sync }
        self.entries = self.entries.filter { $0.value.buffer != nil }
        let sync = SideCodeSync(text: buffer.text, revision: buffer.revision)
        sync.takeEdit = { [weak buffer] base, changes in
            guard let buffer else { return nil }
            let taken = buffer.applyEditorEdit(base: base, changes.map { (NSRange($0.range), $0.text) })
            return taken ? buffer.revision : nil
        }
        sync.currentText = { [weak buffer] in (buffer?.text ?? "", buffer?.revision ?? 0) }
        sync.onStatus = { [weak buffer] status in
            buffer?.editorReported(selection: NSRange(status.selection), canUndo: status.canUndo)
        }
        sync.onReply = { [weak buffer] in buffer?.reply() }
        buffer.onTextChange = { [weak sync] change in
            guard let sync else { return }
            switch change {
            case let .replaced(range, text, base, undoable):
                sync.edited(base: base, SideCodeChange(range.location ..< NSMaxRange(range), text), undoable: undoable)
            case .reset:
                sync.reset()
            }
        }
        buffer.onHighlights = { [weak sync] h in sync?.setTokens(Self.tokens(h.spans), folds: h.folds, revision: h.revision) }
        buffer.onReveal = { [weak sync] lines in sync?.reveal(lines: lines) }
        if let h = buffer.highlights { sync.setTokens(Self.tokens(h.spans), folds: h.folds, revision: h.revision) }
        if let lines = buffer.revealLines { sync.reveal(lines: lines) }
        self.entries[ObjectIdentifier(buffer)] = Entry(buffer, sync)
        return sync
    }

    /// How the editor shows the buffer now: sent when it changed (the file grew past 2 MB, a reply became possible).
    package static func update(_ buffer: FileBuffer, path: String, replies: Bool) {
        guard let entry = self.entries[ObjectIdentifier(buffer)], entry.buffer === buffer else { return }
        var settings = SideCodeSettings()
        settings.editable = buffer.editable
        settings.wraps = buffer.wraps
        settings.code = buffer.languageName != nil && buffer.languageName != "markdown"
        settings.indentUnit = buffer.indentUnit
        settings.path = path
        settings.replies = replies
        guard settings != entry.settings else { return }
        entry.settings = settings
        entry.sync.setSettings(settings)
    }

    /// Tree-sitter's spans as the editor's tokens (inner captures come after outer ones, and win).
    nonisolated static func tokens(_ spans: [HighlightSpan]) -> [DocumentToken] {
        spans.map { DocumentToken($0.range.location ..< NSMaxRange($0.range), self.token($0.token)) }
    }

    nonisolated static func token(_ t: SyntaxToken) -> TextToken {
        switch t {
        case .keyword: .keyword
        case .type: .type
        case .function: .function
        case .string: .string
        case .number: .number
        case .comment: .comment
        case .attribute: .attribute
        case .directive: .directive
        case .operatorSymbol: .operatorSymbol
        case .punctuation: .punctuation
        case .variable: .variable
        case .constant: .constant
        case .heading: .heading1
        case .code: .code
        case .link: .link
        case .markup: .markup
        case .quote: .quote
        case .listMarker: .listMarker
        case .strikethrough: .strikethrough
        }
    }
}
