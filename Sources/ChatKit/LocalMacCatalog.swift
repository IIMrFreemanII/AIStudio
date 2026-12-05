import Foundation
import NodesRemote

/// "This Mac": the local GPU server (llama.cpp models on this machine), a built-in model source like Claude.
package enum LocalMacSource {
    package static let serverID = "this-mac"
    package static let serverName = "This Mac"
    package static func isLocal(_ id: String) -> Bool { id == serverID }
}

extension ServerConnection {
    /// The pseudo connection This Mac's models live under (not stored in the ConnectionStore).
    @MainActor package static var thisMac: ServerConnection {
        ServerConnection(id: LocalMacSource.serverID, name: LocalMacSource.serverName, kind: .gpu,
                         baseURL: LocalServer.shared.baseURL?.absoluteString ?? "http://127.0.0.1:9")
    }
}
