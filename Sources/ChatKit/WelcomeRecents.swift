import AIStudioLibrary
import Foundation

/// What the welcome page lists, newest first, about four of each.
package struct WelcomeRecents: Equatable {
    package enum Open: Equatable {
        case chat(UUID)
        case movie(UUID)
        case object3d(UUID)
        case workflowFile(URL)
        /// A workflow that only has outputs: its graph comes from the newest one, in a tab named after it.
        case workflowOutput(URL, name: String)
    }

    package struct Item: Identifiable, Equatable {
        package var id: String
        package var title: String
        package var kind: String
        package var date: Date
        package var picture: URL?
        package var icon: String
        package var open: Open

        package init(id: String, title: String, kind: String, date: Date, picture: URL?, icon: String, open: Open) {
            self.id = id; self.title = title; self.kind = kind; self.date = date; self.picture = picture; self.icon = icon
            self.open = open
        }
    }

    /// A picture or video made anywhere, and where "Go to Source" takes it.
    package struct Made: Identifiable, Equatable {
        package var generation: RecentWork.Generation
        package var open: Open
        package var id: URL { generation.url }

        package init(generation: RecentWork.Generation, open: Open) { self.generation = generation; self.open = open }
    }

    package var chats: [Item] = []
    package var movies: [Item] = []
    package var objects: [Item] = []
    package var workflows: [Item] = []
    /// Everything made lately, newest first (the strip).
    package var made: [Made] = []

    package init() {}

    package static let limit = 4
    package static let madeLimit = 40
}
