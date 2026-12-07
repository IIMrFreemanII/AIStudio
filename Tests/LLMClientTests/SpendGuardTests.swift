import Foundation
import Testing
import AIStudioProtocol

@Suite(.serialized) struct SpendGuardTests {
    @Test func loopbackIsAllowedWhenOn() throws {
        for s in ["http://127.0.0.1:8189/v1/info", "http://localhost:8080/x", "http://[::1]:8189/v1/jobs", "http://LOCALHOST/x"] {
            try SpendGuard.check(URL(string: s)!, localOnly: true)
        }
    }

    @Test func remoteIsBlockedWhenOn() {
        for s in ["https://example--gpu.modal.run/v1/jobs", "http://192.168.1.5:8189/", "http://127.0.0.1.evil.com/"] {
            #expect(throws: SpendGuardError.self) { try SpendGuard.check(URL(string: s)!, localOnly: true) }
        }
        let message = SpendGuardError(host: "x.modal.run").errorDescription ?? ""
        #expect(message == "Paid runs are off during this evaluation (blocked a request to x.modal.run).")
    }

    @Test func everythingIsAllowedWhenOff() throws {
        try SpendGuard.check(URL(string: "https://example--gpu.modal.run/v1/jobs")!, localOnly: false)
        try SpendGuard.check(URL(string: "http://127.0.0.1:8189/")!, localOnly: false)
        #expect(SpendGuard.localOnly == false)  // the shared switch is off in tests
    }
}
