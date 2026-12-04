import Foundation
import LLMClient

/// Decodes the CLI's stream-json output, one line at a time, into `CLIEvent`s. Keeps the state a model message
/// needs across lines (content blocks being streamed, token counts). Unknown lines and fields are ignored.
struct StreamDecoder {
    /// The tool-name prefix the CLI gives our MCP tools.
    static let toolPrefix = "mcp__aistudio__"

    private struct Block {
        var type: String
        var id = ""
        var name = ""
        var json = ""
        var startInput: [String: Any]?
    }

    private var sawStreamEvents = false
    private var blocks: [Int: Block] = [:]
    private var stopReason: String?
    private var inputTokens: Int?
    private var cacheReadTokens: Int?
    private var cacheCreationTokens: Int?
    private var completionTokens: Int?

    init() {}

    mutating func decode(_ line: String) -> [CLIEvent] {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let type = obj["type"] as? String else { return [] }
        switch type {
        case "system": return decodeSystem(obj)
        case "stream_event":
            sawStreamEvents = true
            guard let event = obj["event"] as? [String: Any] else { return [] }
            return decodeStreamEvent(event)
        case "assistant": return decodeAssistant(obj)
        case "rate_limit_event":
            guard let info = obj["rate_limit_info"] as? [String: Any] else { return [] }
            let status = info["status"] as? String ?? ""
            let reset = Self.number(info["resetsAt"]).map(Self.date(fromEpoch:))
            return [.rateLimit(ClaudeLimit(status: status, resetsAt: reset, window: info["rateLimitType"] as? String,
                                           used: Self.number(info["utilization"])))]
        case "result": return decodeResult(obj)
        default: return []
        }
    }

    // MARK: system

    private func decodeSystem(_ obj: [String: Any]) -> [CLIEvent] {
        switch obj["subtype"] as? String {
        case "init":
            let id = obj["session_id"] as? String ?? ""
            let tools = (obj["tools"] as? [Any])?.compactMap { $0 as? String } ?? []
            return [.initialized(sessionID: id, tools: tools)]
        case "api_retry":
            let attempt = Self.int(obj["attempt"]) ?? 0
            return [.retrying(attempt: attempt, status: Self.int(obj["error_status"]))]
        case "compact_boundary":
            return [.compacted]
        default:
            return []
        }
    }

    // MARK: stream events

    private mutating func decodeStreamEvent(_ event: [String: Any]) -> [CLIEvent] {
        guard let type = event["type"] as? String else { return [] }
        switch type {
        case "message_start":
            blocks = [:]
            stopReason = nil
            completionTokens = nil
            inputTokens = nil
            cacheReadTokens = nil
            cacheCreationTokens = nil
            if let usage = (event["message"] as? [String: Any])?["usage"] as? [String: Any] { updatePromptTokens(usage) }
            return []
        case "content_block_start":
            guard let index = Self.int(event["index"]), let cb = event["content_block"] as? [String: Any],
                  let bt = cb["type"] as? String else { return [] }
            var block = Block(type: bt)
            var out: [CLIEvent] = []
            switch bt {
            case "text":
                if let t = cb["text"] as? String, !t.isEmpty { out.append(.content(t)) }
            case "thinking":
                if let t = cb["thinking"] as? String, !t.isEmpty { out.append(.reasoning(t)) }
            case "tool_use":
                block.id = cb["id"] as? String ?? ""
                block.name = cb["name"] as? String ?? ""
                block.startInput = cb["input"] as? [String: Any]
            default: break
            }
            blocks[index] = block
            return out
        case "content_block_delta":
            guard let delta = event["delta"] as? [String: Any], let dt = delta["type"] as? String else { return [] }
            switch dt {
            case "text_delta":
                if let t = delta["text"] as? String, !t.isEmpty { return [.content(t)] }
            case "thinking_delta":
                if let t = delta["thinking"] as? String, !t.isEmpty { return [.reasoning(t)] }
            case "input_json_delta":
                if let index = Self.int(event["index"]), let p = delta["partial_json"] as? String {
                    blocks[index]?.json += p
                }
            default: break
            }
            return []
        case "content_block_stop":
            guard let index = Self.int(event["index"]), let block = blocks[index] else { return [] }
            blocks[index] = nil
            guard block.type == "tool_use" else { return [] }
            var args = block.json
            if args.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                if let input = block.startInput, !input.isEmpty { args = Self.compactJSON(input) } else { args = "{}" }
            }
            return [.toolCall(id: block.id, name: Self.stripPrefix(block.name), arguments: args)]
        case "message_delta":
            if let delta = event["delta"] as? [String: Any], let sr = delta["stop_reason"] as? String { stopReason = sr }
            if let usage = event["usage"] as? [String: Any] {
                if let o = Self.int(usage["output_tokens"]) { completionTokens = o }
                updatePromptTokens(usage)
            }
            return []
        case "message_stop":
            let ev = CLIEvent.messageEnd(stopReason: stopReason ?? "end_turn", promptTokens: promptTokens,
                                         completionTokens: completionTokens)
            blocks = [:]
            return [ev]
        default:
            return []
        }
    }

    private var promptTokens: Int? {
        let parts = [inputTokens, cacheReadTokens, cacheCreationTokens].compactMap { $0 }
        return parts.isEmpty ? nil : parts.reduce(0, +)
    }

    private mutating func updatePromptTokens(_ usage: [String: Any]) {
        if let v = Self.int(usage["input_tokens"]) { inputTokens = v }
        if let v = Self.int(usage["cache_read_input_tokens"]) { cacheReadTokens = v }
        if let v = Self.int(usage["cache_creation_input_tokens"]) { cacheCreationTokens = v }
    }

    // MARK: assistant

    private func decodeAssistant(_ obj: [String: Any]) -> [CLIEvent] {
        let message = obj["message"] as? [String: Any] ?? [:]
        let content = (message["content"] as? [Any])?.compactMap { $0 as? [String: Any] } ?? []
        let errorString = obj["error"] as? String
        if (obj["is_api_error_message"] as? Bool) == true || errorString != nil {
            let text = content.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined()
            return [.apiError(text: text.isEmpty ? (errorString ?? "") : text, code: errorString)]
        }
        if sawStreamEvents { return [] }
        var out: [CLIEvent] = []
        for block in content {
            switch block["type"] as? String {
            case "text":
                if let t = block["text"] as? String, !t.isEmpty { out.append(.content(t)) }
            case "thinking":
                if let t = block["thinking"] as? String, !t.isEmpty { out.append(.reasoning(t)) }
            case "tool_use":
                let input = block["input"] as? [String: Any] ?? [:]
                out.append(.toolCall(id: block["id"] as? String ?? "",
                                     name: Self.stripPrefix(block["name"] as? String ?? ""),
                                     arguments: Self.compactJSON(input)))
            default: break
            }
        }
        if let sr = message["stop_reason"] as? String {
            let usage = message["usage"] as? [String: Any] ?? [:]
            let parts = ["input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens"]
                .compactMap { Self.int(usage[$0]) }
            out.append(.messageEnd(stopReason: sr, promptTokens: parts.isEmpty ? nil : parts.reduce(0, +),
                                   completionTokens: Self.int(usage["output_tokens"])))
        }
        return out
    }

    // MARK: result

    private func decodeResult(_ obj: [String: Any]) -> [CLIEvent] {
        let subtype = obj["subtype"] as? String ?? ""
        let isError = (obj["is_error"] as? Bool) ?? (subtype != "success")
        let text = obj["result"] as? String
        let lower = (text ?? "").lowercased()
        let isLimit = ["usage limit", "hit your limit", "rate limit", "limit reached"].contains { lower.contains($0) }
        var resetsAt: Date?
        if let text, let re = try? NSRegularExpression(pattern: "\\|\\s*(\\d{9,13})"),
           let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
           let r = Range(m.range(at: 1), in: text), let n = Double(text[r]) {
            resetsAt = Self.date(fromEpoch: n)
        }
        return [.turnEnd(isError: isError, text: text, isUsageLimit: isLimit, resetsAt: resetsAt)]
    }

    // MARK: helpers

    private static func date(fromEpoch n: Double) -> Date {
        Date(timeIntervalSince1970: n > 10_000_000_000 ? n / 1000 : n)
    }

    private static func number(_ v: Any?) -> Double? {
        guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        return n.doubleValue
    }

    private static func int(_ v: Any?) -> Int? {
        number(v).map { Int($0) }
    }

    private static func stripPrefix(_ name: String) -> String {
        name.hasPrefix(toolPrefix) ? String(name.dropFirst(toolPrefix.count)) : name
    }

    private static func compactJSON(_ object: [String: Any]) -> String {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]),
              let s = String(data: data, encoding: .utf8) else { return "{}" }
        return s
    }
}
