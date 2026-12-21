import AIStudioLibrary
import AppKit
import ImageIO
import SwiftUI

// The inspector is MetalGraphics now (`InspectorPanel`, kept in step by `InspectorBridge`,
// docs/metalgraphics-migration-plan.md, phase 4.4). What is left here: the Settings window's tabs and the thumbnail
// helpers other views use.

/// The Settings window: General (docs/metalgraphics-migration-plan.md, phase 3) and Coding Agent (phase 5.11), each a
/// MetalGraphics tree in its tab.
struct SettingsView: View {
    /// The tab shown: "general" or "agent" (`settings.open {tab}` sets it).
    @AppStorage("settingsTab", store: AppDefaults.shared) private var tab = "general"

    var body: some View {
        TabView(selection: $tab) {
            SettingsGeneralTab()
                .tabItem { Label("General", systemImage: "gearshape") }
                .tag("general")
            CodingAgentSettingsTab()
                .tabItem { Label("Coding Agent", systemImage: "terminal") }
                .tag("agent")
        }
        .frame(width: 600, height: 720)
    }
}

/// Picture helpers other views use.
package enum Thumbnail {}

extension Thumbnail {
    /// Pixel size from the image header, without decoding it.
    package static func pixelSize(_ path: String) -> (width: Int, height: Int)? {
        guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int
        else { return nil }
        return (w, h)
    }
}

