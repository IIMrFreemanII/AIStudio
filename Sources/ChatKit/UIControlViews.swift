import AppKit
import Foundation

/// The pill over every Space while the agent uses or records another app: what it is doing and a Stop button, so the
/// user can take back the mouse and keyboard at any moment. ChatKit says when; the app draws it (a MetalGraphics tree
/// in a floating panel, `UIControlPillWindow`), set at launch through `presenter`.
@MainActor
package final class UIControlPanel {
    package static let shared = UIControlPanel()

    /// Draws and hides the pill: `show(app, verb, stop)`, `hide()`.
    package var presenter: (show: (String, String, @escaping @MainActor () -> Void) -> Void, hide: () -> Void)?

    /// Shows the pill ("AIStudio is controlling <app>", or `verb` "recording"); `stop` ends the reply.
    package func show(app: String, verb: String = "controlling", stop: @escaping @MainActor () -> Void) {
        presenter?.show(app, verb, stop)
    }

    package func hide() { presenter?.hide() }
}
