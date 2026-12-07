import Foundation

/// A tool result too long for the model's context is saved whole to a file; the model gets its start, its end and the
/// file's path (it reads the rest with read_file or search).
public enum ToolOutputSpill {
    /// Characters; results up to this are untouched.
    public static let limit = 30_000
    /// Characters kept from the start and from the end.
    public static let keep = 12_000
    /// Characters written to the file at most (head and tail halves beyond that, with a cut line).
    public static let hardCap = 8_000_000

    public static var defaultFolder: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("aistudio-tool-output", isDirectory: true)
    }

    public static func apply(_ output: ToolOutput, callID: String, folder: URL) -> ToolOutput {
        let text = output.text
        guard text.count > limit else { return output }
        let total = text.count
        let lines = text.reduce(into: 1) { if $1 == "\n" { $0 += 1 } }
        var o = output
        let head = cutHead(String(text.prefix(keep)))
        let tail = cutTail(String(text.suffix(keep)))
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appendingPathComponent(fileName(callID) + ".txt")
            var saved = text
            if total > hardCap {
                let half = hardCap / 2
                let n = total - hardCap
                saved = String(text.prefix(half)) + "\n[… \(n) characters cut …]\n" + String(text.suffix(half))
            }
            try saved.write(to: url, atomically: true, encoding: .utf8)
            let removed = total - head.count - tail.count
            o.text = head + "\n\n… [\(removed) characters, \(lines) lines, left out here. The whole output is saved in \(url.path): read it with read_file (offset and limit), or search it with search (path).] …\n\n" + tail
        } catch {
            let removed = total - head.count - tail.count
            o.text = head + "\n\n… [\(removed) characters left out; the whole output couldn't be saved: \(error.localizedDescription)] …\n\n" + tail
        }
        return o
    }

    static func fileName(_ callID: String) -> String {
        let ok = callID.unicodeScalars.filter { ($0.value < 128) && (CharacterSet.alphanumerics.contains($0) || $0 == "_" || $0 == "-") }
        let s = String(String.UnicodeScalarView(ok).prefix(64))
        return s.isEmpty ? UUID().uuidString : s
    }

    private static func cutHead(_ s: String) -> String {
        guard let i = s.lastIndex(of: "\n"), s.distance(from: s.startIndex, to: i) > keep / 2 else { return s }
        return String(s[..<i])
    }

    private static func cutTail(_ s: String) -> String {
        guard let i = s.firstIndex(of: "\n"), s.distance(from: s.startIndex, to: i) < keep / 2 else { return s }
        return String(s[s.index(after: i)...])
    }
}
