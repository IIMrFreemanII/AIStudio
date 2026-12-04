import Foundation
import LLMClient

/// What one line of the CLI's `--output-format stream-json` output means to the hub (`StreamDecoder`).
enum CLIEvent: Equatable, Sendable {
    /// `system/init`: the session id and the tools the CLI offers the model (ours are `mcp__aistudio__<name>`).
    case initialized(sessionID: String, tools: [String])
    /// A piece of the assistant's text.
    case content(String)
    /// A piece of its thinking.
    case reasoning(String)
    /// A complete tool call. `name` has the `mcp__aistudio__` prefix taken off; `arguments` is the input as JSON.
    case toolCall(id: String, name: String, arguments: String)
    /// One model message ended. `stopReason` is the API's ("tool_use", "end_turn", "max_tokens", …). Tokens: the
    /// prompt (input + cache read + cache creation) and the completion, when the CLI said.
    case messageEnd(stopReason: String, promptTokens: Int?, completionTokens: Int?)
    /// `system/api_retry`: the CLI is retrying a failed API request.
    case retrying(attempt: Int, status: Int?)
    /// `rate_limit_event`: the subscription's limit state ("allowed", "allowed_warning", "rejected"), its reset, the
    /// window it is about ("five_hour", "seven_day", …) and how much of it is used (0…1), when the CLI said.
    case rateLimit(ClaudeLimit)
    /// `system/compact_boundary`: the CLI compacted its context.
    case compacted
    /// `result`: the turn ended. `isUsageLimit` when the text says the usage limit was hit (`resetsAt` if it gave one).
    case turnEnd(isError: Bool, text: String?, isUsageLimit: Bool, resetsAt: Date?)
    /// An `assistant` line flagged `is_api_error_message` (or with an `error` field): the text it carries and the
    /// error code (e.g. "authentication_failed").
    case apiError(text: String, code: String?)
}

/// A `tools/call` from the CLI.
struct MCPCall: Sendable, Equatable {
    /// The tool's name as we listed it (no prefix).
    let name: String
    /// `params.arguments` (an object; `.object([:])` when absent).
    let arguments: JSONValue
    /// The same arguments as compact JSON with sorted keys (for matching against a streamed tool call).
    let argumentsJSON: String
}

struct MCPImage: Sendable, Equatable {
    let base64: String
    let mimeType: String
}

/// What a `tools/call` answers.
struct MCPResult: Sendable, Equatable {
    var text: String
    var images: [MCPImage] = []
    var isError = false
}
