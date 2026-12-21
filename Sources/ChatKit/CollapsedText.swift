import Foundation
import LLMClient

/// The first lines of a long text, shown collapsed (a plan, a long message). Only the preview is laid out, so a long
/// text doesn't slow the chat down; the text is scanned once for its line count, never split whole.
package enum CollapsedText {
    package struct Preview {
        /// The lines shown.
        package var text: String
        /// The text's lines in all, and how many aren't shown.
        package var lines: Int
        package var hidden: Int
    }

    /// Nil when the text is short enough to show whole: no more than `overLines` lines and `overChars` characters
    /// (UTF-16 units, cheap to count). Otherwise its first `showLines` lines, at most `showChars` characters, cut at a
    /// word, without a heading or blank line at the end.
    static func of(_ text: String, overLines: Int, overChars: Int, showLines: Int, showChars: Int) -> Preview? {
        let lines = lineCount(text)
        guard lines > overLines || text.utf16.count > overChars else { return nil }
        var shown: [Substring] = []
        var chars = 0
        var rest = text[...]
        while shown.count < showLines, !rest.isEmpty {
            let end = rest.firstIndex(of: "\n") ?? rest.endIndex
            let l = rest[..<end]
            rest = end < rest.endIndex ? rest[rest.index(after: end)...] : rest[rest.endIndex...]
            if chars + l.utf16.count > showChars {
                // A very long line (one huge paragraph): its start, cut at a word.
                let head = l.prefix(max(0, showChars - chars))
                let cut = head.lastIndex(of: " ").map { head[..<$0] } ?? head
                if !cut.isEmpty { shown.append(Substring(cut + "…")) }
                break
            }
            shown.append(l)
            chars += l.utf16.count + 1
        }
        // Not cut right after a heading: it would end the preview with a title and nothing under it.
        while let last = shown.last, shown.count > 1,
              last.trimmingCharacters(in: .whitespaces).hasPrefix("#") || last.trimmingCharacters(in: .whitespaces).isEmpty {
            shown.removeLast()
        }
        return Preview(text: shown.joined(separator: "\n"), lines: lines, hidden: max(0, lines - shown.count))
    }

    /// A long message you sent: collapsed above 12 lines or 1,200 characters, about 8 lines shown.
    package static func message(_ text: String) -> Preview? {
        of(text, overLines: 12, overChars: 1200, showLines: 8, showChars: 900)
    }

    /// The most of a message laid out inline when it's opened; the rest is in the full-window viewer.
    static let inlineLimit = 20_000

    static func lineCount(_ text: String) -> Int {
        var n = 1
        for b in text.utf8 where b == 10 { n += 1 }
        return n
    }

    /// "270 KB", for a footer.
    static func size(_ text: String) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(text.utf8.count), countStyle: .file)
    }
}
