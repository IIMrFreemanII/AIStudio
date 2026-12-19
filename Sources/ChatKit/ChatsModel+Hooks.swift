import Agent
import AIStudioLibrary
import AppKit
import Foundation

extension ChatsModel {
    /// Which projects' hook files the user trusts.
    package var hookTrust: HookTrust { HookTrust() }

    /// Chats whose message is waiting for its UserPromptSubmit hooks.
    package static var hookSubmitting: Set<UUID> = []

    /// Whether agents run hooks at all.
    package var hooksEnabled: Bool {
        get { AppDefaults.shared.object(forKey: "agentHooks") as? Bool ?? true }
        set {
            guard host.persistSettings, !Self.isAutomatedRun else { return }
            AppDefaults.shared.set(newValue, forKey: "agentHooks")
        }
    }

    /// The hooks of a chat: the app's for every agent chat, the project's for a coding chat once its hook files are
    /// trusted. Nil when hooks are off, in automated runs, for a chat that isn't an agent chat, or when there are none.
    package func hookSet(for doc: ChatDocument) -> HookSet? {
        let only = SmokeConfig.projectOnly
        guard only || (hooksEnabled && !Self.isAutomatedRun), let kind = doc.agentKind else { return nil }
        let root = kind == .coding ? doc.projectURL : nil
        let includeProject = root.map { hookTrust.isTrusted($0) } ?? false
        // Smoke runs (projectOnly) read the project's files and not the user's app-level settings.json.
        let loaded = only ? HookSet.load(root: root, app: URL(fileURLWithPath: "/nonexistent/aistudio-settings.json"), includeProject: includeProject)
            : HookSet.load(root: root, includeProject: includeProject)
        guard !loaded.hooks.isEmpty else { return nil }
        return HookSet(commands: loaded.hooks, root: root, sessionID: doc.id.uuidString)
    }

    /// Creates `settings.json` (no hooks) if it's missing, and opens it.
    package func openHooksFile(_ url: URL = HookSet.appSettingsFile) {
        if !FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data("{\"hooks\": {}}\n".utf8).write(to: url)
        }
        NSWorkspace.shared.open(url)
    }
}
