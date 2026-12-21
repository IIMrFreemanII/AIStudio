import AppKit
import Foundation

/// Replies to a passage of a chat: text views and code blocks post it, the chat on screen puts it in its quote bar
/// (Edit ▸ Reply with Selection, ⌘L, on an AppKit text). No UI: the edit menus that offer it call `post`.
package enum ChatQuoting {
    package static let notification = Notification.Name("AIStudio.chatQuote")
    /// A chat is on screen (its view counts itself in and out), so "Reply with Selection" is offered.
    @MainActor package static var visibleChats = 0
    @MainActor package static var active: Bool { visibleChats > 0 }

    @MainActor package static func post(_ text: String) {
        NotificationCenter.default.post(name: notification, object: text)
    }

    /// ⌘L: replies with the selection of the focused AppKit text, a passage of the chat (the code editor's lines
    /// reply through `AppModel.replyWithSelection`).
    @MainActor package static func replyToFocusedSelection() {
        guard let tv = NSApp.keyWindow?.firstResponder as? NSTextView else { return }
        let sel = tv.selectedRange()
        guard active, sel.length > 0, !tv.isEditable else { return }
        post((tv.string as NSString).substring(with: sel))
    }
}
