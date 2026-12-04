import Foundation
import Testing
import LLMClient
@testable import ClaudeEngine

struct StreamDecoderTests {
    private func decodeAll(_ lines: [String]) -> [CLIEvent] {
        var d = StreamDecoder()
        return lines.flatMap { d.decode($0) }
    }

    private func ev(_ json: String) -> String {
        #"{"type":"stream_event","event":"# + json + #","session_id":"s","parent_tool_use_id":null}"#
    }

    @Test func fullPartialSequence() {
        let lines = [
            ev(#"{"type":"message_start","message":{"usage":{"input_tokens":10,"cache_read_input_tokens":200,"cache_creation_input_tokens":null,"output_tokens":1}}}"#),
            ev(#"{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}"#),
            ev(#"{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Hel"}}"#),
            ev(#"{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"lo"}}"#),
            ev(#"{"type":"content_block_stop","index":0}"#),
            ev(#"{"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"toolu_1","name":"mcp__aistudio__read_file","input":{}}}"#),
            ev(#"{"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{\"path\":"}}"#),
            ev(#"{"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"\"a.txt\"}"}}"#),
            ev(#"{"type":"content_block_stop","index":1}"#),
            ev(#"{"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":42}}"#),
            ev(#"{"type":"message_stop"}"#),
            // the full message that follows partial messages is ignored
            #"{"type":"assistant","message":{"content":[{"type":"text","text":"Hello"}],"stop_reason":"tool_use"}}"#,
        ]
        let events = decodeAll(lines)
        #expect(events == [
            .content("Hel"), .content("lo"),
            .toolCall(id: "toolu_1", name: "read_file", arguments: #"{"path":"a.txt"}"#),
            .messageEnd(stopReason: "tool_use", promptTokens: 210, completionTokens: 42),
        ])
    }

    @Test func toolUseWithEmptyBufferUsesStartInput() {
        let events = decodeAll([
            ev(#"{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"t","name":"mcp__aistudio__x","input":{"b":1,"a":"/"}}}"#),
            ev(#"{"type":"content_block_stop","index":0}"#),
            ev(#"{"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"u","name":"other","input":{}}}"#),
            ev(#"{"type":"content_block_stop","index":1}"#),
        ])
        #expect(events == [
            .toolCall(id: "t", name: "x", arguments: #"{"a":"/","b":1}"#),
            .toolCall(id: "u", name: "other", arguments: "{}"),
        ])
    }

    @Test func thinkingAndDefaultStopReason() {
        let events = decodeAll([
            ev(#"{"type":"message_start","message":{"usage":{}}}"#),
            ev(#"{"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":""}}"#),
            ev(#"{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"hmm"}}"#),
            ev(#"{"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"x"}}"#),
            ev(#"{"type":"message_stop"}"#),
        ])
        #expect(events == [.reasoning("hmm"), .messageEnd(stopReason: "end_turn", promptTokens: nil, completionTokens: nil)])
    }

    @Test func initLine() {
        let events = decodeAll([#"{"type":"system","subtype":"init","session_id":"abc","tools":["mcp__aistudio__read_file","Bash"]}"#])
        #expect(events == [.initialized(sessionID: "abc", tools: ["mcp__aistudio__read_file", "Bash"])])
    }

    @Test func retryCompactAndOtherSystem() {
        #expect(decodeAll([#"{"type":"system","subtype":"api_retry","attempt":2,"error_status":401}"#])
                == [.retrying(attempt: 2, status: 401)])
        #expect(decodeAll([#"{"type":"system","subtype":"api_retry","attempt":1,"error_status":null}"#])
                == [.retrying(attempt: 1, status: nil)])
        #expect(decodeAll([#"{"type":"system","subtype":"compact_boundary"}"#]) == [.compacted])
        #expect(decodeAll([#"{"type":"system","subtype":"status"}"#]).isEmpty)
    }

    @Test func apiErrorAssistantLine() {
        let line = #"{"type":"assistant","message":{"content":[{"type":"text","text":"Please log in"}]},"error":"authentication_failed","is_api_error_message":true}"#
        #expect(decodeAll([line]) == [.apiError(text: "Please log in", code: "authentication_failed")])
        let noText = #"{"type":"assistant","message":{"content":[]},"error":"rate_limit"}"#
        #expect(decodeAll([noText]) == [.apiError(text: "rate_limit", code: "rate_limit")])
    }

    @Test func nonPartialAssistantFallback() {
        let line = #"{"type":"assistant","message":{"content":[{"type":"thinking","thinking":"t"},{"type":"text","text":"Hi"},{"type":"tool_use","id":"c1","name":"mcp__aistudio__ls","input":{"path":"/tmp"}}],"stop_reason":"tool_use","usage":{"input_tokens":5,"cache_creation_input_tokens":7,"output_tokens":9}}}"#
        #expect(decodeAll([line]) == [
            .reasoning("t"), .content("Hi"),
            .toolCall(id: "c1", name: "ls", arguments: #"{"path":"/tmp"}"#),
            .messageEnd(stopReason: "tool_use", promptTokens: 12, completionTokens: 9),
        ])
    }

    @Test func rateLimitEvent() {
        let s = #"{"type":"rate_limit_event","rate_limit_info":{"status":"allowed_warning","resetsAt":1733338800}}"#
        #expect(decodeAll([s]) == [.rateLimit(ClaudeLimit(status: "allowed_warning", resetsAt: Date(timeIntervalSince1970: 1733338800)))])
        let ms = #"{"type":"rate_limit_event","rate_limit_info":{"status":"rejected","resetsAt":1733338800000}}"#
        #expect(decodeAll([ms]) == [.rateLimit(ClaudeLimit(status: "rejected", resetsAt: Date(timeIntervalSince1970: 1733338800)))])
        let none = #"{"type":"rate_limit_event","rate_limit_info":{"status":"allowed"}}"#
        #expect(decodeAll([none]) == [.rateLimit(ClaudeLimit(status: "allowed"))])
        // The shape the real CLI sent (2026-12-04): the window and how much of it is used.
        let real = #"{"type":"rate_limit_event","rate_limit_info":{"status":"allowed_warning","resetsAt":1796590800,"rateLimitType":"seven_day","utilization":0.88,"isUsingOverage":false,"surpassedThreshold":0.75,"unifiedWindows":{"five_hour":{"utilization":0.28,"resetsAt":1796416800},"seven_day":{"utilization":0.88,"resetsAt":1796590800}}},"uuid":"u","session_id":"s"}"#
        #expect(decodeAll([real]) == [.rateLimit(ClaudeLimit(status: "allowed_warning", resetsAt: Date(timeIntervalSince1970: 1796590800),
                                                             window: "seven_day", used: 0.88))])
    }

    @Test func limitNotice() {
        let now = Date(timeIntervalSince1970: 1_796_400_000)
        let weekly = ClaudeLimit(status: "allowed_warning", resetsAt: now.addingTimeInterval(2 * 86400), window: "seven_day", used: 0.88)
        let text = weekly.notice(now: now)
        #expect(text?.hasPrefix("Claude's weekly limit is 88% used. It resets ") == true)
        #expect(text?.contains(" at ") == false)  // days away: the weekday, not "at"
        let soon = ClaudeLimit(status: "rejected", resetsAt: now.addingTimeInterval(3600), window: "five_hour")
        #expect(soon.notice(now: now)?.hasPrefix("Claude's 5-hour limit is reached. It resets at ") == true)
        #expect(ClaudeLimit(status: "allowed_warning").notice(now: now) == "Claude's usage limit is nearly used.")
        #expect(ClaudeLimit(status: "allowed", window: "seven_day", used: 0.4).notice(now: now) == nil)
    }

    @Test func resultUsageLimit() {
        let line = #"{"type":"result","subtype":"success","is_error":true,"result":"Claude AI usage limit reached|1733338800"}"#
        #expect(decodeAll([line]) == [
            .turnEnd(isError: true, text: "Claude AI usage limit reached|1733338800", isUsageLimit: true,
                     resetsAt: Date(timeIntervalSince1970: 1733338800)),
        ])
    }

    @Test func resultPlain() {
        #expect(decodeAll([#"{"type":"result","subtype":"success","is_error":false,"result":"done"}"#])
                == [.turnEnd(isError: false, text: "done", isUsageLimit: false, resetsAt: nil)])
        #expect(decodeAll([#"{"type":"result","subtype":"error_max_turns"}"#])
                == [.turnEnd(isError: true, text: nil, isUsageLimit: false, resetsAt: nil)])
    }

    @Test func ignoredLines() {
        #expect(decodeAll(["", "   ", "not json", "[1,2]", #"{"type":"user","message":{}}"#,
                           #"{"type":"control_response"}"#, #"{"type":"weird"}"#, #"{"no":"type"}"#]).isEmpty)
    }
}
