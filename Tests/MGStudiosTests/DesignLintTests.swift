import MetalGraphicsTesting
import XCTest

/// The design system's rule the compiler can't check, over every folder of the app that draws UI: colours come from
/// the theme's roles and hues, never written out (the library's `DesignLint`). A deliberate one keeps its literal with
/// `// design: <reason>` on its line. There is no exception for a folder: `MGDesign`, the SwiftUI copy of the design
/// system that defined its own tokens, is gone (phase 6.5).
final class DesignLintTests: XCTestCase {
    static let uiFolders = [
        "Sources/MGSurfaces", "Sources/MGChat", "Sources/MGStudios",   // the trees
        "Sources/AIStudioApp",                                         // the shell, the menu bar, the bridges
        "Sources/StudioAgent", "Sources/ChatKit",                      // the AppKit views they still host
        "Sources/Render3DViewport",
    ]

    func testEveryUIFolderTakesItsColoursFromTheTheme() throws {
        try DesignLint.assertThemeColours(Self.uiFolders.map { DesignLint.Root($0) })
    }
}
