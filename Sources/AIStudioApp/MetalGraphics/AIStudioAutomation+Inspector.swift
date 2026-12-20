import Foundation
import MetalGraphicsAutomation
import MGSurfaces

// This file imports MetalGraphics' automation, not its UI; it imports no SwiftUI.

/// The inspector's commands (docs/Automation.md ▸ Inspector): its rows as the bridge describes them, and setting a row
/// or pressing its button on the path the row's control takes.
extension AIStudioAutomation {
    static var inspectorCommands: [String: AutomationHost.Command] {
        [
            "inspector.inspect": { _ in try inspectorInspect() },
            "inspector.set": { a in
                let (bridge, item) = try inspectorRow(a)
                guard let value = a["value"].string ?? a["value"].bool.map({ $0 ? "true" : "false" })
                    ?? a["value"].number.map({ $0 == $0.rounded() ? String(Int($0)) : String($0) }) else {
                    throw AutomationError("invalid_argument", "inspector.set needs value (text, a number, true or false, or an option).")
                }
                try did(bridge.set(item, to: value), "\(item.label) doesn't take \(value) (inspector.inspect lists its kind and options).")
                return try inspectorInspect()
            },
            "inspector.press": { a in
                let (bridge, item) = try inspectorRow(a)
                guard let button = a["button"].string else {
                    throw AutomationError("invalid_argument", "inspector.press needs button (an id or title from inspector.inspect).")
                }
                try did(bridge.press(item, button), "\(item.label.isEmpty ? item.id : item.label) has no button \(button).")
                return try inspectorInspect()
            },
        ]
    }

    /// The rows: each one's id, kind, label, value, options or buttons, and whether it takes input.
    static func inspectorInspect() throws -> AutomationValue {
        _ = try inspectorBridge()
        return ["rows": .array(InspectorStore.shared.shown.map { item in
            var o: [String: AutomationValue] = [
                "id": .string(item.id), "kind": .string(item.kind.rawValue), "label": .string(item.label),
                "value": .string(item.value), "enabled": .bool(item.enabled),
            ]
            if item.kind == .toggle { o["on"] = .bool(item.isOn) }
            if item.kind == .stepper { o["number"] = .number(Double(item.number)) }
            if !item.options.isEmpty {
                o["options"] = .array(item.options.map {
                    ["value": .string($0.value), "title": .string($0.title), "enabled": .bool($0.enabled)]
                })
            }
            if !item.detail.isEmpty { o["detail"] = .string(item.detail) }
            return .object(o)
        })]
    }

    private static func inspectorRow(_ a: AutomationValue) throws -> (InspectorBridge, InspectorRowItem) {
        let bridge = try inspectorBridge()
        if let id = a["id"].string, let item = InspectorStore.shared.item(id), InspectorStore.shared.rows.contains(where: { $0.id == id }) {
            return (bridge, item)
        }
        if let label = a["label"].string, let item = bridge.row(labelled: label) { return (bridge, item) }
        throw AutomationError("not_found", "No inspector row with that id or label (inspector.inspect lists them).")
    }

    private static func inspectorBridge() throws -> InspectorBridge {
        guard let bridge = InspectorBridge.current else { throw AutomationError("not_ready", "The main window has not opened yet.") }
        return bridge
    }
}
