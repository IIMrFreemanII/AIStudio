import Foundation
import LLMClient
import NodesRemote

/// What the cost sheet shows before a Mac copy starts (the app layer turns it into a `CostGate`).
package struct MacCopyOffer: Identifiable {
    package let id: LLMKey
    package let title: String
    package let usd: Double
    package let minutes: Double
    package let downloadBytes: Int64
    package let quant: String
    package let notes: [String]
    package let run: @MainActor () -> Void
}

/// "Make Mac Copy…": a model on a GPU server is converted to GGUF there (a CPU container, paid unless it already is a
/// GGUF), downloaded in `Range` chunks and installed on This Mac (llama.cpp, free).
@MainActor @Observable
package final class MacCopies {
    package enum Phase: Equatable {
        case converting(GGUFCopyState)
        case downloading(done: Int64, total: Int64)
        case installing
        case done
        case failed(String)
    }

    package struct Job: Identifiable, Equatable {
        package let id: LLMKey
        package let name: String
        package var phase: Phase
    }

    package private(set) var jobs: [LLMKey: Job] = [:]
    /// Shown as an alert by the models section.
    package var lastError: String?
    /// Seconds between asking the server how the conversion goes.
    @ObservationIgnored package var pollSeconds: Double = 10

    @ObservationIgnored private unowned let catalog: LLMCatalog
    @ObservationIgnored private var tasks: [LLMKey: Task<Void, Never>] = [:]

    package init(catalog: LLMCatalog) { self.catalog = catalog }

    /// The jobs in a stable order (by model name).
    package var sortedJobs: [Job] { jobs.values.sorted { ($0.name, $0.id.modelID) < ($1.name, $1.id.modelID) } }

    package func hasJob(_ key: LLMKey) -> Bool { jobs[key] != nil }

    /// The id the copy gets on This Mac.
    package static func macID(_ key: LLMKey) -> String { key.modelID + "-mac" }

    // MARK: Offer

    /// The plan as an offer to confirm. nil (with `lastError`) when the model can't be converted or the copy won't fit.
    package func offer(_ key: LLMKey) async -> MacCopyOffer? {
        guard let client = catalog.client(key.serverID) else {
            lastError = "That server isn't reachable."
            return nil
        }
        let plan: GGUFCopyPlan
        do { plan = try await client.ggufPlan(key.modelID) } catch {
            lastError = "Couldn't ask the server for a Mac copy: \(error.localizedDescription)"
            return nil
        }
        guard plan.possible else {
            lastError = plan.reason ?? "This model can't be copied to a Mac."
            return nil
        }
        let mac = LocalMacSource.serverID
        if catalog.listings[mac]?.host == nil { await catalog.refresh(mac) }
        let estimated = plan.estimatedBytes ?? 0
        let cpu = plan.cpuBytes ?? 0
        if let host = catalog.listings[mac]?.host {
            let need = Double(estimated) + 8e9
            let gpuNeed = Double(estimated - cpu) + 1.5e9
            if need > host.memoryGB * 1e9 || gpuNeed > host.gpuGB * 1e9 * 0.95 {
                lastError = "It won't fit this Mac: about \(Self.gb(need)) GB needed, this Mac has \(Self.gb(host.memoryGB * 1e9)) GB"
                return nil
            }
        }
        let asIs = plan.asIs == true
        let name = catalog.model(key)?.name ?? key.modelID
        let serverName = catalog.servers.first { $0.id == key.serverID }?.name ?? "the server"
        var notes: [String] = []
        if !asIs {
            let minutes = Int((plan.minutes ?? 0).rounded(.up))
            notes.append("Converts to GGUF \(plan.quant ?? "Q4_K_M") on \(serverName)'s CPUs, about \(minutes) min")
        }
        notes.append("Downloads about \(Self.gb(Double(estimated))) GB to this Mac")
        if let n = plan.note { notes.append(n) }
        notes.append("Runs on This Mac with llama.cpp, free")
        return MacCopyOffer(id: key, title: "Make a Mac copy of \(name)", usd: asIs ? 0 : (plan.usd ?? 0),
                            minutes: asIs ? 0 : (plan.minutes ?? 0), downloadBytes: estimated,
                            quant: plan.quant ?? "Q4_K_M", notes: notes,
                            run: { [weak self] in self?.start(key) })
    }

    // MARK: Pipeline

    package func start(_ key: LLMKey, force: Bool = false) {
        guard tasks[key] == nil else { return }
        let name = catalog.model(key)?.name ?? key.modelID
        jobs[key] = Job(id: key, name: name, phase: .converting(GGUFCopyState(state: "starting")))
        tasks[key] = Task { @MainActor [weak self] in
            await self?.run(key, name: name, force: force)
            self?.tasks[key] = nil
        }
    }

    package func cancel(_ key: LLMKey) {
        let phase = jobs[key]?.phase
        tasks[key]?.cancel()
        tasks[key] = nil
        jobs[key] = nil
        if case .converting? = phase, let client = catalog.client(key.serverID) {
            Task { _ = try? await client.ggufCancel(key.modelID) }
        }
    }

    private func set(_ key: LLMKey, _ phase: Phase) {
        guard jobs[key] != nil else { return }  // cancelled meanwhile
        jobs[key]?.phase = phase
    }

    private func run(_ key: LLMKey, name: String, force: Bool) async {
        do {
            guard let client = catalog.client(key.serverID) else { throw Failure("That server isn't reachable.") }
            // 1. Convert (or learn it is a GGUF already).
            var state = try await client.ggufStart(key.modelID, force: force)
            var misses = 0
            while state.state == "starting" || state.state == "running" || state.state == "none" {
                set(key, .converting(state))
                try await Task.sleep(nanoseconds: UInt64(pollSeconds * 1e9))
                do {
                    state = try await client.ggufState(key.modelID)
                    misses = 0
                } catch {
                    misses += 1  // a dropped connection must not lose a conversion that costs money
                    if misses >= 6 { throw error }
                }
            }
            guard state.state == "done" else {
                throw Failure(state.error ?? (state.state == "cancelled" ? "The conversion was cancelled." : "The conversion failed."))
            }
            guard let files = state.files, !files.isEmpty else { throw Failure("The server returned no files.") }

            // 2. Download.
            let dir = LocalServer.shared.root.appendingPathComponent("downloads").appendingPathComponent(key.modelID)
            let total = files.reduce(Int64(0)) { $0 + $1.size }
            var before: Int64 = 0
            set(key, .downloading(done: 0, total: total))
            var local: [String: URL] = [:]
            for file in files {
                let leaf = (file.name as NSString).lastPathComponent
                let dest = dir.appendingPathComponent(leaf)
                let base = before
                let download = RangedDownload(request: client.ggufFileRequest(key.modelID, name: file.name),
                                              expectedSize: file.size, destination: dest)
                let relay = Relay(self, key, total: total, base: base)
                try await download.run { done, _ in relay.report(done) }
                before += file.size
                local[file.name] = dest
            }

            // 3. Install on This Mac.
            set(key, .installing)
            try await install(key, name: name, files: files, local: local)
            try? FileManager.default.removeItem(at: dir)  // the installed copy is a hard link: the data stays
            set(key, .done)
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                if self?.jobs[key]?.phase == .done { self?.jobs[key] = nil }
            }
        } catch is CancellationError {
            return
        } catch {
            set(key, .failed(error.localizedDescription))
        }
    }

    private func install(_ key: LLMKey, name: String, files: [GGUFCopyFile], local: [String: URL]) async throws {
        let mac = LocalMacSource.serverID
        let names = files.map(\.name).sorted()
        guard let modelName = names.first(where: { $0.lowercased().hasSuffix(".gguf") && !$0.lowercased().contains("mmproj") }),
              let modelURL = local[modelName] else { throw Failure("The copy has no model file.") }
        let projector = names.first { $0.lowercased().contains("mmproj") }.flatMap { local[$0] }
        _ = try await LocalServer.shared.ensureRunning()
        await catalog.refresh(mac)
        guard let client = catalog.client(mac) else { throw Failure("This Mac's server isn't running.") }
        let id = Self.macID(key)
        if catalog.listings[mac]?.models.contains(where: { $0.id == id }) == true { throw Failure("\(name) is already on This Mac.") }
        _ = try await client.install(LLMInstallRequest(url: GGUFLink.make(model: modelURL, mmproj: projector),
                                                       id: id, name: "\(name) (Mac)"))
        let deadline = Date().addingTimeInterval(120)
        while Date() < deadline {
            try Task.checkCancellation()
            await catalog.refresh(mac)
            if catalog.listings[mac]?.models.contains(where: { $0.id == id && $0.installed != false }) == true { return }
            if let s = catalog.listings[mac]?.installs[id], s.state == "failed" || s.state == "cancelled" {
                throw Failure(s.error ?? "The install \(s.state).")
            }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        throw Failure("Installing on This Mac took longer than 2 minutes.")
    }

    // MARK: Helpers

    private struct Failure: LocalizedError {
        let message: String
        init(_ m: String) { message = m }
        var errorDescription: String? { message }
    }

    /// Hops download progress (reported off the main actor) back to the job.
    private final class Relay: @unchecked Sendable {
        private weak var copies: MacCopies?
        private let key: LLMKey
        private let total: Int64
        private let base: Int64
        init(_ copies: MacCopies, _ key: LLMKey, total: Int64, base: Int64) {
            self.copies = copies; self.key = key; self.total = total; self.base = base
        }
        func report(_ done: Int64) {
            let sum = base + done
            Task { @MainActor [copies, key, total] in
                if case .downloading? = copies?.jobs[key]?.phase { copies?.set(key, .downloading(done: sum, total: total)) }
            }
        }
    }

    package static func gb(_ bytes: Double) -> String { String(format: "%.1f", bytes / 1e9) }
}
