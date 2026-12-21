import AIStudioAppCore
import AppKit
import Foundation
import MetalGraphicsAutomation
import AIStudioLibrary
import StudioAgent

// This file imports MetalGraphics' automation, so it names nothing SwiftUI shares; it imports no SwiftUI
// (`SmokeStudio.swift` does, for its orb pictures, and calls these).

extension SmokeTest {
    /// Runs a `studio.*` command (the panel's controls' paths) with JSON arguments: its result as JSON objects, or the
    /// refusal's code.
    static func studioCommand(_ name: String, _ json: String = "{}") async -> (result: [String: Any]?, refused: String?) {
        guard let command = AIStudioAutomation.commands[name] else { return (nil, "no command \(name)") }
        do {
            let args = try JSONDecoder().decode(AutomationValue.self, from: Data(json.utf8))
            let value = try await command(args)
            let data = try JSONEncoder().encode(value)
            return ((try JSONSerialization.jsonObject(with: data)) as? [String: Any], nil)
        } catch let e as AutomationError {
            return (nil, e.code)
        } catch {
            return (nil, "\(error)")
        }
    }

    /// Whether the Studio panel's anchors `names` resolve, waiting up to 2 s for its tree to report their frames. A
    /// covered panel (the screen locked, another app in front) draws nothing and reports no frame: then it is skipped
    /// with a note, as `checkAnchors` does for the main window. Nil: skipped.
    static func panelAnchors(_ names: [String], _ what: String) async -> Bool? {
        for _ in 0..<20 {
            if names.allSatisfy({ ScreenAnchors.frame($0) != nil }) { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard let panel = AIStudioShell.model?.studioAgent.panel, panel.occlusionState.contains(.visible) else {
            print("[smoke] – skipped: \(what): the Studio panel is covered or hidden, so it draws nothing")
            fflush(stdout)
            return nil
        }
        return false
    }

    static func checkPanelAnchors(_ names: [String], _ what: String, check: (Bool, String) -> Void) async {
        if let ok = await panelAnchors(names, what) {
            check(ok, ok ? what : "\(what) (no frame for \(names.filter { ScreenAnchors.frame($0) == nil }.joined(separator: ", ")))")
        }
    }

    /// `--smoke-studio-agent`'s panel checks (docs/metalgraphics-migration-plan.md, phase 5.10): the panel's tree and
    /// its anchors, and the commands on the paths of the header's controls. The panel is open, its chat empty.
    static func checkStudioPanel(_ model: AppModel, check: (Bool, String) -> Void) async {
        func settle() async { try? await Task.sleep(for: .milliseconds(300)) }
        var (r, refused) = await studioCommand("studio.inspect")
        let anchors = (r?["anchors"] as? [String]) ?? []
        check(r?["shown"] as? Bool == true && (r?["chat"] as? String)?.isEmpty == false && r?["empty"] as? Bool == true,
              "studio.inspect: the panel is up with its empty chat (\(refused ?? "ok"))")
        _ = anchors
        await checkPanelAnchors(["studio-header-icon", "studio-pace", "studio-fold"], "the header's anchors come from the panel's tree",
                                check: check)
        if ScreenAnchors.frame("studio-header-icon") != nil {
            check(model.studioAgent.panelFrame("studio-header-icon") != nil, "the architect's dock is read through the panel's view")
        }
        (r, _) = await studioCommand("studio.pace", #"{"pace": "step"}"#)
        check(r?["pace"] as? String == "step", "studio.pace: the pace menu's Step by Step")
        (r, _) = await studioCommand("studio.pace", #"{"pace": "fast", "wander": false}"#)
        check(r?["pace"] as? String == "fast" && r?["wanders"] as? Bool == false, "and back to Fast, not wandering")
        (_, refused) = await studioCommand("studio.pace", #"{"pace": "slow"}"#)
        check(refused == "invalid_argument", "a pace it hasn't is refused")
        (_, refused) = await studioCommand("studio.new")
        check(refused == "invalid_state", "New waits for a message")
        (_, refused) = await studioCommand("studio.next")
        check(refused == "invalid_state", "Next waits for Step pace's action")
        (_, refused) = await studioCommand("studio.resume")
        check(refused == "invalid_state", "Resume waits for a pause")
        (_, refused) = await studioCommand("studio.plan", #"{"answer": "approve"}"#)
        check(refused == "invalid_state", "Approve waits for a plan")
        // `/schedule` and `/memory` in its composer: SwiftUI's panes, as sheets on the main window.
        if let chat = model.studioAgent.chat {
            for (command, open) in [("/schedule", { chat.schedulePaneOpen }), ("/memory", { chat.memoryPaneOpen })] {
                chat.draft = command
                model.chatsModel.send(chat)
                try? await Task.sleep(for: .milliseconds(600))
                let sheet = model.studioAgent.mainWindow?.attachedSheet
                check(open() && sheet != nil, "\(command) in the Studio chat opens its pane (\(sheet == nil ? "no sheet" : "a sheet"))")
                chat.schedulePaneOpen = false
                chat.memoryPaneOpen = false
                try? await Task.sleep(for: .milliseconds(400))
            }
            check(chat.transcript.turns.isEmpty, "and sends nothing to the model")
        }
        (r, _) = await studioCommand("studio.fold")
        await settle()
        (r, _) = await studioCommand("studio.inspect")
        check(r?["folded"] as? Bool == true && model.studioAgent.panel.frame.height < 80, "studio.fold: the pill")
        await checkPanelAnchors(["studio-unfold"], "the pill's Unfold is on screen", check: check)
        (r, _) = await studioCommand("studio.fold", #"{"folded": false}"#)
        await settle()
        check(r?["folded"] as? Bool == false && model.studioAgent.panel.frame.height > 300, "and Unfold puts the panel back")
        (r, _) = await studioCommand("studio.close")
        check(r?["shown"] as? Bool == false, "studio.close: the header's Close")
        (r, _) = await studioCommand("studio.open")
        await settle()
        check(r?["shown"] as? Bool == true, "studio.open: Window ▸ Studio Agent opens it again")
    }

    /// The plan card's Approve, or Change… with a note, through `studio.plan` once the card shows; whether its
    /// Approve was on screen.
    static func answerStudioPlan(_ answer: String, note: String = "") async -> Bool {
        let (r, _) = await studioCommand("studio.inspect")
        let onScreen = await panelAnchors(["studio-plan-approve"], "the plan card's Approve is on screen") ?? true
        let shown = onScreen && (r?["plan"] as? [String: Any])?["waiting"] as? Bool == true
        let json = answer == "change" ? #"{"answer": "change", "note": "\#(note)"}"# : #"{"answer": "\#(answer)"}"#
        let (_, refused) = await studioCommand("studio.plan", json)
        return shown && refused == nil
    }
}
