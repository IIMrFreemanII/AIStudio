import Foundation
import MovieCore
import MovieStudio

/// Edit › Export in 4K: the film composed at 4K from SeedVR2-upscaled copies of the chosen clips (`Take.upscaled`,
/// saved next to each clip as `<name>-4k.mp4`). The copies are made once and reused by the next 4K export; the cost
/// sheet (always shown) prices only the clips that still need one.
extension AppModel {
    /// One clip to upscale: the shot and take, the shot's number, and the clip's file.
    struct Upscale4KItem {
        var shot: UUID
        var take: UUID
        var number: Int
        var file: URL
    }

    /// The chosen clips of the export's range that need a 4K copy (`Movie4K.pending`, with copies missing from disk
    /// counted as not made), and that the upscaler accepts (a clip over 30 s can't go; the composer scales it up).
    func movie4KItems(_ doc: MovieDocument, fast: Bool, sequence: String?) -> [Upscale4KItem] {
        let folder = movieStore.folder(doc.id)
        let pending = Movie4K.pending(doc.movie, fast: fast, sequence: sequence) {
            FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path)
        }
        return pending.compactMap { p in
            guard let i = doc.movie.shots.firstIndex(where: { $0.id == p.shot }),
                  let take = doc.movie.shots[i].videos.first(where: { $0.id == p.take }) else { return nil }
            let file = folder.appendingPathComponent(take.file)
            guard upscaleWork(file) != nil else { return nil }
            return Upscale4KItem(shot: p.shot, take: p.take, number: i + 1, file: file)
        }
    }

    /// The cost sheet of the 4K copies still to make: a line per clip at its learned (or guessed) time, then the model's
    /// load when the GPU is cold and the idle wait, each once.
    func movie4KEstimate(_ doc: MovieDocument, items: [Upscale4KItem], fast: Bool) async -> CostEstimate {
        let p = await upscalePricing(serverTask: "upscale-video")
        let mode = fast ? "Fast" : "Quality"
        var lines = items.map { item -> CostEstimate.Line in
            let seconds = p.jobSeconds(fast: fast, work: upscaleWork(item.file)?.work ?? 1)
            return CostEstimate.Line(label: "Upscale shot \(item.number) to 4K · \(mode)", count: 1, gpu: p.gpu,
                                     seconds: seconds, usd: seconds * p.price)
        }
        let overhead = p.startAndIdleSeconds
        lines.append(CostEstimate.Line(label: "GPU start and idle wait", count: 1, gpu: p.gpu, seconds: overhead,
                                       usd: overhead * p.price))
        let size = Movie4K.size(of: doc.movie.videoSize)
        var notes = ["The film is composed at \(size.width)×\(size.height) from SeedVR2 \(fast ? "3B (Fast)" : "7B (Quality)") "
                     + "copies of the chosen clips, which stay next to the clips for the next 4K export.",
                     "A rough figure: each clip takes what this model took before (or a first guess); the load when the GPU "
                     + "is cold and the \(Int(p.idle)) s it stays up after the last clip are counted once. Billing is per GPU second."]
        if p.info == nil { notes.append("The GPU server didn't answer, so its prices aren't known.") }
        return CostEstimate(title: "Export in 4K", lines: lines, notes: notes)
    }

    /// Makes the 4K copies a 4K export needs: nothing when every chosen clip has one; else the cost sheet (which always
    /// asks), then the clips one after another, each saved (and the movie with it) as it lands, so a failure halfway
    /// keeps what's done. false: the user said Cancel, or something failed (`doc.error` says what).
    package func prepare4K(_ doc: MovieDocument, fast: Bool, sequence: String?) async -> Bool {
        let items = movie4KItems(doc, fast: fast, sequence: sequence)
        if items.isEmpty { return true }
        doc.job = MovieJob(title: "Checking the cost…", detail: "Asking the GPU server about SeedVR2")
        let estimate = await movie4KEstimate(doc, items: items, fast: fast)
        doc.job = nil
        final class Pressed { var run = false }
        let pressed = Pressed()
        let gate = CostGate(estimate: estimate, run: { pressed.run = true })
        doc.pendingGate = gate
        while doc.pendingGate?.id == gate.id {
            if Task.isCancelled { doc.pendingGate = nil; return false }
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard pressed.run, doc.job == nil else { return false }
        return await upscaleTakes(doc, items: items, fast: fast)
    }

    private func upscaleTakes(_ doc: MovieDocument, items: [Upscale4KItem], fast: Bool) async -> Bool {
        let folder = movieStore.folder(doc.id)
        defer { doc.job = nil }
        for (k, item) in items.enumerated() {
            let step = "Shot \(item.number) (\(k + 1) of \(items.count))"
            doc.job = MovieJob(title: "Upscaling to 4K", detail: step, progress: Double(k) / Double(items.count))
            do {
                guard let i = doc.movie.shots.firstIndex(where: { $0.id == item.shot }),
                      let j = doc.movie.shots[i].videos.firstIndex(where: { $0.id == item.take }) else { continue }
                let rel = Movie4K.file(for: doc.movie.shots[i].videos[j])
                let size = Self.upscaleOutputSize(item.file) ?? Movie4K.size(of: doc.movie.videoSize)
                let result = try await upscaleRun(item.file, fast: fast, target: "4k", to: folder.appendingPathComponent(rel)) {
                    [weak doc] text in doc?.job?.detail = step + " · " + text
                }
                // The shot or take may have moved while it ran.
                guard let i = doc.movie.shots.firstIndex(where: { $0.id == item.shot }),
                      let j = doc.movie.shots[i].videos.firstIndex(where: { $0.id == item.take }) else { continue }
                doc.movie.shots[i].videos[j].upscaled = Take.Upscaled(file: rel, fast: fast, width: size.width, height: size.height)
                if let cost = result.costUSD { doc.movie.costSpent += cost }
                moviesModel.saveMovie(doc)
            } catch {
                doc.error = "Couldn't upscale shot \(item.number) to 4K: \(error.localizedDescription)"
                return false
            }
        }
        return true
    }
}
