import AppKit
import ChatKit
import ImageIO
import MGDesign
import SwiftUI

// The inspector is MetalGraphics now (`InspectorPanel`, kept in step by `InspectorBridge`,
// docs/metalgraphics-migration-plan.md, phase 4.4). What is left here: the Settings window's tabs and the thumbnail
// helpers other views use.

/// The Settings window: General, drawn by MetalGraphics (docs/metalgraphics-migration-plan.md, phase 3), and the
/// coding agent's settings, which stay SwiftUI until ChatKit moves (phase 5).
struct SettingsView: View {
    var body: some View {
        TabView {
            SettingsGeneralTab()
                .tabItem { Label("General", systemImage: "gearshape") }
            CodingAgentSettingsTab()
                .tabItem { Label("Coding Agent", systemImage: "terminal") }
        }
        .frame(width: 600, height: 720)
    }
}

/// The Coding Agent tab: ChatKit's section in a form.
struct CodingAgentSettingsTab: View {
    var body: some View {
        MGForm { AgentSettingsSection() }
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

