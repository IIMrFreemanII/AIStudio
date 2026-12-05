import Foundation
import Testing
@testable import NodesRemote

@Suite struct GGUFLinkTests {
    @Test func linkWithSpaces() {
        let m = URL(fileURLWithPath: "/Users/me/My Models/Qwen 4-Q4_K_M.gguf")
        #expect(GGUFLink.make(model: m, mmproj: nil) == "file:///Users/me/My%20Models/Qwen%204-Q4_K_M.gguf")
        let p = URL(fileURLWithPath: "/Users/me/My Models/mmproj F16.gguf")
        let link = GGUFLink.make(model: m, mmproj: p)
        #expect(link == "file:///Users/me/My%20Models/Qwen%204-Q4_K_M.gguf?mmproj=%2FUsers%2Fme%2FMy%20Models%2Fmmproj%20F16.gguf")
        let comps = URLComponents(string: link)
        #expect(comps?.path == "/Users/me/My Models/Qwen 4-Q4_K_M.gguf")
        #expect(comps?.queryItems?.first?.value == "/Users/me/My Models/mmproj F16.gguf")
    }

    @Test func siblingProjector() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("gguf-link-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        func touch(_ n: String) { FileManager.default.createFile(atPath: dir.appendingPathComponent(n).path, contents: Data()) }
        let model = dir.appendingPathComponent("m-Q4.gguf")
        touch("m-Q4.gguf")
        #expect(GGUFLink.siblingProjector(of: model) == nil)
        touch("mmproj-Q8_0.gguf")
        #expect(GGUFLink.siblingProjector(of: model)?.lastPathComponent == "mmproj-Q8_0.gguf")
        touch("mmproj-other.gguf")
        #expect(GGUFLink.siblingProjector(of: model) == nil)  // ambiguous, none F16/BF16
        touch("mmproj-F16.gguf")
        #expect(GGUFLink.siblingProjector(of: model)?.lastPathComponent == "mmproj-F16.gguf")
    }
}
