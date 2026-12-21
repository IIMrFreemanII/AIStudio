import AIStudioAppCore
import AppKit
import Foundation
import AIStudioLibrary

extension SmokeTest {
    /// Checks that the Studio agent's anchors `names` resolve, waiting up to 2 s for the tree to report its frames. A
    /// window that is covered or hidden draws nothing and reports no frame, so then the check is skipped with a note
    /// rather than failed (as SmokeChrome skips what needs the app in front).
    @MainActor
    static func checkAnchors(_ names: [String], _ what: String, check: (Bool, String) -> Void) async {
        var missing = names
        for _ in 0..<20 {
            missing = names.filter { ScreenAnchors.frame($0) == nil }
            if missing.isEmpty { return check(true, what) }
            try? await Task.sleep(for: .milliseconds(100))
        }
        let window = NSApp.windows.first { $0.isVisible && $0.title == "AIStudio" }
        if window?.occlusionState.contains(.visible) != true {
            print("[smoke] – skipped: \(what): the window is covered or hidden, so it draws nothing")
            fflush(stdout)
            return
        }
        check(false, "\(what) (no frame for \(missing.joined(separator: ", ")))")
    }
}
