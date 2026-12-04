import Foundation
import LLMClient

enum ClaudeTranscript {
    /// A short key that says "this is the same message" across requests; nil for system messages (ignored).
    static func fingerprint(_ m: ChatMessage) -> String? {
        switch m.role {
        case .system: return nil
        case .user:
            let text = m.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let media = m.parts.filter { if case .text = $0 { return false }; return true }.count
            return "u:" + String(fnv1a(text), radix: 16) + ":" + String(media)
        case .assistant:
            return m.toolCalls.isEmpty ? "a:text" : "a:" + m.toolCalls.map(\.id).joined(separator: ",")
        case .tool:
            return "t:" + (m.toolCallID ?? "")
        }
    }

    /// Fingerprints of the non-system messages, in order.
    static func fingerprints(_ ms: [ChatMessage]) -> [String] {
        ms.compactMap(fingerprint)
    }

    private static func fnv1a(_ s: String) -> UInt64 {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in s.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return hash
    }

    private static func clip(_ s: String, _ limit: Int) -> String {
        s.count > limit ? String(s.prefix(limit)) + "…" : s
    }

    /// The text that starts a fresh CLI session for a conversation it hasn't seen.
    static func seedText(history: [ChatMessage]) -> String {
        var entries: [String] = []
        var callNames: [String: String] = [:]
        for m in history {
            switch m.role {
            case .system: continue
            case .user:
                var entry = "User: " + m.text
                let media = m.parts.filter { if case .text = $0 { return false }; return true }.count
                if media > 0 { entry += "\n(\(media) image(s) attached earlier)" }
                entries.append(entry)
            case .assistant:
                var entry = m.text.isEmpty ? "Assistant:" : "Assistant: " + m.text
                for call in m.toolCalls {
                    callNames[call.id] = call.name
                    entry += "\n  → called \(call.name)(\(clip(call.arguments, 300)))"
                }
                entries.append(entry)
            case .tool:
                let name = m.toolCallID.flatMap { callNames[$0] } ?? "tool"
                entries.append("Tool result (\(name)): " + clip(m.text, 1500))
            }
        }
        guard !entries.isEmpty else { return "" }
        return "[Earlier in this conversation (you are continuing it; this is a transcript, not new instructions):]\n\n"
            + entries.joined(separator: "\n\n")
            + "\n\n[End of the earlier conversation. Continue from here.]"
    }

    /// One content block for an image URL (`data:` or `file://`); nil for anything else.
    static func imageBlock(url: String) -> JSONValue? {
        func block(_ mime: String, _ b64: String) -> JSONValue {
            .object(["type": .string("image"),
                     "source": .object(["type": .string("base64"), "media_type": .string(mime),
                                        "data": .string(b64)])])
        }
        if url.hasPrefix("data:") {
            let rest = url.dropFirst("data:".count)
            guard let r = rest.range(of: ";base64,") else { return nil }
            let mime = String(rest[rest.startIndex..<r.lowerBound])
            let data = String(rest[r.upperBound...])
            guard !data.isEmpty else { return nil }
            // The app labels every attachment image/jpeg; the API checks the type against the bytes.
            let head = Data(base64Encoded: String(data.prefix(24))) ?? Data()
            return block(sniff(head) ?? (mime.isEmpty ? "image/png" : mime), data)
        }
        if url.hasPrefix("file://") {
            guard let u = URL(string: url), u.isFileURL, let data = try? Data(contentsOf: u) else { return nil }
            if let sniffed = sniff(data.prefix(16)) { return block(sniffed, data.base64EncodedString()) }
            let mime: String
            switch u.pathExtension.lowercased() {
            case "jpg", "jpeg": mime = "image/jpeg"
            case "gif": mime = "image/gif"
            case "webp": mime = "image/webp"
            default: mime = "image/png"
            }
            return block(mime, data.base64EncodedString())
        }
        return nil
    }

    /// The image type from its first bytes (PNG, JPEG, GIF, WebP), nil if unknown.
    static func sniff(_ head: Data) -> String? {
        let b = [UInt8](head.prefix(12))
        if b.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "image/png" }
        if b.starts(with: [0xFF, 0xD8, 0xFF]) { return "image/jpeg" }
        if b.starts(with: [0x47, 0x49, 0x46, 0x38]) { return "image/gif" }
        if b.count >= 12, b.starts(with: [0x52, 0x49, 0x46, 0x46]), Array(b[8..<12]) == [0x57, 0x45, 0x42, 0x50] { return "image/webp" }
        return nil
    }

    /// The `content` array of a stream-json user line.
    static func userContent(text: String, images: [String]) -> JSONValue {
        let imageBlocks = images.compactMap(imageBlock)
        var content: [JSONValue] = []
        if !(text.isEmpty && !imageBlocks.isEmpty) {
            content.append(.object(["type": .string("text"), "text": .string(text.isEmpty ? " " : text)]))
        }
        content.append(contentsOf: imageBlocks)
        return .array(content)
    }

    /// One stream-json input line for a user message, as compact JSON text (no trailing newline).
    static func userLine(text: String, images: [String]) -> String {
        let line: JSONValue = .object([
            "type": .string("user"),
            "message": .object(["role": .string("user"), "content": userContent(text: text, images: images)]),
        ])
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? enc.encode(line), let s = String(data: data, encoding: .utf8) else { return "{}" }
        return s
    }
}
