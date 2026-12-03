import AppKit
import Foundation

// Launch arguments shared by the app's own hooks (--open, --install-…, --snapshot) and the smoke tests in
// AIStudioSmoke, which extends `SmokeTest` with its runs.

/// `AIStudioApp --smoke-test "<prompt>"` queues one generation through the same path as the Generate button
/// (AppModel → Engine → events), reports what the UI received, and exits.
@MainActor
package enum SmokeTest {
    package static var requestedPrompt: String? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--smoke-test"), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    /// `--headless` (on by itself for the builder's and the training GPU checks, `--smoke-characters-real …
    /// --smoke-real-builder` or `--smoke-real-train`): no
    /// window, no Dock icon, never takes focus, so the run works from a background shell. The model is the App's,
    /// handed to the launch hooks without waiting for a window.
    package nonisolated static var headless: Bool {
        let a = CommandLine.arguments
        return a.contains("--headless") || (a.contains("--smoke-characters-real")
            && (a.contains("--smoke-real-builder") || a.contains("--smoke-real-train")))
    }

    /// Whether this launch runs a smoke, check or other launch-argument hook ("--smoke…", "--check…", "--perf…").
    package nonisolated static var isLaunchHookRun: Bool {
        CommandLine.arguments.contains { $0.hasPrefix("--smoke") || $0.hasPrefix("--check") || $0.hasPrefix("--perf") }
    }

    /// Waits for the window to hand its model to the launch hooks (and its store, with `store`). Gives up after
    /// 60 s with a message and exit code 3, so a run whose window never appears fails instead of hanging.
    @MainActor package static func waitForModel(store: Bool = false) async {
        let deadline = Date().addingTimeInterval(60)
        while AppDelegate.model == nil || (store && AppDelegate.model?.store == nil) {
            if Date() > deadline {
                print("[smoke] FAIL no window or model after 60 s (window restore? try -ApplePersistenceIgnoreState YES)")
                fflush(stdout)
                exit(3)
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    package static func argument(_ name: String) -> String? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
        return args[i + 1]
    }
}
