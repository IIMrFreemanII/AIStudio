import Foundation

/// One running `claude -p` process: lines in on stdin, lines out from stdout, the end of stderr kept for errors.
final class ClaudeProcess: @unchecked Sendable {
    private let process = Process()
    private let stdinPipe = Pipe()
    private let stdoutPipe = Pipe()
    private let stderrPipe = Pipe()
    private let lock = NSLock()
    private let writeQueue = DispatchQueue(label: "ClaudeProcess.write")
    private var outBuffer = Data()
    private var errTail = ""
    private var exited = false

    /// Ignore SIGPIPE once: a write to a process that just ended must fail with an error, not end the app.
    private static let ignoreSIGPIPE: Void = { signal(SIGPIPE, SIG_IGN) }()

    var pid: Int32 { process.processIdentifier }
    var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return !exited && process.isRunning }
    var stderrTail: String { lock.lock(); defer { lock.unlock() }; return errTail }

    /// Starts the process. `onLine` gets each stdout line (no newline) in order, on a background queue; `onExit` once,
    /// after the last line, with the exit status.
    init(binary: URL, arguments: [String], environment: [String: String], cwd: URL,
         onLine: @escaping @Sendable (String) -> Void, onExit: @escaping @Sendable (Int32) -> Void) throws {
        _ = Self.ignoreSIGPIPE
        process.executableURL = binary
        process.arguments = arguments
        process.environment = environment
        process.currentDirectoryURL = cwd
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let done = DispatchGroup()
        done.enter()
        stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let data = h.availableData
            guard let self else { return }
            if data.isEmpty {
                h.readabilityHandler = nil
                let rest = self.takeRest()
                if !rest.isEmpty { onLine(rest) }
                done.leave()
                return
            }
            for line in self.lines(adding: data) { onLine(line) }
        }
        stderrPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let data = h.availableData
            guard let self else { return }
            if data.isEmpty { h.readabilityHandler = nil; return }
            self.addStderr(String(decoding: data, as: UTF8.self))
        }
        process.terminationHandler = { [weak self] p in
            let status = p.terminationStatus
            self?.markExited()
            // Report after stdout is drained, so the last lines come first.
            DispatchQueue.global().async {
                _ = done.wait(timeout: .now() + 5)
                onExit(status)
            }
        }
        try process.run()
    }

    /// Writes one line (a newline is added). Silently dropped once the process is gone.
    func send(_ line: String) {
        RawLog.write("> " + line)
        let data = Data((line + "\n").utf8)
        let handle = stdinPipe.fileHandleForWriting
        writeQueue.async { [weak self] in
            guard let self, self.isRunning else { return }
            try? handle.write(contentsOf: data)
        }
    }

    /// Ends the process: SIGTERM, then SIGKILL after 3 s if it's still there.
    func terminate() {
        guard isRunning else { return }
        try? stdinPipe.fileHandleForWriting.close()
        process.terminate()
        let pid = process.processIdentifier
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) { [weak self] in
            if self?.isRunning == true { kill(pid, SIGKILL) }
        }
    }

    /// Ends it at once (the app is quitting).
    func kill9() {
        guard isRunning else { return }
        kill(process.processIdentifier, SIGKILL)
    }

    private func markExited() { lock.lock(); exited = true; lock.unlock() }

    private func lines(adding data: Data) -> [String] {
        lock.lock(); defer { lock.unlock() }
        outBuffer.append(data)
        var out: [String] = []
        while let nl = outBuffer.firstIndex(of: 0x0A) {
            let line = outBuffer[outBuffer.startIndex..<nl]
            out.append(String(decoding: line, as: UTF8.self))
            outBuffer.removeSubrange(outBuffer.startIndex...nl)
        }
        return out
    }

    private func takeRest() -> String {
        lock.lock(); defer { lock.unlock() }
        let s = String(decoding: outBuffer, as: UTF8.self)
        outBuffer.removeAll()
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func addStderr(_ s: String) {
        lock.lock(); defer { lock.unlock() }
        errTail = String((errTail + s).suffix(2_000))
    }
}
