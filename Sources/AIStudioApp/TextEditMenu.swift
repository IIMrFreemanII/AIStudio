import ChatKit
import MGDesign

/// The edit menu of the app's AppKit text views (the terminal, a widget's page), drawn by the design system, with
/// Reply with Selection for a chat's passage. Its event monitors need the running app: installed at launch.
/// (Phase 6.5 gives these views AppKit's own menu, and `MGDesign` goes.)
@MainActor
enum TextEditMenu {
    static func install() {
        MGTextMenu.install(quoting: .init(active: { ChatQuoting.active }, post: ChatQuoting.post))
    }
}
