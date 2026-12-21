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
    /// window, no Dock icon, never takes focus, so the run works from a background shell (`AppLaunch.headless`).
    package nonisolated static var headless: Bool {
        let a = CommandLine.arguments
        return a.contains("--headless") || (a.contains("--smoke-characters-real")
            && (a.contains("--smoke-real-builder") || a.contains("--smoke-real-train")))
    }

    /// Whether this launch runs a smoke, check or other launch-argument hook ("--smoke…", "--check…", "--perf…").
    package nonisolated static var isLaunchHookRun: Bool {
        CommandLine.arguments.contains { $0.hasPrefix("--smoke") || $0.hasPrefix("--check") || $0.hasPrefix("--perf") }
    }

    /// Waits for the app's model (and its store, with `store`). The shell makes both in `setup`, before the launch hooks
    /// start, so this returns at once; it gives up after 60 s with a message and exit code 3 rather than hang.
    @MainActor package static func waitForModel(store: Bool = false) async {
        let deadline = Date().addingTimeInterval(60)
        while AIStudioShell.model == nil || (store && AIStudioShell.model?.store == nil) {
            if Date() > deadline {
                print("[smoke] FAIL no model after 60 s")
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
