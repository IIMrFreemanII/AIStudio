import AIStudioAppCore
import Agent
import CharacterCore
import Foundation
import MovieCore
import PromptStudio

/// The prompt tools in the Studio agent: drafts wait on Studio's run sheet (`studioRunGate`), with its pointer and
/// caption, like `run_workflow`. One host per reply, one record per actor in it (the architect and each worker keep
/// their own checklist and tries), shown on the panel's prompt card.
@MainActor
package final class StudioPromptHost: PromptToolHost {
    /// The app (its run gate); `app` is its prompt tools.
    package weak var appModel: AppModel?
    package var app: PromptsModel? { appModel?.promptsModel }
    let studio: StudioController
    package let fixedModel: PromptModel? = nil
    /// Nil: a draft names its character (`character`), if any.
    package let characterID: UUID? = nil
    /// The agent ends its reply instead of calling `finish`.
    package var usesFinish: Bool { false }
    private var records: [StudioActor: PromptEngineRecord] = [:]

    init(app: AppModel, studio: StudioController) {
        appModel = app
        self.studio = studio
    }

    /// The calling actor's record (`StudioActorScope`), made on its first prompt tool call and put on the card.
    package var record: PromptEngineRecord {
        let actor = StudioActorScope.actor
        if let r = records[actor] { return r }
        let r = PromptEngineRecord()
        records[actor] = r
        studio.addPromptRecord(r, actor: actor, reply: ObjectIdentifier(self))
        return r
    }

    /// The calling actor's record when it has one (doesn't make one).
    package func peek() -> PromptEngineRecord? { records[StudioActorScope.actor] }

    package func approve(_ estimate: CostEstimate) async throws -> Bool {
        guard let app = appModel else { return false }
        try await studio.lock("sheet", caption: studio.actorPrefix + "Waiting for another cost sheet")
        defer { studio.unlock("sheet") }
        final class Pressed { var run = false }
        let pressed = Pressed()
        app.studioRunGate = CostGate(estimate: estimate, run: { pressed.run = true })
        studio.waitingOnUser = studio.actorPrefix
            + "Cost sheet ≈ \(CostEstimate.format(estimate.usd)): waiting for you to press Run"
        await studio.point(at: "movie-gate-run", fallback: "movie-cost-gate", caption: studio.waitingOnUser ?? "")
        defer { studio.waitingOnUser = nil }
        do {
            while app.studioRunGate != nil { try await Task.sleep(for: .milliseconds(200)) }
        } catch {
            app.studioRunGate = nil
            throw error
        }
        return pressed.run
    }
}

/// One actor's prompt record on the Studio panel's card.
package struct StudioPromptRun: Identifiable {
    package let actor: StudioActor
    package let record: PromptEngineRecord
    package var id: Int { actor.number }
}

extension StudioController {
    /// Puts a record on the card. The first record of a new reply replaces the last reply's.
    package func addPromptRecord(_ r: PromptEngineRecord, actor: StudioActor, reply: ObjectIdentifier) {
        if promptReply != reply {
            promptRuns = []
            promptReply = reply
        }
        promptRuns.append(StudioPromptRun(actor: actor, record: r))
        promptRuns.sort { $0.actor < $1.actor }
    }
}
