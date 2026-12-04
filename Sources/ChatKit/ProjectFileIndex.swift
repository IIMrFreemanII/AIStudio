import AppKit
import Foundation
import UniformTypeIdentifiers

/// A project's files for resolving paths in text: by path, and by file name.
package struct ProjectFileIndex: Equatable, Sendable {
    package let root: String
    package let paths: Set<String>
    package let byName: [String: [String]]
    /// Changes with the files (part of the key replies' parsed Markdown is cached under).
    package let stamp: Int

    package init(root: String, paths: Set<String>) {
        self.root = root
        self.paths = paths
        stamp = paths.hashValue ^ root.hashValue
        var names: [String: [String]] = [:]
        for p in paths { names[(p as NSString).lastPathComponent, default: []].append(p) }
        byName = names
    }

    /// The project files an "@word" in the composer may mean, best first: the name starts with it, then the name
    /// contains it, then the path does, then the path has its letters in order. Shorter paths first among equals; with
    /// nothing typed yet, the shortest paths.
    package func matches(_ query: String, limit: Int = 8) -> [String] {
        let q = query.lowercased()
        func subsequence(_ text: String) -> Bool {
            var it = q.makeIterator()
            var want = it.next()
            for c in text where c == want { want = it.next() }
            return want == nil
        }
        var scored: [(score: Int, path: String)] = []
        for p in paths {
            let lower = p.lowercased()
            let name = (lower as NSString).lastPathComponent
            let score: Int
            if q.isEmpty || name.hasPrefix(q) { score = 0 }
            else if name.contains(q) { score = 1 }
            else if lower.contains(q) { score = 2 }
            else if subsequence(lower) { score = 3 }
            else { continue }
            scored.append((score, p))
        }
        return scored.sorted {
            ($0.score, $0.path.count, $0.path) < ($1.score, $1.path.count, $1.path)
        }.prefix(limit).map(\.path)
    }
}

/// Icons for files by kind, cached by extension (the explorer asks for one per row).
@MainActor package enum FileIcons {
    private static var cache: [String: NSImage] = [:]

    package static func icon(for path: String, folder: Bool = false) -> NSImage {
        let ext = folder ? "/" : (path as NSString).pathExtension.lowercased()
        if let i = cache[ext] { return i }
        let type: UTType = folder ? .folder : (UTType(filenameExtension: ext) ?? .data)
        let i = NSWorkspace.shared.icon(for: type)
        cache[ext] = i
        return i
    }
}

/// Links to project files in a chat's text: `aistudio-file://open?path=Sources/a.swift&line=42`.
package enum ChatLinks {
    package static let scheme = "aistudio-file"

    package static func url(path: String, line: Int?) -> URL? {
        var c = URLComponents()
        c.scheme = scheme
        c.host = "open"
        c.queryItems = [URLQueryItem(name: "path", value: path)] + (line.map { [URLQueryItem(name: "line", value: "\($0)")] } ?? [])
        return c.url
    }

    private static let pathLike = try! NSRegularExpression(pattern: #"(?<![\w/.-])[\w./-]*\w\.[A-Za-z0-9]+(?::\d+)?"#)

    /// Paths in plain text (`src/greet.py`, `README.md`, `a.swift:42`) that name one of the project's files, with
    /// their links.
    package static func barePaths(in text: String, files: ProjectFileIndex) -> [(Range<String.Index>, URL)] {
        guard text.contains(".") else { return [] }
        let ns = text as NSString
        return pathLike.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap { m in
            guard let r = Range(m.range, in: text), let hit = resolve(String(text[r]), in: files),
                  let url = url(path: hit.path, line: hit.line) else { return nil }
            return (r, url)
        }
    }

    /// `Sources/a.swift`, `a.swift:42`, `./x.md:3:5`, `a.swift#L42` as a path and a line, when the path is one of the
    /// project's files (or the file name of exactly one of them).
    package static func resolve(_ text: String, in files: ProjectFileIndex) -> (path: String, line: Int?)? {
        var s = text.trimmingCharacters(in: .whitespaces)
        guard !s.isEmpty, s.count < 300, !s.contains(" "), !s.contains("://") else { return nil }
        if s.hasPrefix("./") { s = String(s.dropFirst(2)) }
        var line: Int?
        if let r = s.range(of: "#L"), let n = Int(s[r.upperBound...].prefix { $0.isNumber }) {
            line = n
            s = String(s[..<r.lowerBound])
        }
        let parts = s.split(separator: ":", omittingEmptySubsequences: false)
        if parts.count >= 2, let n = Int(parts[1]) {
            line = n
            s = String(parts[0])
        }
        if files.paths.contains(s) { return (s, line) }
        if !s.contains("/"), let only = files.byName[s], only.count == 1 { return (only[0], line) }
        // An absolute path inside the project.
        if s.hasPrefix(files.root + "/") {
            let rel = String(s.dropFirst(files.root.count + 1))
            if files.paths.contains(rel) { return (rel, line) }
        }
        return nil
    }
}
