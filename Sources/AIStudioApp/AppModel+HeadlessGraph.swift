import Foundation
import GraphRuntime
import MovieCore
import NodesRemote

/// Finished Cloud GPU jobs heard while one render runs.
final class JobRecords: @unchecked Sendable {
    private let lock = NSLock()
    private var records: [RemoteJobRecord] = []
    func append(_ r: RemoteJobRecord) { lock.withLock { records.append(r) } }
    var all: [RemoteJobRecord] { lock.withLock { records } }
}

extension AppModel {
    /// Binds and runs a template on this Mac's graph runtime (its Cloud GPU nodes go to the server), calling
    /// `progress` with "step 3/30" or a node's status; returns the outputs and the GPU jobs it ran.
    package func runHeadlessGraph(template: MovieTemplate, render: MovieArt.Render, title: String,
                          progress: @escaping @MainActor (String) -> Void = { _ in })
        async throws -> (outputs: [EngineOutput], jobs: [RemoteJobRecord])
    {
        let graph = try template.bind(render.values, optional: Set(render.values.keys), remove: render.unusedPictures)
        return try await runHeadlessGraph(graph: graph, title: title, progress: progress)
    }

    /// Runs a ready graph the same way (see the template version).
    package func runHeadlessGraph(graph: Graph, title: String, progress: @escaping @MainActor (String) -> Void = { _ in })
        async throws -> (outputs: [EngineOutput], jobs: [RemoteJobRecord])
    {
        // Only this graph's GPU jobs (others may run at the same time).
        let jobs = JobRecords()
        let scope = UUID()
        let token = RemoteJobLog.observe(scope: scope) { jobs.append($0) }
        defer { RemoteJobLog.remove(token) }
        let outputs = try await RemoteJobLog.$scope.withValue(scope) {
            try await movieRenderer.run(graph, on: localBackend, title: title) { event in
                if case .progress(_, let step, let total, _) = event, total > 0 {
                    progress("step \(step)/\(total)")
                } else if case .status(_, let text?) = event, !text.isEmpty, !text.hasPrefix("GPU ") {
                    progress(text)
                }
            }
        }
        return (outputs, jobs.all)
    }

    /// The measured GPU job timings (prices and warm models).
    package var gpuTimingsURL: URL { library.root.appendingPathComponent("gpu-timings.json") }

    /// Adds the jobs' times to the learned GPU timings; returns their total cost (nil when none reported one).
    /// `work`: as recordJobs' (a job's size when it isn't its picture's megapixels).
    package func recordGPUJobs(_ records: [RemoteJobRecord], work: Double? = nil) -> Double? {
        var cost: Double?
        var timings = GPUTimings.load(gpuTimingsURL)
        for r in records {
            if let c = r.costUSD { cost = (cost ?? 0) + c }
            let mp = work ?? Double((r.width ?? 0) * (r.height ?? 0)) / 1e6
            // A record without a `fast` setting ran in the mode its plain timing name holds.
            let fast = r.fast ?? GPUTimings.assumedFast(r.task)
            timings.record(task: GPUTimings.timingTask(r.task, fast: fast, fastest: r.fastest ?? false), megapixels: mp > 0 ? mp : 1,
                           gpuSeconds: r.gpuSeconds, loadSeconds: r.loadSeconds)
        }
        try? timings.save(gpuTimingsURL)
        return cost
    }
}

extension AppModel {
    /// The cost sheet for a workflow whose Cloud GPU nodes run `tasks`: a rough figure from the server's prices and the
    /// times these tasks took before.
    package func workflowRunEstimate(tasks: [String], workflow: String) async -> CostEstimate {
        var lines: [CostEstimate.Line] = []
        var notes: [String] = []
        let server = connections.gpuServers.first
        if let server { await connections.test(server.id) }
        let info: GPUServerInfo? = server.flatMap {
            if case .gpuOnline(let i)? = connections.status[$0.id] { return i }
            return nil
        }
        let timings = GPUTimings.load(gpuTimingsURL)
        let idle = Double(info?.idleSeconds ?? 120)
        var counts: [String: Int] = [:]
        for t in tasks { counts[t, default: 0] += 1 }
        // `tasks` are timing names (`h3-video:quality`…): the server task's price, warm state and loading.
        for (timing, count) in counts.sorted(by: { $0.key < $1.key }) {
            let task = GPUTimings.serverTask(timing)
            let t = info?.task(task)
            let price = t?.pricePerSecond ?? t.flatMap { MovieCost.price(gpu: $0.gpu) } ?? 0
            let warm = timings.isWarm(task: task, idleSeconds: idle)
            let seconds = Double(count) * timings.seconds(task: timing, megapixels: 1) + (warm ? 0 : timings.loadSeconds(task: task)) + idle
            let label = (t?.title ?? task) + (timing.hasSuffix(":quality") ? " (Quality)" : "")
            lines.append(CostEstimate.Line(label: label, count: count, gpu: t?.gpu ?? "GPU", seconds: seconds, usd: seconds * price))
        }
        notes.append("A rough figure: the job time is what this model took before (or a first guess), plus loading it when "
                     + "it's cold and the \(Int(idle)) s the GPU stays up after the last job. Billing is per GPU second.")
        if info == nil { notes.append("The GPU server didn't answer, so its prices aren't known.") }
        return CostEstimate(title: "Run “\(workflow)” on the cloud GPU", lines: lines, notes: notes)
    }
}
