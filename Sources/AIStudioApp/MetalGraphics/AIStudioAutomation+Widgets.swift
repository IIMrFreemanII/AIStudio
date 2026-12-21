import AppKit
import LLMClient
import ChatKit
import Foundation
import MetalGraphicsAutomation
import MetalGraphicsLib
import MGChat

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// The live widgets' and the UI-control pill's commands (docs/Automation.md ▸ Chat): on the paths their buttons take.
extension AIStudioAutomation {
    static var widgetCommands: [String: AutomationHost.Command] {
        [
            "widget.inspect": { a in try widgetInspect(try chatMirror(a)) },
            "widget.expand": { a in try await widgetPress(a, "expand") },
            "widget.reload": { a in try await widgetPress(a, "reload") },
            "widget.copy": { a in try await widgetPress(a, "copy") },
            "widget.save": { a in
                let (m, call) = try widget(a)
                guard let path = a["path"].string, path.hasSuffix(".html") else {
                    throw AutomationError("invalid_argument", "widget.save needs path, an .html file (no save panel).")
                }
                guard let page = WidgetFacts.args(call) else { throw AutomationError("invalid_state", "The widget's HTML is still coming in.") }
                // What Save writes once its panel has a file.
                try WidgetFacts.write(title: page.title, html: page.html, to: URL(fileURLWithPath: path))
                return try widgetInspect(m, adding: ["saved": .string(path)])
            },
            "widget.close": { a in
                let (m, call) = try widget(a)
                guard WidgetHosts.shared.windows[call.id] != nil else {
                    throw AutomationError("invalid_state", "The widget has no window of its own open (widget.expand).")
                }
                // The window's close button.
                WidgetHosts.shared.closeWindow(call.id)
                return try widgetInspect(m)
            },
            "uiControl.inspect": { _ in uiControlInspect() },
            "uiControl.show": { a in
                guard let app = a["app"].string, !app.isEmpty else { throw AutomationError("invalid_argument", "uiControl.show needs app.") }
                let verb = a["verb"].string ?? "controlling"
                guard ["controlling", "recording"].contains(verb) else { throw AutomationError("invalid_argument", "verb is controlling or recording.") }
                guard !UIControlPillWindow.shared.shown else { throw AutomationError("invalid_state", "The pill is showing for the agent already.") }
                // The pill as a reply that uses another app shows it; for a check, its Stop only hides it.
                UIControlPanel.shared.show(app: app, verb: verb) { UIControlPanel.shared.hide() }
                await AutomationHost.settle()
                return uiControlInspect()
            },
            "uiControl.stop": { _ in
                let pill = UIControlPillWindow.shared
                guard pill.shown else { throw AutomationError("invalid_state", "The UI-control pill isn't showing: the agent isn't using another app.") }
                // Stop, as the pill's button asks.
                pill.store.requestStop()
                await AutomationHost.settle()
                try await Task.sleep(for: .milliseconds(60))
                return uiControlInspect()
            },
        ]
    }

    /// The call `id` names among the chat's widgets (`chat` names the chat; else the one in front).
    private static func widget(_ a: AutomationValue) throws -> (ChatMirror, ToolCall) {
        let m = try chatMirror(a["chat"].string.map { ["id": .string($0)] } ?? [:])
        let calls = m.doc.transcript.turns.flatMap(\.toolCalls).filter { $0.name == "show_widget" }
        guard let id = a["id"].string ?? calls.last?.id, let call = calls.first(where: { $0.id == id }) else {
            throw AutomationError("not_found", "No widget \(a["id"].string ?? "") in the chat (widget.inspect lists them).")
        }
        return (m, call)
    }

    /// A card's button, by the action the row's button names.
    private static func widgetPress(_ a: AutomationValue, _ button: String) async throws -> AutomationValue {
        let (m, call) = try widget(a)
        guard m.invoke("widget:\(button):" + call.id) else {
            throw AutomationError("invalid_state", "The widget's card has no \(button) button now (still building, or it failed).")
        }
        await AutomationHost.settle()
        try await Task.sleep(for: .milliseconds(60))
        return try widgetInspect(m)
    }

    static func widgetInspect(_ m: ChatMirror, adding extra: [String: AutomationValue] = [:]) throws -> AutomationValue {
        let turns = m.doc.transcript.turns
        let widgets: [AutomationValue] = turns.flatMap(\.toolCalls).filter { $0.name == "show_widget" }.map { call in
            let result = turns.first { $0.toolCallID == call.id }
            let page = WidgetHosts.shared.page(call.id)
            return [
                "id": .string(call.id), "title": .string(WidgetFacts.args(call)?.title ?? "Widget"),
                "status": .string(result?.toolStatus ?? "running"), "loaded": .bool(page != nil),
                "height": page?.height.map { .number(Double($0)) } ?? .null,
                "reloads": .number(Double(WidgetHosts.shared.reloadCount(call.id))),
                "window": .bool(WidgetHosts.shared.windows[call.id] != nil),
                "state": m.doc.widgetStates[call.id].map(AutomationValue.string) ?? .null,
            ]
        }
        var result: [String: AutomationValue] = ["chat": .string(m.doc.id.uuidString), "widgets": .array(widgets)]
        result.merge(extra) { _, new in new }
        return .object(result)
    }

    static func uiControlInspect() -> AutomationValue {
        let pill = UIControlPillWindow.shared
        return ["shown": .bool(pill.shown), "line": .string(pill.store.model.line), "app": .string(pill.app), "verb": .string(pill.verb)]
    }
}
