import AIStudioAppCore
import Agent
import AppKit
import ChatKit
import Foundation
import MetalGraphicsAutomation
import MetalGraphicsLib
import MGDesign
import MGStudios

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// The Studio agent's commands (docs/Automation.md ▸ Studio agent), on the paths its controls take: Window ▸ Studio
/// Agent opens the panel, the header's pace menu, New, Fold and Close, the plan card's Approve, Change… and Reject,
/// the gate bar's Resume, Next and Skip, a step's Put Back and Show Where. Each goes through the panel bridge's
/// `perform`, which the panel's buttons call. Replies are the agent's own: no command sends to a model.
@MainActor
package enum StudioAutomation {
    package static var commands: [String: AutomationHost.Command] {
        [
            "studio.inspect": { _ in try await inspect() },
            "studio.open": { a in
                let model = try AIStudioAutomation.ready()
                if let text = a["chat"].string {
                    // Sessions' Open on a Studio agent session.
                    guard let id = UUID(uuidString: text) else { throw AutomationError("invalid_argument", "chat is a session id.") }
                    model.openStudioAgent(id)
                } else if !(model.studioAgent.panelShown && model.studioAgent.panel.isVisible) {
                    // Window ▸ Studio Agent (⌥⌘A), as the user opens it.
                    guard let (menu, index) = AIStudioAutomation.menuItem(titled: "Studio Agent") else {
                        throw AutomationError("not_found", "The menu bar has no Studio Agent item.")
                    }
                    menu.performActionForItem(at: index)
                }
                return try await inspect()
            },
            "studio.close": { _ in try await act("close", "The panel isn't open.") },
            "studio.fold": { a in
                let folded = a["folded"].bool ?? true
                return try await act(folded ? "fold" : "unfold", folded ? "The panel is folded already (or closed)." : "The panel isn't folded.")
            },
            "studio.pace": { a in
                let bridge = try panel()
                if let pace = a["pace"].string {
                    guard StudioPace(rawValue: pace) != nil else { throw AutomationError("invalid_argument", "pace is fast, watchable or step.") }
                    _ = bridge.perform("pace:" + pace)
                }
                if let wander = a["wander"].bool, wander != bridge.studioWanders { _ = bridge.perform("wander") }
                return try await inspect()
            },
            "studio.new": { _ in try await act("new", "A new conversation starts only from one with messages that isn't replying.") },
            "studio.plan": { a in
                let bridge = try panel()
                if let task = a["task"].string {
                    try AIStudioAutomation.did(bridge.perform("task:" + task), "No task \(task) in the plan.")
                    return try await inspect()
                }
                if a["fold"].bool != nil {
                    try AIStudioAutomation.did(bridge.perform("plan:fold"), "Only an approved plan folds.")
                    return try await inspect()
                }
                switch a["answer"].string ?? "" {
                case "approve": return try await act("plan:approve", "No plan waits for an answer.")
                case "reject": return try await act("plan:reject", "No plan waits for an answer.")
                case "change":
                    // Change…, the note typed in its field, Send.
                    guard let note = a["note"].string, !note.trimmingCharacters(in: .whitespaces).isEmpty else {
                        throw AutomationError("invalid_argument", "change needs a note.")
                    }
                    if !(bridge.cardState.planChanging) { try AIStudioAutomation.did(bridge.perform("plan:change"), "No plan waits for an answer.") }
                    bridge.store.model.planNote = note
                    return try await act("plan:send", "No plan waits for an answer.")
                default:
                    throw AutomationError("invalid_argument", "studio.plan needs answer (approve, reject or change with a note), task, or fold.")
                }
            },
            "studio.next": { a in try await act(a["skip"].bool == true ? "skip" : "next", "No action waits for Next (Step pace).") },
            "studio.resume": { _ in try await act("resume", "The agent isn't paused.") },
            "studio.step": { a in
                guard let id = a["id"].string else { throw AutomationError("invalid_argument", "studio.step needs id, a step's call id.") }
                switch a["action"].string ?? "" {
                case "revert": return try await act("revert:" + id, "That step has nothing to put back (or a reply is running).")
                case "revisit": return try await act("revisit:" + id, "That step has no place to go back to.")
                default: throw AutomationError("invalid_argument", "action is revert or revisit.")
                }
            },
            "studio.prompt": { a in
                let bridge = try panel()
                let open = a["open"].bool ?? true
                if open == bridge.cardState.promptFolded {
                    try AIStudioAutomation.did(bridge.perform("prompt:fold"), "The prompt card isn't showing.")
                }
                return try await inspect()
            },
        ]
    }

    private static func panel() throws -> StudioPanelBridge {
        let model = try AIStudioAutomation.ready()
        guard model.studioAgent.panelShown else { throw AutomationError("invalid_state", "The Studio panel isn't open (studio.open).") }
        return StudioPanelBridge.ensure(model: model)
    }

    private static func act(_ name: String, _ refusal: String) async throws -> AutomationValue {
        let bridge = try panel()
        try AIStudioAutomation.did(bridge.perform(name), refusal)
        return try await inspect()
    }

    /// The panel, its chat, its cards and steps, and the overlay's actors (positions in the overlay's points, top left
    /// of the main window's display).
    static func inspect() async throws -> AutomationValue {
        let model = try AIStudioAutomation.ready()
        await AutomationHost.settle()
        let studio = model.studioAgent
        let shown = studio.panelShown && studio.panel.isVisible
        var out: [String: AutomationValue] = [
            "shown": .bool(shown),
            "folded": .bool(studio.folded),
            "pace": .string(studio.pace.rawValue),
            "wanders": .bool(studio.wanders),
            "working": .bool(studio.isWorking),
        ]
        guard shown, let bridge = StudioPanelBridge.current else { return .object(out) }
        bridge.mirror()
        let m = bridge.store.model
        let chat = studio.chat
        out["chat"] = .string(chat?.id.uuidString ?? "")
        out["empty"] = .bool(chat?.transcript.turns.isEmpty ?? true)
        out["canNew"] = .bool(m.canNew)
        out["modelNote"] = .string(m.modelNote)
        out["pill"] = .string(m.pill)
        out["gate"] = ["kind": .string(m.gate.kind), "text": .string(m.gate.text)]
        let card = bridge.cardState
        out["plan"] = [
            "shown": .bool(m.plan.shown), "waiting": .bool(m.plan.waiting), "folded": .bool(m.plan.folded),
            "changing": .bool(m.plan.changing), "progress": .string(m.plan.progress),
            "tasks": .array(m.plan.tasks.map { t in
                ["id": .string(t.id), "worker": .string(t.worker), "title": .string(t.title), "status": .string(t.status),
                 "open": .bool(t.open), "steps": .array(t.steps.map { ["id": .string($0.id), "title": .string($0.title), "status": .string($0.status)] })]
            }),
        ]
        out["prompt"] = ["shown": .bool(m.prompt.shown), "folded": .bool(card.promptFolded),
                         "lines": .array(m.prompt.lines.map { ["actor": .string($0.label), "status": .string($0.status), "tries": .string($0.tries)] })]
        var steps: [AutomationValue] = []
        for t in chat?.transcript.turns ?? [] {
            for call in t.toolCalls {
                let f = studio.step(call.id)
                steps.append(["id": .string(call.id), "name": .string(call.name), "canRevert": .bool(f.canRevert), "reverted": .bool(f.reverted),
                              "canRevisit": .bool(f.canRevisit)])
            }
        }
        out["steps"] = .array(steps)
        out["anchors"] = .array(MGTestAnchors.names(prefix: "studio-").sorted().map { .string($0) })
        let overlay = studio.overlay
        out["overlay"] = [
            "visible": .bool(overlay.isVisible),
            // What its tree is given to draw: the actors shown.
            "drawn": .number(Double(StudioOverlayStore.shared.model.actors.filter { $0.position != nil }.count)),
            "actors": .array(studio.cursors.map { c in
                var a: [String: AutomationValue] = ["actor": .string(c.actor.label), "state": .string(c.state.rawValue),
                                                    "caption": .string(c.caption ?? ""), "offscreen": .bool(c.offscreen)]
                if let p = c.position { a["position"] = [.number(Double(p.x)), .number(Double(p.y))] }
                if let r = c.ring, c.ringShown { a["ring"] = [.number(Double(r.minX)), .number(Double(r.minY)), .number(Double(r.width)), .number(Double(r.height))] }
                return .object(a)
            }),
        ]
        return .object(out)
    }
}

extension StudioPanelBridge {
    var studioWanders: Bool { StudioPanelBridge.studio?.wanders ?? false }
    static var studio: StudioController? { (try? AIStudioAutomation.ready())?.studioAgent }
}
