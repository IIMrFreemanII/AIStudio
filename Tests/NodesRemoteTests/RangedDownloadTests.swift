import Foundation
import Testing
@testable import NodesRemote

/// Serves `RangedStub.blob` with Range support (or without, or failing once), counting requests.
final class RangedStub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var blob = Data()
    nonisolated(unsafe) static var honorsRange = true
    nonisolated(unsafe) static var failuresLeft = 0
    nonisolated(unsafe) static var requests: [String] = []
    nonisolated(unsafe) static var slowChunks = false
    static let lock = NSLock()

    static func reset(_ blob: Data) {
        lock.lock(); defer { lock.unlock() }
        self.blob = blob; honorsRange = true; failuresLeft = 0; requests = []; slowChunks = false
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        Self.lock.lock()
        let range = request.value(forHTTPHeaderField: "Range")
        Self.requests.append(range ?? "none")
        let fail = Self.failuresLeft > 0
        if fail { Self.failuresLeft -= 1 }
        let blob = Self.blob, honors = Self.honorsRange
        Self.lock.unlock()
        let url = request.url!
        if fail {
            let r = HTTPURLResponse(url: url, statusCode: 503, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: r, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        var lower = 0, upper = blob.count - 1
        if honors, let range, range.hasPrefix("bytes=") {
            let parts = range.dropFirst(6).split(separator: "-").compactMap { Int($0) }
            lower = parts[0]; upper = min(parts[1], blob.count - 1)
            let r = HTTPURLResponse(url: url, statusCode: 206, httpVersion: nil, headerFields: [
                "Content-Range": "bytes \(lower)-\(upper)/\(blob.count)", "Content-Length": "\(upper - lower + 1)"])!
            client?.urlProtocol(self, didReceive: r, cacheStoragePolicy: .notAllowed)
        } else {
            let r = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Length": "\(blob.count)"])!
            client?.urlProtocol(self, didReceive: r, cacheStoragePolicy: .notAllowed)
        }
        client?.urlProtocol(self, didLoad: blob.subdata(in: lower..<(upper + 1)))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@Suite(.serialized) struct RangedDownloadTests {
    static let size = 10_000_000
    static let mb: Int64 = 1_000_000

    static func blob() -> Data {
        var g = SystemRandomNumberGenerator()
        return Data((0..<size).map { _ in UInt8.random(in: 0...255, using: &g) })
    }

    static var session: URLSession {
        let c = URLSessionConfiguration.ephemeral
        c.protocolClasses = [RangedStub.self]
        return URLSession(configuration: c)
    }

    static func folder() -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("ranged-\(UUID().uuidString.prefix(8))")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    func download(_ dest: URL, chunk: Int64 = RangedDownloadTests.mb, retries: Int = 5) -> RangedDownload {
        RangedDownload(request: URLRequest(url: URL(string: "http://stub.test/f.gguf")!), expectedSize: Int64(Self.size),
                       destination: dest, chunk: chunk, session: Self.session, retries: retries, backoff: 0.01)
    }

    @Test func downloadsInChunks() async throws {
        let blob = Self.blob(); RangedStub.reset(blob)
        let dir = Self.folder(); defer { try? FileManager.default.removeItem(at: dir) }
        let dest = dir.appendingPathComponent("f.gguf")
        nonisolated(unsafe) var last: (Int64, Int64) = (0, 0)
        try await download(dest).run { last = ($0, $1) }
        #expect(try Data(contentsOf: dest) == blob)
        #expect(!FileManager.default.fileExists(atPath: dest.appendingPathExtension("part").path))
        #expect(RangedStub.requests.count == 10)
        #expect(last == (Int64(Self.size), Int64(Self.size)))
        // Complete already: no request at all.
        RangedStub.requests = []
        try await download(dest).run { _, _ in }
        #expect(RangedStub.requests.isEmpty)
    }

    @Test func resumesFromThePartFile() async throws {
        let blob = Self.blob(); RangedStub.reset(blob)
        let dir = Self.folder(); defer { try? FileManager.default.removeItem(at: dir) }
        let dest = dir.appendingPathComponent("f.gguf")
        try blob.prefix(3_500_000).write(to: dest.appendingPathExtension("part"))
        try await download(dest).run { _, _ in }
        #expect(try Data(contentsOf: dest) == blob)
        #expect(RangedStub.requests.first == "bytes=3500000-4499999")
        #expect(RangedStub.requests.count == 7)
    }

    @Test func retriesAChunkThatFailsOnce() async throws {
        let blob = Self.blob(); RangedStub.reset(blob)
        RangedStub.failuresLeft = 1
        let dir = Self.folder(); defer { try? FileManager.default.removeItem(at: dir) }
        let dest = dir.appendingPathComponent("f.gguf")
        try await download(dest).run { _, _ in }
        #expect(try Data(contentsOf: dest) == blob)
        #expect(RangedStub.requests.count == 11)
    }

    @Test func givesUpAfterTheRetries() async throws {
        RangedStub.reset(Self.blob())
        RangedStub.failuresLeft = 100
        let dir = Self.folder(); defer { try? FileManager.default.removeItem(at: dir) }
        let dest = dir.appendingPathComponent("f.gguf")
        await #expect(throws: (any Error).self) { try await self.download(dest, retries: 2).run { _, _ in } }
        #expect(RangedStub.requests.count == 3)
        #expect(!FileManager.default.fileExists(atPath: dest.path))
    }

    @Test func serverIgnoringRangeAfterTheStartThrows() async throws {
        let blob = Self.blob(); RangedStub.reset(blob)
        RangedStub.honorsRange = false
        let dir = Self.folder(); defer { try? FileManager.default.removeItem(at: dir) }
        let dest = dir.appendingPathComponent("f.gguf")
        try blob.prefix(2_000_000).write(to: dest.appendingPathExtension("part"))
        await #expect(throws: (any Error).self) { try await self.download(dest).run { _, _ in } }
        #expect(!FileManager.default.fileExists(atPath: dest.path))
    }

    @Test func serverIgnoringRangeAtTheStartMayDeliverTheWholeFile() async throws {
        let blob = Self.blob(); RangedStub.reset(blob)
        RangedStub.honorsRange = false
        let dir = Self.folder(); defer { try? FileManager.default.removeItem(at: dir) }
        let dest = dir.appendingPathComponent("f.gguf")
        try await download(dest).run { _, _ in }
        #expect(try Data(contentsOf: dest) == blob)
        #expect(RangedStub.requests.count == 1)
    }

    @Test func cancellationKeepsThePartFile() async throws {
        let blob = Self.blob(); RangedStub.reset(blob)
        let dir = Self.folder(); defer { try? FileManager.default.removeItem(at: dir) }
        let dest = dir.appendingPathComponent("f.gguf")
        let d = download(dest)
        let task = Task { try await d.run { _, _ in } }
        task.cancel()  // before the first chunk can finish
        let result = await task.result
        if case .success = result { return }  // it won the race: nothing to check
        #expect(FileManager.default.fileExists(atPath: dest.appendingPathExtension("part").path))
        #expect(!FileManager.default.fileExists(atPath: dest.path))
        // A later run resumes and completes.
        try await download(dest).run { _, _ in }
        #expect(try Data(contentsOf: dest) == blob)
    }
}
