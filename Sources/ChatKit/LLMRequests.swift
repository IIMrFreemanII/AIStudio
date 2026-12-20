import Foundation
import LLMClient
import NodesRemote

// The language-model sheets' requests and the words they share, with no UI: the sheets themselves are MGChat's
// (`LLMAddPanel`, `LLMSettingsPanel`), presented by the window's tree and kept by the app's `LanguageModelsBridge`.

/// Asks for the Add a Model sheet (optionally on a given server): the chat header's "Add a Model from a Link…".
package struct LLMAddRequest: Identifiable {
    package let id = UUID()
    package var serverID: String?
    package init(serverID: String? = nil) { self.serverID = serverID }
}

/// Asks for an installed model's settings sheet.
package struct LLMSettingsRequest: Identifiable {
    package let id = UUID()
    package var key: LLMKey
    package init(key: LLMKey) { self.key = key }
}

/// The user’s logins for model links, read only when they’re saved.
@MainActor
package enum LinkLogins {
    package static var hf: String? { HFToken.isSaved ? HFToken.read() : nil }
    package static var civitai: String? { SavedToken.civitai.isSaved ? SavedToken.civitai.read() : nil }
}

/// "128k", "1M", "1.5M": a context size in tokens, as the pickers show it.
package func contextLabel(_ tokens: Int) -> String {
    if tokens >= 1_048_576 {
        let m = Double(tokens) / 1_048_576
        return m == m.rounded() ? "\(Int(m))M" : String(format: "%.1fM", m)
    }
    return "\(tokens / 1024)k"
}
