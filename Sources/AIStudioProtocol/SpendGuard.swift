import Foundation

/// The agent evals must never spend money: while `localOnly` is on, every request to a GPU or LLM server that isn't
/// this Mac is refused before it is sent. The clients call `check` where they build or send a request.
public enum SpendGuard {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var on = false

    /// While true, requests to any host that isn't this Mac (127.0.0.1, ::1, localhost) throw `SpendGuardError`.
    /// Safe to read and write from any thread.
    public static var localOnly: Bool {
        get { lock.lock(); defer { lock.unlock() }; return on }
        set { lock.lock(); on = newValue; lock.unlock() }
    }

    /// Whether `url` points at this Mac.
    public static func isLocal(_ url: URL) -> Bool {
        if url.isFileURL { return true }
        guard let host = url.host?.lowercased() else { return false }
        return ["127.0.0.1", "::1", "[::1]", "localhost"].contains(host)
    }

    /// Throws `SpendGuardError` when `localOnly` is on and `url` isn't this Mac.
    public static func check(_ url: URL) throws { try check(url, localOnly: localOnly) }

    /// `check` with the switch given (tests use this so they never flip the shared switch under other tests).
    public static func check(_ url: URL, localOnly: Bool) throws {
        guard localOnly, !isLocal(url) else { return }
        throw SpendGuardError(host: url.host ?? url.absoluteString)
    }
}

public struct SpendGuardError: LocalizedError, Sendable {
    public let host: String
    public init(host: String) { self.host = host }
    public var errorDescription: String? { "Paid runs are off during this evaluation (blocked a request to \(host))." }
}
