import AIStudioLibrary
import AppKit
import Foundation
import MetalGraphicsAutomation
import MetalGraphicsLib
import MGSurfaces

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// The main window's commands (docs/Automation.md ▸ The main window): its columns and the rail, on the paths their
/// controls take.
extension AIStudioAutomation {
    static var windowCommands: [String: AutomationHost.Command] {
        [
            "window.inspect": { _ in try windowInspect() },
            "window.sidebar": { a in
                _ = try mainWindow()
                guard let open = a["open"].bool else { throw AutomationError("invalid_argument", "window.sidebar needs open: true or false.") }
                // The title bar's sidebar button, ⌃⌘S.
                AppDefaults.shared.set(open, forKey: "sidebarOpen")
                return try await settled()
            },
            "window.panel": { a in
                let bridge = try mainWindow()
                guard let name = a["panel"].string,
                      let panel = MainPanel(rawValue: name) ?? MainPanel.allCases.first(where: { $0.title == name }) else {
                    throw AutomationError("invalid_argument", "window.panel needs panel, one of \(MainPanel.allCases.map(\.rawValue).joined(separator: ", ")).")
                }
                // A rail click on a panel not open.
                let d = AppDefaults.shared
                if !(d.object(forKey: "sidebarOpen") as? Bool ?? true) || d.string(forKey: "sidebarPanel") != panel.rawValue {
                    bridge.rail(panel.rawValue)
                }
                return try await settled()
            },
            "window.show": { _ in
                _ = try ready()
                // Window ▸ AIStudio, SwiftUI's item for the main window's scene: brings it forward (opens it again once
                // closed), as the user does.
                guard let menu = NSApp.windowsMenu, let index = menu.items.firstIndex(where: { $0.title == "AIStudio" }) else {
                    throw AutomationError("not_found", "The Window menu has no AIStudio item.")
                }
                NSApp.activate(ignoringOtherApps: true)
                menu.performActionForItem(at: index)
                for _ in 0 ..< 40 where !(mainNSWindow()?.isVisible ?? false) { try await Task.sleep(for: .milliseconds(50)) }
                var r = try await settled()
                if case .object(var o) = r {
                    let w = mainNSWindow()
                    o["window"] = ["visible": .bool(w?.isVisible ?? false), "key": .bool(w?.isKeyWindow ?? false),
                                   "miniaturized": .bool(w?.isMiniaturized ?? false)]
                    r = .object(o)
                }
                return r
            },
            "window.home": { _ in
                let bridge = try mainWindow()
                bridge.rail("home")
                return try await settled()
            },
            "window.showOpenItem": { a in
                let model = try ready()
                _ = try mainWindow()
                // View ▸ Show Next Open Item (⇧⌘]) and Previous (⇧⌘[), or Switch to Last Used (⌃⇥) with `last`; or
                // one of the Window menu's open items (⌘1–⌘9) by `index` (from 1) or `title`, as its item shows it.
                let listed = model.windowMenuItems
                if let index = a["index"].number.map({ Int($0) }) {
                    guard index >= 1, index <= listed.count else {
                        throw AutomationError("invalid_argument", "index is 1 to \(listed.count): the Window menu lists \(listed.count) open items.")
                    }
                    model.show(listed[index - 1])
                } else if let title = a["title"].string {
                    guard let item = listed.first(where: { model.title(of: $0) == title }) else {
                        throw AutomationError("not_found", "The Window menu lists no open item titled \(title) (\(listed.map { model.title(of: $0) }.joined(separator: ", "))).")
                    }
                    model.show(item)
                } else if a["last"].bool == true {
                    model.switchToPrevious()
                } else {
                    guard let by = a["by"].number.map({ Int($0) }), by == 1 || by == -1 else {
                        throw AutomationError("invalid_argument", "window.showOpenItem takes by (1 or -1), last: true, index or title.")
                    }
                    model.selectOpenItem(offset: by)
                }
                var r = try await settled()
                if case .object(var o) = r {
                    o["item"] = .string(model.title(of: model.frontItem))
                    r = .object(o)
                }
                return r
            },
            "window.toggle": { a in
                let model = try ready()
                _ = try mainWindow()
                let what = a["what"].string ?? ""
                switch what {
                case "results":
                    model.showResultsPane = a["on"].bool ?? !model.showResultsPane
                case "helper":
                    model.showHelper = a["on"].bool ?? !model.showHelper
                case "inspector":
                    let d = AppDefaults.shared
                    d.set(a["on"].bool ?? !(d.object(forKey: "showInspector") as? Bool ?? true), forKey: "showInspector")
                default:
                    throw AutomationError("invalid_argument", "window.toggle needs what: results, helper or inspector (on optional).")
                }
                return try await settled()
            },
            "window.resize": { a in
                _ = try mainWindow()
                let m = MainWindowStore.shared.model
                guard let to = a["to"].number.map(Float.init) else { throw AutomationError("invalid_argument", "window.resize needs column and to (points).") }
                // A handle's drag, clamped as the drag is.
                switch a["column"].string {
                case "sidebar": m.sidebarWidth = min(max(to, 240), 420)
                case "helper": m.helperWidth = min(max(to, 320), 600)
                case "inspector": m.inspectorWidth = min(max(to, 280), 460)
                case "results": m.resultsHeight = min(max(to, 150), 900)
                default: throw AutomationError("invalid_argument", "window.resize needs column: sidebar, helper, inspector or results.")
                }
                return try await settled()
            },
        ]
    }

    private static func settled() async throws -> AutomationValue {
        try await Task.sleep(for: .milliseconds(80))
        return try windowInspect()
    }

    static func windowInspect() throws -> AutomationValue {
        let model = try ready()
        _ = try mainWindow()
        let m = MainWindowStore.shared.model
        let front = model.welcomeInFront ? "welcome" : model.activeMovie != nil ? "movie" : model.activeObject != nil ? "object"
            : model.activeChat != nil ? "chat" : "workflow"
        let rail = MainWindowStore.shared.railRows.compactMap { MainWindowStore.shared.railItem($0.id) }
        return [
            "front": .string(front),
            "sidebar": ["open": .bool(m.sidebarOpen), "panel": .string(m.panel),
                        "width": .number(Double(m.sidebarWidth))],
            "helper": ["shown": .bool(m.helperShown), "width": .number(Double(m.helperWidth))],
            "inspector": ["shown": .bool(m.inspectorShown), "width": .number(Double(m.inspectorWidth))],
            "results": ["shown": .bool(m.resultsShown), "expanded": .bool(m.resultsExpanded), "height": .number(Double(m.resultsHeight))],
            "running": .string(m.runStatus),
            "lastError": .string(m.error),
            "rail": .array(rail.map { ["id": .string($0.id), "title": .string($0.title), "selected": .bool($0.selected),
                                       "badge": .number(Double($0.badge))] }),
        ]
    }

    /// The main window's AppKit window (its identifier starts with the scene's id, "main").
    package static func mainNSWindow() -> NSWindow? {
        NSApp.windows.first { $0.identifier?.rawValue.hasPrefix("main") == true }
    }

    private static func mainWindow() throws -> MainWindowBridge {
        guard let bridge = MainWindowBridge.current else { throw AutomationError("not_ready", "The main window has not opened yet.") }
        return bridge
    }
}
