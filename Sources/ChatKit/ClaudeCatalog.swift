import ClaudeEngine
import Foundation
import LLMClient
import NodesRemote

extension ServerConnection {
    /// The pseudo GPU server Claude's models live under (nothing to connect to: chats go through the `claude` CLI).
    package static let claude = ServerConnection(id: ClaudeSource.serverID, name: ClaudeSource.serverName, kind: .gpu,
                                                 baseURL: "http://127.0.0.1:9")
}

extension LLMCatalog {
    nonisolated(unsafe) private static var cachedAvailable: Bool?

    /// Whether the `claude` CLI is installed (looked up once; again when the model lists refresh).
    package static var claudeAvailable: Bool {
        if let c = cachedAvailable { return c }
        let c = ClaudeCode.cli != nil
        cachedAvailable = c
        return c
    }

    /// Looks for the CLI again (it may have been installed meanwhile).
    package static func recheckClaude() { cachedAvailable = nil }

    /// Reads the installed CLI's version off the main thread and sets `claudeCLIProblem` (Claude chats show it before
    /// you send anything, and the hub refuses to start an old CLI with the same words).
    func checkClaudeCLI(again: Bool = false) {
        guard Self.claudeAvailable else { claudeCLIProblem = nil; return }
        Task.detached(priority: .utility) {
            if again { ClaudeCode.recheckVersion() }
            _ = ClaudeCode.installedVersion()  // posts versionChecked → claudeVersionChecked()
        }
    }

    /// The version was read (here, by Settings › Claude's Check Again, …): show its problem, if any.
    func claudeVersionChecked() {
        let problem = ClaudeCode.cachedVersionProblem()?.localizedDescription
        if claudeCLIProblem != problem { claudeCLIProblem = problem }
    }

    /// Servers models can be installed on (Claude's list is fixed).
    package var gpuServers: [ServerConnection] { servers.filter { !ClaudeSource.isClaude($0.id) } }

    /// The client of Claude chats: the usual one with its chat stream replaced; every other route points nowhere.
    func claudeClient() -> LLMServerClient {
        var c = LLMServerClient(baseURL: URL(string: "http://127.0.0.1:9")!, token: "")
        c.customChat = { ClaudeCode.stream($0) }
        return c
    }
}

extension LLMKey {
    /// A Claude model (the subscription source), not one on a GPU server.
    package var isClaude: Bool { ClaudeSource.isClaude(self) }
    /// The model this chat's helpers use (Haiku in a Claude chat, the chat's own otherwise).
    package var helperModelID: String { ClaudeSource.helperModel(for: self) }
}
