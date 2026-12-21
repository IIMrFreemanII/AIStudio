import AIStudioLibrary
import AppKit
import CodeEditing

// What a chat's Markdown links to: inline Markdown with links to a coding chat's project files, and what a chat's
// paths resolve against. The chat draws Markdown with MetalGraphics' `MarkdownText` (MGChat); the SwiftUI
// `MarkdownView` and its block views went with the last SwiftUI that drew them (docs/metalgraphics-migration-plan.md,
// phase 5.11).

/// Inline Markdown (emphasis, code spans, links); falls back to the plain text. With a project's files, code spans,
/// relative links and bare paths in the text naming one of them (`Sources/a.swift`, `a.swift:42`) link to it
/// (`ChatLinks`).
package func inlineMarkdown(_ s: String, files: ProjectFileIndex? = nil) -> AttributedString {
    let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace,
                                                          failurePolicy: .returnPartiallyParsedIfPossible)
    var a = (try? AttributedString(markdown: s, options: options)) ?? AttributedString(s)
    var bare: [(Range<AttributedString.Index>, URL)] = []
    for run in a.runs {
        let code = run.inlinePresentationIntent?.contains(.code) == true
        guard let files else { continue }
        if let link = run.link {
            // A relative link (`[the view](Sources/View.swift)`): to the project file.
            if link.scheme == nil, let hit = ChatLinks.resolve(link.relativeString.removingPercentEncoding ?? link.relativeString, in: files) {
                a[run.range].link = ChatLinks.url(path: hit.path, line: hit.line)
            }
        } else if code, let hit = ChatLinks.resolve(String(a[run.range].characters), in: files) {
            a[run.range].link = ChatLinks.url(path: hit.path, line: hit.line)
        } else if !code {
            // Small models rarely put paths in backticks: "the bug is in src/greet.py" links too.
            let text = String(a[run.range].characters)
            for (r, url) in ChatLinks.barePaths(in: text, files: files) {
                let lo = a.characters.index(run.range.lowerBound, offsetBy: text.distance(from: text.startIndex, to: r.lowerBound))
                let hi = a.characters.index(lo, offsetBy: text.distance(from: r.lowerBound, to: r.upperBound))
                bare.append((lo..<hi, url))
            }
        }
    }
    for (r, url) in bare { a[r].link = url }
    return a
}

/// What a chat's Markdown resolves paths against: the coding chat's project files (links to them), its folder
/// (relative images), the chat's files folder (attachments).
package struct ChatFilesContext {
    var index: ProjectFileIndex?
    var folder: URL?
    var root: URL?

    package init(index: ProjectFileIndex? = nil, folder: URL? = nil, root: URL? = nil) {
        self.index = index; self.folder = folder; self.root = root
    }

    /// An image's or video's `src`: a web URL, a file URL, an absolute path, or a path relative to the project (else
    /// the chat's folder).
    package func resolve(_ src: String) -> URL? {
        if let u = URL(string: src), let scheme = u.scheme?.lowercased() {
            return ["http", "https", "file"].contains(scheme) ? u : nil
        }
        let p = src.removingPercentEncoding ?? src
        if p.hasPrefix("/") { return URL(fileURLWithPath: p) }
        if p.hasPrefix("~/") { return URL(fileURLWithPath: (p as NSString).expandingTildeInPath) }
        if let root { return root.appendingPathComponent(p.hasPrefix("./") ? String(p.dropFirst(2)) : p) }
        return folder?.appendingPathComponent(p)
    }
}
