import AIStudioAppCore
import Agent
import AppKit
import Foundation
import ImageIO
import LLMClient
import AIStudioLibrary
import MetalGraphicsAutomation
import MetalGraphicsLib

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// The Studio agent's fallback: clicking and typing in AIStudio's main window like a person, for steps no other tool
/// covers. It acts through the app's own automation (`AutomationHost.inProcess`: the input goes into the window's tree,
/// nothing is posted to the event queue), so it needs no macOS permission, works with the app in the background and
/// the screen locked, and never reaches the agent's panel. The overlay's pointer still flies to the target first.
@MainActor
package enum StudioFallback {
    /// The elements of the last `app_look`, by id, with their frames on screen.
    package static var elements: [String: CGRect] = [:]
    /// The last picture's scale (image pixels per window point) and window, for `x`/`y` targets.
    package static var shot: (scale: CGFloat, height: CGFloat)?

    package static func tools(_ s: StudioSession) -> [any AgentTool] {
        let target: [String: (String, String)] = [
            "element": ("string", "A control's name from app_look (sidebar-tab:assets), or its label (its text, a field's prompt, an icon's tooltip)"),
            "x": ("number", "Or a point in app_look's picture: pixels from the left"),
            "y": ("number", "… and from the top"),
        ]
        return [
            StudioTool("app_look", effect: .read,
                       "A picture of AIStudio's main window and its named controls with where they are, filtered by query (part of a name).",
                       GraphHelper.params(["query": ("string", "Only controls whose role, title or value contain this (optional)")]),
                       title: { _ in "Looked at the window" }) { a, _ in
                try await look(s, query: a.string("query"))
            },
            StudioTool("app_click",
                       "Clicks a control in the main window (an element from app_look, or a point in its picture). count 2: double-click; right: a context menu.",
                       GraphHelper.params(target.merging(["count": ("integer", "1 or 2"), "right": ("boolean", "Right-click")]) { a, _ in a }),
                       title: { _ in "Clicked in the window" }) { a, id in
                ToolOutput(try await click(s, a, id))
            },
            StudioTool("app_type",
                       "Types text into the main window: into an element (clicked first to focus it) or wherever the focus is.",
                       GraphHelper.params(target.merging(["text": ("string", "The text")]) { a, _ in a }, required: ["text"]),
                       title: { a in "Typed “\((a.string("text") ?? "").prefix(40))”" }) { a, id in
                ToolOutput(try await type(s, a, id))
            },
            StudioTool("app_key",
                       "Presses a key in the main window: return, tab, escape, delete, space, up, down, left, right, or a letter with modifiers (cmd+a).",
                       GraphHelper.params(["keys": ("string", "return, escape, cmd+a…"), "repeat": ("integer", "How many times (default 1)")], required: ["keys"]),
                       title: { a in "Pressed \(a.string("keys") ?? "a key")" }) { a, id in
                ToolOutput(try await key(s, a, id))
            },
            StudioTool("app_scroll",
                       "Scrolls in the main window at an element or point (dy lines: positive scrolls down).",
                       GraphHelper.params(target.merging(["dy": ("integer", "Lines; positive: down")]) { a, _ in a }, required: ["dy"]),
                       title: { _ in "Scrolled the window" }) { a, id in
                ToolOutput(try await scroll(s, a, id))
            },
        ]
    }

    package static func window(_ s: StudioSession) throws -> NSWindow {
        guard let w = s.studio.mainWindow else { throw ToolError("AIStudio's main window isn't open") }
        return w
    }

    /// Runs one automation request in the main window's tree (tests may replace it).
    package static var execute: @MainActor (AutomationValue) async -> AutomationValue = { await AutomationHost.inProcess($0) }
    /// The main window's tree, as automation names it: its scene.
    static let scene = "main"
    /// Menu items a key may not choose: they close or hide AIStudio or its window.
    static let refuse: AutomationValue = ["menus": ["Quit", "Close", "Hide", "Minimize"]]

    /// Lays out and draws the main window once, as automation does before it reads a tree: a covered window or a locked
    /// screen draws nothing by itself.
    package static func drawFrame() async {
        _ = await execute(["op": "inspect", "window": .string(scene), "limit": 1])
    }

    package static func run(_ request: AutomationValue) async throws -> AutomationValue {
        let result = await execute(request)
        if result["error"] != .null { throw ToolError(result["error"]["message"].string ?? "the window refused the request") }
        return result
    }

    /// The window's MetalGraphics view: what automation's points are in (top left origin, points).
    package static func treeView(_ w: NSWindow) -> NSView? {
        func find(_ v: NSView) -> NSView? {
            if v is MetalWindowView { return v }
            for sub in v.subviews { if let hit = find(sub) { return hit } }
            return nil
        }
        return w.contentView.flatMap(find)
    }

    /// A point on screen as a point of the window's tree.
    package static func treePoint(_ screen: CGPoint, in w: NSWindow) throws -> CGPoint {
        guard let view = treeView(w) else { throw ToolError("AIStudio's main window has no tree to act on") }
        let local = view.convert(w.convertPoint(fromScreen: screen), from: nil)
        return CGPoint(x: local.x, y: view.isFlipped ? local.y : view.bounds.height - local.y)
    }

    /// A rectangle of the window's tree on screen.
    package static func screenRect(_ tree: CGRect, in w: NSWindow) -> CGRect? {
        guard let view = treeView(w) else { return nil }
        let y = view.isFlipped ? tree.minY : view.bounds.height - tree.maxY
        return w.convertToScreen(view.convert(CGRect(x: tree.minX, y: y, width: tree.width, height: tree.height), to: nil))
    }

    // MARK: looking

    package static func look(_ s: StudioSession, query: String?) async throws -> ToolOutput {
        let w = try window(s)
        // The window's named controls (the ones the pointer goes to), top to bottom.
        let q = query?.lowercased()
        var found: [String: CGRect] = [:]
        var rows: [(CGRect, String)] = []
        for name in ScreenAnchors.names() where q == nil || name.lowercased().contains(q!) {
            guard let f = ScreenAnchors.frame(name), let aw = ScreenAnchors.window(name), aw === w,
                  w.frame.intersects(f) else { continue }
            found[name] = f
            let local = w.convertFromScreen(f)
            rows.append((local, "\(name) (\(Int(local.minX)),\(Int(w.frame.height - local.maxY)) \(Int(f.width))×\(Int(f.height)))"))
        }
        rows.sort { ($0.0.maxY, -$0.0.minX) > ($1.0.maxY, -$1.0.minX) }
        let lines = rows.prefix(300).map(\.1)
        elements = found
        // The picture: the tree's own pixels, which a covered or locked screen doesn't stop.
        var images: [String] = []
        if let view = treeView(w), let r = try? await run(["op": "capture", "window": .string(scene)]),
           let base64 = r["image"].string, let png = Data(base64Encoded: base64),
           let source = CGImageSourceCreateWithData(png as CFData, nil),
           let img = CGImageSourceCreateImageAtIndex(source, 0, nil), let url = GraphHelper.dataURL(img, maxSide: 1280) {
            images.append(url)
            // Image pixels per window point, after the picture was cut down to 1280 px on its long side.
            let px = CGFloat(max(img.width, img.height))
            let scale = CGFloat(img.width) / max(view.bounds.width, 1) * min(1, 1280 / px)
            shot = (scale: scale, height: view.bounds.height)
        }
        let head = "The main window (\(Int(w.frame.width))×\(Int(w.frame.height)) points\(images.isEmpty ? "" : "; picture attached")). "
            + "Named controls (pass the name as element; x,y top-left in points, size). A control's label works as element too:\n"
        return ToolOutput(head + (lines.isEmpty ? "(none matched)" : lines.joined(separator: "\n")), images: s.vision ? images : [])
    }

    package static func num(_ a: ToolArgs, _ key: String) -> Double? {
        (a.raw[key] as? Double) ?? (a.raw[key] as? Int).map(Double.init) ?? (a.raw[key] as? String).flatMap(Double.init)
    }

    /// A target's frame on screen: an element from the last look (or any named control), a control by its label, or a
    /// point of the last picture.
    package static func target(_ s: StudioSession, _ a: ToolArgs) async throws -> CGRect {
        let w = try window(s)
        if let id = a.string("element"), !id.isEmpty {
            if let f = elements[id] ?? ScreenAnchors.frame(id) { return f }
            // Not a name: a label in the window's tree.
            let r = try await run(["op": "inspect", "window": .string(scene), "label": .string(id), "visible": true, "limit": 2])
            let b = r["elements"].array?.first?["bounds"] ?? .null
            guard let x = b["x"].number, let y = b["y"].number, let width = b["width"].number, let height = b["height"].number,
                  let f = screenRect(CGRect(x: x, y: y, width: width, height: height), in: w) else {
                throw ToolError("no control named or labelled \(id) on screen: app_look lists the names")
            }
            return f
        }
        guard let x = num(a, "x"), let y = num(a, "y") else { throw ToolError("say where: element, or x and y") }
        let scale = shot?.scale ?? 1
        let p = CGPoint(x: x / scale, y: y / scale)  // tree points, top-left origin
        guard let f = screenRect(CGRect(x: p.x - 2, y: p.y - 2, width: 4, height: 4), in: w) else {
            throw ToolError("AIStudio's main window has no tree to act on")
        }
        return f
    }

    /// The fields of an act at the middle of `rect` (on screen).
    static func at(_ rect: CGRect, in w: NSWindow) throws -> [String: AutomationValue] {
        let p = try treePoint(CGPoint(x: rect.midX, y: rect.midY), in: w)
        return ["op": "act", "window": .string(scene), "point": [.number(Double(p.x)), .number(Double(p.y))]]
    }

    // MARK: input

    package static func click(_ s: StudioSession, _ a: ToolArgs, _ id: String) async throws -> String {
        let w = try window(s)
        let rect = try await target(s, a)
        let count = max(1, min(a.int("count") ?? 1, 2))
        let right = a.bool("right")
        try await s.studio.act(rect: rect, StudioStep(doing: right ? "Right-clicking" : count == 2 ? "Double-clicking" : "Clicking",
                                                      done: right ? "Right-clicked" : count == 2 ? "Double-clicked" : "Clicked"), callID: id) {
            var request = try at(rect, in: w)
            request["action"] = "click"
            if right { request["button"] = "right" }
            if count > 1 { request["count"] = .number(Double(count)) }
            _ = try await run(.object(request))
        }
        return "Clicked. app_look shows what changed."
    }

    package static func type(_ s: StudioSession, _ a: ToolArgs, _ id: String) async throws -> String {
        let w = try window(s)
        let text = try a.required("text")
        let rect = a.string("element") != nil || num(a, "x") != nil ? try await target(s, a) : nil
        try await s.studio.act(rect: rect, StudioStep(doing: "Typing “\(text.prefix(40))”", done: "Typed “\(text.prefix(40))”"), callID: id) {
            if let rect {
                var request = try at(rect, in: w)
                request["action"] = "click"
                _ = try await run(.object(request))
            }
            // At the pace's typing rate, a character at a time (a line break is Return); at once when it has none.
            let base: [String: AutomationValue] = ["op": "act", "window": .string(scene), "refuse": refuse]
            func send(_ chunk: Substring) async throws {
                for (i, line) in chunk.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                    if i > 0 { _ = try await run(.object(base.merging(["action": "key", "key": "return"]) { _, b in b })) }
                    if !line.isEmpty { _ = try await run(.object(base.merging(["action": "type", "text": .string(String(line))]) { _, b in b })) }
                }
            }
            if let rate = s.studio.pace.typingRate {
                for ch in text {
                    try await send(Substring(String(ch)))
                    try? await Task.sleep(for: .seconds(1 / rate))
                }
            } else {
                try await send(Substring(text))
            }
        }
        return "Typed \(text.count) characters."
    }

    package static let keyNames: [String: String] = [
        "return": "return", "enter": "return", "tab": "tab", "escape": "escape", "esc": "escape",
        "delete": "delete", "backspace": "delete", "space": "space",
        "up": "up", "down": "down", "left": "left", "right": "right",
    ]

    package static func key(_ s: StudioSession, _ a: ToolArgs, _ id: String) async throws -> String {
        _ = try window(s)
        let keys = try a.required("keys").lowercased()
        let times = max(1, min(a.int("repeat") ?? 1, 20))
        var parts = keys.split(separator: "+").map(String.init)
        guard let last = parts.popLast() else { throw ToolError("keys is empty") }
        var modifiers: [AutomationValue] = []
        for m in parts {
            switch m {
            case "cmd", "command": modifiers.append("command")
            case "shift": modifiers.append("shift")
            case "option", "alt", "opt": modifiers.append("option")
            case "ctrl", "control": modifiers.append("control")
            default: throw ToolError("unknown modifier \(m)")
            }
        }
        let key: String
        if let k = keyNames[last] { key = k } else if last.count == 1 { key = last } else { throw ToolError("unknown key \(last)") }
        if modifiers.contains("command"), ["q", "w"].contains(key) { throw ToolError("⌘\(key.uppercased()) would close AIStudio or its window: not allowed") }
        try await s.studio.act(rect: nil, StudioStep(doing: "Pressing \(keys)", done: "Pressed \(keys)"), callID: id) {
            var request: [String: AutomationValue] = ["op": "act", "window": .string(scene), "action": "key", "key": .string(key), "refuse": refuse]
            if !modifiers.isEmpty { request["modifiers"] = .array(modifiers) }
            for _ in 0..<times {
                _ = try await run(.object(request))
            }
        }
        return "Pressed \(keys)\(times > 1 ? " \(times) times" : "")."
    }

    package static func scroll(_ s: StudioSession, _ a: ToolArgs, _ id: String) async throws -> String {
        let w = try window(s)
        let dy = a.int("dy") ?? 3
        let rect = a.string("element") != nil || num(a, "x") != nil ? try await target(s, a) : nil
        try await s.studio.act(rect: rect, StudioStep(doing: "Scrolling", done: "Scrolled"), callID: id) {
            var request: [String: AutomationValue]
            if let rect { request = try at(rect, in: w) } else {
                guard let view = treeView(w) else { throw ToolError("AIStudio's main window has no tree to act on") }
                request = ["op": "act", "window": .string(scene), "point": [.number(Double(view.bounds.midX)), .number(Double(view.bounds.midY))]]
            }
            request["action"] = "scroll"
            // 12 points a line, as a wheel's line; positive dy shows what is further down.
            request["delta"] = [0, .number(Double(dy) * 12)]
            _ = try await run(.object(request))
        }
        return "Scrolled \(dy) lines."
    }
}
