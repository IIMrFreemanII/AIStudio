import Foundation
import Testing
@testable import LLMClient

@Suite struct GGUFCopyTests {
    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try JSONDecoder().decode(T.self, from: Data(json.utf8))
    }

    @Test func planWithAllFields() throws {
        let p = try decode(GGUFCopyPlan.self, """
        {"possible": true, "reason": null, "note": "already 4-bit", "sourceBytes": 54000000000,
         "estimatedBytes": 21000000000, "cpuBytes": 0, "minutes": 21.9, "usd": 0.31, "quant": "Q4_K_M", "asIs": false}
        """)
        #expect(p.possible && p.asIs == false && p.quant == "Q4_K_M")
        #expect(p.estimatedBytes == 21_000_000_000 && p.minutes == 21.9 && p.usd == 0.31)
        #expect(p.note == "already 4-bit" && p.reason == nil)
    }

    @Test func planImpossibleWithOnlyTheRequiredField() throws {
        let p = try decode(GGUFCopyPlan.self, #"{"possible": false, "reason": "Edge0 packs can't be converted to GGUF"}"#)
        #expect(!p.possible && p.reason?.contains("Edge0") == true)
        #expect(p.usd == nil && p.asIs == nil && p.estimatedBytes == nil)
    }

    @Test func stateRunningAndDone() throws {
        let running = try decode(GGUFCopyState.self,
                                 #"{"state": "running", "phase": "Converting", "progress": 0.45, "error": null, "files": []}"#)
        #expect(running.state == "running" && running.phase == "Converting" && running.progress == 0.45 && running.files == [])
        let done = try decode(GGUFCopyState.self, """
        {"state": "done", "phase": null, "progress": null, "error": null, "usd": 0.3, "asIs": true,
         "files": [{"name": "m-Q4_K_M.gguf", "size": 123}, {"name": "mmproj-m-BF16.gguf", "size": 45}]}
        """)
        #expect(done.state == "done" && done.asIs == true && done.usd == 0.3)
        #expect(done.files == [GGUFCopyFile(name: "m-Q4_K_M.gguf", size: 123), GGUFCopyFile(name: "mmproj-m-BF16.gguf", size: 45)])
    }

    @Test func stateMinimalAndCancelling() throws {
        let s = try decode(GGUFCopyState.self, #"{"state": "cancelled", "cancelling": true}"#)
        #expect(s.state == "cancelled" && s.cancelling == true && s.files == nil && s.error == nil)
    }

    @Test func fileRequestEncodesSegmentsAndCarriesTheToken() {
        let client = LLMServerClient(baseURL: URL(string: "https://gpu.example.com/base")!, token: "tok")
        let r = client.ggufFileRequest("my model", name: "a b%c.gguf")
        #expect(r.url?.absoluteString == "https://gpu.example.com/base/v1/llm/models/my%20model/gguf/files/a%20b%25c.gguf")
        #expect(r.value(forHTTPHeaderField: "Authorization") == "Bearer tok")
    }
}
