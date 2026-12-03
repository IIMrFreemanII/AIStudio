import AIStudioLibrary
import Foundation
import Render3D
import Retopo
import RetopoIO
import simd

/// Where a manual retopology starts from.
package enum RetopoStart { case current, autoRemesh, empty }

extension Objects3DModel {
    /// Opens a cage for hand editing (the caller has set `doc.retopoMode`). Loads the cage and the sculpt's surface off
    /// the main thread; errors go to `doc.error` by the caller (this throws them).
    package func enterRetopo(_ doc: Object3DDocument, _ start: RetopoStart) async throws {
        guard let current = doc.project.currentVersion else { throw Object3DError("There is no model to retopologize yet.") }
        if doc.retopoLoading { return }
        doc.retopoLoading = true
        defer { doc.retopoLoading = false }

        var cageVersion: Object3DVersion?
        switch start {
        case .current:
            guard (current.quads ?? 0) > 0 else {
                throw Object3DError("This version has no quads to edit. Start empty or remesh it first.")
            }
            cageVersion = current
        case .autoRemesh:
            cageVersion = try await remeshNow(doc, RetopoSettings(targetQuads: 2000, textureSize: 1024))
        case .empty:
            break
        }
        // The retopology may have been closed while the remesh ran.
        guard doc.retopoMode else { return }

        // Starting empty on a quad version (a remesh or a saved retopo) still snaps to the real sculpt above it.
        let base = cageVersion ?? current
        let sculpt = Self.sculptVersion(doc, of: base, isCage: cageVersion != nil || (current.quads ?? 0) > 0)
        let sculptURL = doc.glbURL(sculpt)
        let cageURL = cageVersion.map { doc.glbURL($0) }
        let loaded = await Task.detached(priority: .userInitiated) { () throws -> (PolyMesh, SurfaceIndex, SIMD3<Float>, Float, [Float], [Int32]) in
            let cage = try cageURL.flatMap { try CageLoader.load($0) } ?? PolyMesh()
            let source = try BakeSource.load(sculptURL)
            var lo = SIMD3<Float>(repeating: .infinity), hi = SIMD3<Float>(repeating: -.infinity)
            for i in 0..<(source.positions.count / 3) {
                let p = SIMD3(source.positions[i * 3], source.positions[i * 3 + 1], source.positions[i * 3 + 2])
                lo = simd_min(lo, p); hi = simd_max(hi, p)
            }
            let surface = SurfaceIndex(positions: source.positions, triangles: source.triangles)
            // Welded triangles (seams merged) for the contour tool's plane sections.
            let welded = PlaneSection.weld(positions: source.positions, triangles: source.triangles)
            return (cage, surface, (lo + hi) / 2, simd_length(hi - lo) / 2, source.positions, welded)
        }.result
        guard doc.retopoMode else { return }
        switch loaded {
        case .failure(let e):
            throw Object3DError("Couldn't open the retopology: \(e.localizedDescription)")
        case .success(let (cage, surface, center, radius, sculptPositions, sculptTriangles)):
            var state = RetopoState(session: CageSession(cage: cage), sculpt: sculpt.number, base: cageVersion?.number,
                                    surface: surface)
            state.center = center
            state.radius = radius
            state.sculptPositions = sculptPositions
            state.sculptTriangles = sculptTriangles
            state.refresh()
            doc.retopo = state
        }
    }

    /// The version the cage is snapped to: the nearest ancestor that isn't itself a quad cage (a remesh's parent is the
    /// original model; a manual retopology's parent is the remesh it started from, whose parent is the sculpt).
    private static func sculptVersion(_ doc: Object3DDocument, of cage: Object3DVersion, isCage: Bool) -> Object3DVersion {
        guard isCage else { return cage }
        var v = cage
        for _ in 0..<32 {
            guard let p = v.parent, let parent = doc.project.version(p),
                  FileManager.default.fileExists(atPath: doc.glbURL(parent).path) else { break }
            if (parent.quads ?? 0) == 0 { return parent }
            v = parent
        }
        // No tri-mesh ancestor: the oldest quad ancestor found, or the cage itself.
        return v
    }

    /// Bakes the edited cage onto the sculpt and stores it as a new version. The retopology stays open.
    @discardableResult
    package func saveRetopo(_ doc: Object3DDocument) async throws -> Object3DVersion {
        guard let state = doc.retopo else { throw Object3DError("There is no retopology to save.") }
        guard let sculpt = doc.project.version(state.sculpt) else { throw Object3DError("The model it was made on is gone.") }
        if doc.isBusy { throw Object3DError("Wait for \(doc.job?.title.lowercased() ?? "the job") to finish.") }
        let cage = state.session.cage
        if cage.faceCount == 0 { throw Object3DError("The cage has no faces to save.") }
        let stats = state.session.stats
        let parent = state.base ?? state.sculpt
        let source = doc.glbURL(sculpt)

        let flag = CancelFlag()
        let job = Object3DJob(title: "Saving the retopology")
        doc.job = job
        doc.job?.cancel = { flag.cancel() }
        defer { if doc.job?.id == job.id { doc.job = nil } }
        let work = Task.detached(priority: .userInitiated) { () throws -> RetopoResult in
            try RetopoJob.finish(low: cage, source: source, settings: RetopoSettings(textureSize: 2048), progress: { stage in
                Task { @MainActor in if doc.job?.id == job.id { doc.job?.detail = stage.label } }
            }, isCancelled: { flag.isCancelled })
        }
        let result: RetopoResult
        do {
            result = try await withTaskCancellationHandler { try await work.value } onCancel: { flag.cancel() }
        } catch is CancellationError {
            throw CancellationError()
        } catch let e as RetopoIO.RetopoError {
            throw Object3DError(e.message)
        } catch {
            throw Object3DError("Couldn't save the retopology: \(error.localizedDescription)")
        }
        try Task.checkCancellation()

        var note = "Manual retopo · \(stats.quads) quads"
        if stats.triangles > 0 { note += " · \(stats.triangles) triangles" }
        if stats.ngons > 0 { note += " · \(stats.ngons) n-gons" }
        let v = try storeRetopoResult(doc, result, parent: parent, note: note, guides: nil,
                                      density: doc.project.version(state.sculpt)?.density)
        if doc.retopo != nil {
            // Edits made while it was saving stay unsaved.
            if doc.retopo?.session.cage == cage { doc.retopo?.session.markSaved() }
            doc.retopo?.base = v.number
        }
        return v
    }
}
