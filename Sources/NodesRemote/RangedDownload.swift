import AIStudioProtocol
import Foundation

/// A big file downloaded in `Range` chunks into `<destination>.part`, resumable after a quit, a cancel or a dropped
/// connection (the next run continues from the `.part` file's size). Used for the GGUF copies of "Make Mac Copy".
package struct RangedDownload: Sendable {
    package struct Failure: LocalizedError {
        package let message: String
        /// Retrying can't help (a refusal, a server that ignores Range).
        package var isFinal = false
        package init(message: String, isFinal: Bool = false) { self.message = message; self.isFinal = isFinal }
        package var errorDescription: String? { message }
    }

    let request: URLRequest
    let expectedSize: Int64
    let destination: URL
    let chunk: Int64
    let session: URLSession
    let retries: Int
    /// Seconds before the first retry; each next one waits twice as long.
    let backoff: Double

    package init(request: URLRequest, expectedSize: Int64, destination: URL, chunk: Int64 = 256 << 20,
                 session: URLSession = .shared, retries: Int = 5, backoff: Double = 1) {
        self.request = request
        self.expectedSize = expectedSize
        self.destination = destination
        self.chunk = max(1, chunk)
        self.session = session
        self.retries = retries
        self.backoff = backoff
    }

    package var partURL: URL { destination.appendingPathExtension("part") }

    private static let bufferSize = 8 << 20
    private static let progressStep: Int64 = 8 << 20

    /// Downloads into `destination + ".part"` in `chunk`-byte Range requests, resuming from the .part file's size, and
    /// renames it to `destination` when it is complete. `progress(bytesDone, total)` runs after each 8 MiB written.
    package func run(progress: @Sendable (Int64, Int64) -> Void) async throws {
        let fm = FileManager.default
        if let size = (try? fm.attributesOfItem(atPath: destination.path))?[.size] as? Int64, size == expectedSize {
            return
        }
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let part = partURL
        if !fm.fileExists(atPath: part.path) { fm.createFile(atPath: part.path, contents: nil) }
        let handle = try FileHandle(forUpdating: part)
        defer { try? handle.close() }
        var done = Int64(try handle.seekToEnd())
        if done > expectedSize {
            try handle.truncate(atOffset: 0)
            done = 0
        }
        var reported = done
        if done > 0 { progress(done, expectedSize) }

        while done < expectedSize {
            try Task.checkCancellation()
            let end = min(done + chunk, expectedSize) - 1
            var attempt = 0
            while true {
                do {
                    done = try await fetch(from: done, to: end, handle: handle) { written in
                        if written - reported >= Self.progressStep {
                            reported = written
                            progress(written, expectedSize)
                        }
                    }
                    break
                } catch let error as Failure where error.isFinal {
                    throw error
                } catch is CancellationError {
                    throw CancellationError()
                } catch let error as URLError where error.code == .cancelled {
                    throw CancellationError()
                } catch {
                    // A chunk is appended only once it arrived whole: the next attempt fetches it again.
                    done = Int64(try handle.seekToEnd())
                    if Task.isCancelled { throw CancellationError() }
                    attempt += 1
                    if attempt > retries { throw error }
                    try await Task.sleep(nanoseconds: UInt64(backoff * pow(2, Double(attempt - 1)) * 1e9))
                    if done > end { break }  // the failed attempt had in fact got the whole chunk
                }
            }
        }
        progress(done, expectedSize)
        try handle.synchronize()
        guard done == expectedSize else { throw Failure(message: "Downloaded \(done) of \(expectedSize) bytes", isFinal: true) }
        if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
        try fm.moveItem(at: part, to: destination)
    }

    /// One Range request for bytes `start...end`, written to `handle` at `start`. Returns the new size of the part file.
    private func fetch(from start: Int64, to end: Int64, handle: FileHandle,
                       written report: (Int64) -> Void) async throws -> Int64 {
        if let url = request.url {
            do { try SpendGuard.check(url) } catch { throw Failure(message: error.localizedDescription, isFinal: true) }
        }
        var r = request
        r.httpMethod = "GET"
        r.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
        let (file, response) = try await session.download(for: r)
        defer { try? FileManager.default.removeItem(at: file) }
        guard let http = response as? HTTPURLResponse else { throw Failure(message: "No HTTP answer", isFinal: false) }
        var last = end
        switch http.statusCode {
        case 206:
            if let range = http.value(forHTTPHeaderField: "Content-Range"), let first = Self.rangeStart(range), first != start {
                throw Failure(message: "The server answered bytes from \(first), not \(start)", isFinal: false)
            }
        case 200:
            // The server ignored Range: fine only when this chunk starts at 0 and the answer is the whole file.
            guard start == 0, http.expectedContentLength == expectedSize else {
                throw Failure(message: "The server ignores Range requests", isFinal: true)
            }
            last = expectedSize - 1
        case 408, 429, 500...599:
            throw Failure(message: "HTTP \(http.statusCode)", isFinal: false)
        default:
            throw Failure(message: "HTTP \(http.statusCode)", isFinal: true)
        }
        let got = Int64((try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? Int64 ?? -1)
        guard got == last + 1 - start else {
            throw Failure(message: "The server sent \(got) of \(last + 1 - start) bytes", isFinal: false)
        }
        // Appended in 8 MiB blocks: the chunk arrived whole as a temporary file (URLSession's own fast path; reading
        // a response byte by byte through AsyncBytes costs a lot of CPU at tens of MB/s).
        try handle.truncate(atOffset: UInt64(start))
        try handle.seek(toOffset: UInt64(start))
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        var position = start
        while let block = try input.read(upToCount: Self.bufferSize), !block.isEmpty {
            try handle.write(contentsOf: block)
            position += Int64(block.count)
            report(position)
        }
        return position
    }

    /// `a` of `bytes a-b/total`.
    static func rangeStart(_ header: String) -> Int64? {
        guard let dash = header.firstIndex(of: "-"), let space = header.firstIndex(of: " ") else { return nil }
        return Int64(header[header.index(after: space)..<dash])
    }
}
