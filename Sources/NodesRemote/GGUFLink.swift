import Foundation

/// Links for GGUF files on this Mac, in the form the local GPU server takes:
/// `file:///abs/model.gguf[?mmproj=<percent-encoded abs path>]`.
package enum GGUFLink {
    /// file:// link for the local server: file:///abs/model.gguf[?mmproj=<percent-encoded abs path>]
    package static func make(model: URL, mmproj: URL?) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "?#%")
        let path = model.standardizedFileURL.path.addingPercentEncoding(withAllowedCharacters: allowed) ?? model.path
        var link = "file://" + path
        if let mmproj {
            var q = CharacterSet.alphanumerics
            q.insert(charactersIn: "-._~")
            let value = mmproj.standardizedFileURL.path.addingPercentEncoding(withAllowedCharacters: q) ?? mmproj.path
            link += "?mmproj=" + value
        }
        return link
    }

    /// The vision projector next to a model file, if exactly one `*mmproj*.gguf` sits in the same folder (or exactly one
    /// F16/BF16 one among several, as the server's gguf.mmproj prefers), else nil.
    package static func siblingProjector(of model: URL) -> URL? {
        let dir = model.deletingLastPathComponent()
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return nil }
        let found = names.filter {
            let l = $0.lowercased()
            return l.contains("mmproj") && l.hasSuffix(".gguf")
        }.sorted()
        if found.count == 1 { return dir.appendingPathComponent(found[0]) }
        let wide = found.filter { let l = $0.lowercased(); return l.contains("f16") || l.contains("bf16") }
        return wide.count == 1 ? dir.appendingPathComponent(wide[0]) : nil
    }
}
