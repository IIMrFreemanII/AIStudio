import Foundation

/// What can fold in a file: each bracket pair (`{}`, `[]`, `()`) that opens on one line and closes on a later one, its
/// range from the opener to the closer (so the closer's line stays shown), brackets inside strings and comments
/// skipped. Sorted by start, as an editor's gutter wants them. UTF-16 offsets.
public enum CodeFolding {
    /// `skip` are the highlighter's string and comment spans, sorted by location (`SyntaxHighlighter`'s order).
    public static func ranges(_ text: String, skip: [NSRange] = []) -> [Range<Int>] {
        let units = Array(text.utf16)
        var stack: [(unit: UInt16, offset: Int, line: Int)] = []
        var result: [Range<Int>] = []
        var line = 0
        var skipIndex = 0
        var i = 0
        while i < units.count {
            // Past every skipped span that ends here; inside one, jump to its end.
            while skipIndex < skip.count, NSMaxRange(skip[skipIndex]) <= i { skipIndex += 1 }
            if skipIndex < skip.count, skip[skipIndex].location <= i {
                let end = min(NSMaxRange(skip[skipIndex]), units.count)
                while i < end {
                    if units[i] == 10 { line += 1 }
                    i += 1
                }
                continue
            }
            let c = units[i]
            switch c {
            case 10:
                line += 1
            case 0x7B, 0x5B, 0x28:  // { [ (
                stack.append((c, i, line))
            case 0x7D, 0x5D, 0x29:  // } ] )
                let opener: UInt16 = c == 0x7D ? 0x7B : c == 0x5D ? 0x5B : 0x28
                // Unbalanced text: drop openers until the matching kind (or ignore a stray closer).
                if let index = stack.lastIndex(where: { $0.unit == opener }) {
                    let open = stack[index]
                    stack.removeSubrange(index...)
                    if line > open.line { result.append(open.offset ..< i) }
                }
            default:
                break
            }
            i += 1
        }
        return result.sorted { $0.lowerBound < $1.lowerBound }
    }
}
