import Foundation

/// A chat model on a server: which server, which model.
public struct LLMKey: Hashable, Codable, Sendable {
    public var serverID: String
    public var modelID: String
    public init(serverID: String, modelID: String) { self.serverID = serverID; self.modelID = modelID }
}
