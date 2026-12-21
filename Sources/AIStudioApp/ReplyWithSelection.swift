import AppKit
import ChatKit
import CodeEditing

extension AppModel {
    /// Edit ▸ Reply with Selection (⌘L) and `code.reply`: the selection into the quote bar of the chat in front. An
    /// AppKit text view's passage when one has the keys (`ChatQuoting`); else the code editor's selected lines, as its
    /// header's Reply; else, for the key, the focused element of the window's tree takes ⌘L itself (the code editor
    /// quotes the caret's line). False when nothing was replied with.
    @discardableResult
    package func replyWithSelection() -> Bool {
        let responder = NSApp.keyWindow?.firstResponder
        if responder is NSTextView {
            ChatQuoting.replyToFocusedSelection()
            return true
        }
        if let lines = self.selectedCodeLines() {
            lines.buffer.reply()
            return true
        }
        // The menu has the key before the window's tree: hand it on.
        if let event = NSApp.currentEvent, event.type == .keyDown, let view = responder as? NSView {
            view.keyDown(with: event)
        }
        return false
    }

    /// The code editor's file with lines selected, in the chat in front with the editor on screen (the Files pane or
    /// the editor expanded): what Reply quotes.
    package func selectedCodeLines() -> (path: String, buffer: FileBuffer)? {
        guard let doc = self.activeChat, ChatQuoting.active, doc.sidePanel == .files || doc.editorExpanded,
              let rel = doc.openFiles.list.active, let buffer = doc.openFiles.buffers[rel], buffer.selection.length > 0
        else { return nil }
        return (rel, buffer)
    }
}
