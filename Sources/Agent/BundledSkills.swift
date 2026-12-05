import Foundation

/// Skills that ship inside the app: written to a folder the skill loader reads, so the model can load them like any other.
public enum BundledSkills {
    /// ~/Library/Application Support/AIStudio/bundled-skills
    public static var folder: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("AIStudio/bundled-skills", isDirectory: true)
    }

    /// Writes `<folder>/<name>/SKILL.md` for each skill, only when it is missing or its text differs. Deletes nothing.
    /// Returns the skills' folders.
    @discardableResult
    public static func install(_ skills: [(name: String, text: String)], into folder: URL = folder) -> [URL] {
        let fm = FileManager.default
        return skills.map { s in
            let dir = folder.appendingPathComponent(s.name, isDirectory: true)
            let file = dir.appendingPathComponent("SKILL.md")
            if let old = fm.contents(atPath: file.path), String(data: old, encoding: .utf8) == s.text { return dir }
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try? s.text.write(to: file, atomically: true, encoding: .utf8)
            return dir
        }
    }
}
