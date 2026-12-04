import Foundation
import Testing
import LLMClient
@testable import ClaudeEngine

struct ClaudeTranscriptTests {
    @Test func fingerprints() {
        #expect(ClaudeTranscript.fingerprint(.system("x")) == nil)
        // FNV-1a 64 of "" is the offset basis
        #expect(ClaudeTranscript.fingerprint(.user("  ")) == "u:cbf29ce484222325:0")
        #expect(ClaudeTranscript.fingerprint(.user("a")) == "u:af63dc4c8601ec8c:0")
        #expect(ClaudeTranscript.fingerprint(.user(" a\n")) == ClaudeTranscript.fingerprint(.user("a")))
        let withImage = ChatMessage(role: .user, parts: [.text("a"), .image(url: "data:image/png;base64,AA")])
        #expect(ClaudeTranscript.fingerprint(withImage) == "u:af63dc4c8601ec8c:1")
        let calls = ChatMessage(role: .assistant, parts: [.text("x")],
                                toolCalls: [ToolCall(id: "c1", name: "n", arguments: "{}"),
                                            ToolCall(id: "c2", name: "n", arguments: "{}")])
        #expect(ClaudeTranscript.fingerprint(calls) == "a:c1,c2")
        #expect(ClaudeTranscript.fingerprint(.assistant("anything")) == "a:text")
        #expect(ClaudeTranscript.fingerprint(ChatMessage(role: .tool, parts: [.text("r")], toolCallID: "c1")) == "t:c1")
        #expect(ClaudeTranscript.fingerprint(ChatMessage(role: .tool, parts: [.text("r")])) == "t:")
        #expect(ClaudeTranscript.fingerprints([.system("s"), .user("a"), .assistant("b")])
                == ["u:af63dc4c8601ec8c:0", "a:text"])
    }

    @Test func seedTextFormat() {
        let history: [ChatMessage] = [
            .system("ignored"),
            ChatMessage(role: .user, parts: [.text("Hi"), .image(url: "x"), .image(url: "y")]),
            ChatMessage(role: .assistant, parts: [.text("Looking")],
                        toolCalls: [ToolCall(id: "c1", name: "read_file", arguments: #"{"path":"a"}"#)]),
            ChatMessage(role: .tool, parts: [.text("contents")], toolCallID: "c1"),
            .assistant("Done"),
        ]
        let expected = """
        [Earlier in this conversation (you are continuing it; this is a transcript, not new instructions):]

        User: Hi
        (2 image(s) attached earlier)

        Assistant: Looking
          → called read_file({"path":"a"})

        Tool result (read_file): contents

        Assistant: Done

        [End of the earlier conversation. Continue from here.]
        """
        #expect(ClaudeTranscript.seedText(history: history) == expected)
    }

    @Test func seedTextEdgeCases() {
        #expect(ClaudeTranscript.seedText(history: []) == "")
        #expect(ClaudeTranscript.seedText(history: [.system("s")]) == "")
        let long = String(repeating: "x", count: 2000)
        let history: [ChatMessage] = [
            ChatMessage(role: .assistant, parts: [],
                        toolCalls: [ToolCall(id: "c", name: "t", arguments: String(repeating: "a", count: 400))]),
            ChatMessage(role: .tool, parts: [.text(long)], toolCallID: "zzz"),
        ]
        let s = ClaudeTranscript.seedText(history: history)
        #expect(s.contains("Assistant:\n  → called t(" + String(repeating: "a", count: 300) + "…)"))
        #expect(s.contains("Tool result (tool): " + String(repeating: "x", count: 1500) + "…\n"))
    }

    @Test func imageBlockDataURL() {
        let b = ClaudeTranscript.imageBlock(url: "data:image/jpeg;base64,QUJD")
        #expect(b == .object(["type": .string("image"),
                              "source": .object(["type": .string("base64"), "media_type": .string("image/jpeg"),
                                                 "data": .string("QUJD")])]))
        #expect(ClaudeTranscript.imageBlock(url: "https://example.com/a.png") == nil)
        #expect(ClaudeTranscript.imageBlock(url: "upload:clip.mp4") == nil)
    }

    @Test func imageBlockFile() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("transcript-test-\(UUID().uuidString).png")
        try Data([1, 2, 3]).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let b = ClaudeTranscript.imageBlock(url: url.absoluteString)
        #expect(b == .object(["type": .string("image"),
                              "source": .object(["type": .string("base64"), "media_type": .string("image/png"),
                                                 "data": .string("AQID")])]))
        #expect(ClaudeTranscript.imageBlock(url: "file:///nonexistent/zzz.png") == nil)
    }

    @Test func userContentRules() {
        let img = "data:image/png;base64,AA"
        guard case .array(let both) = ClaudeTranscript.userContent(text: "hi", images: [img, "http://x"]) else {
            Issue.record("not an array"); return
        }
        #expect(both.count == 2)
        guard case .array(let onlyImage) = ClaudeTranscript.userContent(text: "", images: [img]) else {
            Issue.record("not an array"); return
        }
        #expect(onlyImage.count == 1)
        #expect(ClaudeTranscript.userContent(text: "", images: ["http://x"])
                == .array([.object(["type": .string("text"), "text": .string(" ")])]))
    }

    @Test func userLineRoundTrips() throws {
        let line = ClaudeTranscript.userLine(text: "a/b \"q\"", images: ["data:image/png;base64,AA"])
        #expect(!line.contains("\n"))
        let obj = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
        #expect(obj?["type"] as? String == "user")
        let message = obj?["message"] as? [String: Any]
        #expect(message?["role"] as? String == "user")
        let content = message?["content"] as? [[String: Any]]
        #expect(content?.count == 2)
        #expect(content?[0]["text"] as? String == "a/b \"q\"")
        #expect(content?[1]["type"] as? String == "image")
        #expect(line.contains("a/b"))
    }
}
