import CoreGraphics
import Foundation
import ImageIO
import LLMClient

/// Picks the driver for an app that the `ui_*` tools reach through its MetalGraphics automation instead of the
/// accessibility API, which sees nothing inside a MetalGraphics view: AIStudio itself, and another MetalGraphics app
/// that serves an automation session. The app implements it (`UIAutomationRouter`); tests use a fake.
public protocol UIAutomationRouting: Sendable {
    /// The driver for `app` (`isSelf`: it is this process), or nil to use accessibility as for any other app. The same
    /// app gets the same driver while it runs, so the ids one call lists are there for the next. `accessibility` is the
    /// chat's own driver, for what automation can't do (recording).
    func driver(for app: UIApp, isSelf: Bool, accessibility: (any UIDriving)?) -> (any UIDriving)?
}

/// `UIDriving` on a MetalGraphics app's automation operations (`windows`, `inspect`, `act`, `capture`), as its MCP
/// server sends them: `execute` runs one request in the app (in this process for AIStudio itself, over the session's
/// socket for another app) and returns its result or `{"error": …}`. Input goes into the window's tree, not through the
/// event queue, so it works with the app in the background and the screen locked, and needs no macOS permission.
/// `refuse` (automation's `{inside, menus}`) is sent with every action; a refused one is an error the model reads.
/// Recording goes to `fallback` (ScreenCaptureKit records any window).
public final class AutomationUIDriver: UIDriving, @unchecked Sendable {
    public typealias Execute = @Sendable (JSONValue) async -> JSONValue

    private let execute: Execute
    private let refuse: JSONValue?
    private let lock = NSLock()
    private var _fallback: (any UIDriving)?
    /// Where recordings go (the asking chat's accessibility driver).
    public var fallback: (any UIDriving)? {
        get { lock.withLock { _fallback } }
        set { lock.withLock { _fallback = newValue } }
    }
    /// The last `elements` call's ids: the automation window and element (nil: the window itself) and the frame.
    private var ids: [String: Target] = [:]
    /// The last screenshot's window and image pixels per window point, for `.point` targets.
    private var shot: (window: String, scale: Double)?
    private var lastChanges: String?

    struct Target {
        var window: String
        var element: String?
        var frame: UIRect?
    }

    public init(execute: @escaping Execute, refuse: JSONValue? = nil, fallback: (any UIDriving)? = nil) {
        self.execute = execute
        self.refuse = refuse
        self._fallback = fallback
    }

    /// Automation needs neither Accessibility nor Screen Recording (only `ui_record` does, through `fallback`).
    public func access() -> UIAccess { UIAccess(accessibility: true, screenRecording: true) }
    public func runningApps() -> [UIApp] { fallback?.runningApps() ?? [] }
    /// Automation answers once the action has reached the tree and the window has drawn it.
    public var settleNanoseconds: UInt64 { 0 }

    public func takeChanges() async -> String? {
        lock.withLock { defer { lastChanges = nil }; return lastChanges }
    }

    // MARK: requests

    private func run(_ request: [String: JSONValue]) async throws -> JSONValue {
        let result = await execute(.object(request))
        if case .object(let o) = result, let error = o["error"], error != .null {
            let message = error["message"].string ?? "the app refused the request"
            if error["code"].string == "ambiguous_element" {
                throw ToolError(message + " Use an element id from ui_elements.")
            }
            throw ToolError(message)
        }
        return result
    }

    struct Window {
        var id: String
        var title: String
        var scene: String
        var key: Bool
        var visible: Bool
        var width: Double
        var height: Double
    }

    func windows() async throws -> [Window] {
        let r = try await run(["op": .string("windows")])
        return (r["windows"].array ?? []).compactMap { w in
            guard let id = w["id"].string, w["error"] == .null else { return nil }
            let size = w["size"].array ?? []
            return Window(id: id, title: w["title"].string ?? "", scene: w["scene"].string ?? "",
                          key: w["key"].bool ?? false, visible: w["visible"].bool ?? true,
                          width: size.first?.number ?? 0, height: size.dropFirst().first?.number ?? 0)
        }
    }

    /// The windows a call means: those whose title (or scene, or id) contains `name`, else every visible one, the key
    /// window first.
    func windows(named name: String?) async throws -> [Window] {
        let all = try await windows().filter(\.visible)
        let sorted = all.filter(\.key) + all.filter { !$0.key }
        guard let q = name?.trimmingCharacters(in: .whitespaces).lowercased(), !q.isEmpty else { return sorted }
        let hits = sorted.filter { $0.title.lowercased().contains(q) || $0.scene.lowercased() == q || $0.id.lowercased() == q }
        if hits.isEmpty {
            throw ToolError("no window matches “\(name!)”: \(sorted.map { "“\($0.title.isEmpty ? $0.scene : $0.title)”" }.joined(separator: ", "))")
        }
        return hits
    }

    // MARK: looking

    public func elements(of app: UIApp, window: String?, query: String?, max: Int) async throws -> (elements: [UIElement], total: Int) {
        let wins = try await windows(named: window)
        let q = query?.lowercased()
        var rows: [UIElement] = []
        var targets: [String: Target] = [:]
        var total = 0
        var n = 0
        func nextID() -> String { n += 1; return "e\(n)" }
        for w in wins {
            let r = try await run(["op": .string("inspect"), "window": .string(w.id), "visible": .bool(true), "labelled": .bool(true), "limit": .number(900)])
            var shown: [UIElement] = []
            for record in Self.folded(r["elements"].array ?? []) {
                let el = Self.element(record)
                if let q, ![el.role, el.title ?? "", el.value ?? ""].contains(where: { $0.lowercased().contains(q) }) { continue }
                shown.append(el)
            }
            if q != nil, shown.isEmpty { continue }
            total += shown.count + 1
            let windowID = nextID()
            targets[windowID] = Target(window: w.id, element: nil, frame: UIRect(x: 0, y: 0, width: w.width, height: w.height))
            rows.append(UIElement(id: windowID, role: "window", title: w.title.isEmpty ? w.scene : w.title,
                                  frame: UIRect(x: 0, y: 0, width: w.width, height: w.height), depth: 0))
            for var el in shown {
                let automationID = el.id
                el.id = nextID()
                el.depth = 1
                targets[el.id] = Target(window: w.id, element: automationID, frame: el.frame)
                rows.append(el)
            }
        }
        lock.withLock { ids = targets }
        return (Array(rows.prefix(max)), total)
    }

    /// An automation record as a `ui_elements` row; its id is the automation one until the caller renumbers it.
    static func element(_ r: JSONValue) -> UIElement {
        let b = r["bounds"]
        var frame: UIRect?
        if let x = b["x"].number, let y = b["y"].number, let w = b["width"].number, let h = b["height"].number {
            frame = UIRect(x: x, y: y, width: w, height: h)
        }
        let value: String? = switch r["value"] {
        case .string(let s): s.isEmpty ? nil : String(s.prefix(200))
        case .bool(let b): b ? "1" : "0"
        case .number(let d): d == d.rounded() ? String(Int(d)) : String(d)
        default: nil
        }
        var label = r["label"].string
        if label?.isEmpty == true { label = nil }
        var el = UIElement(id: r["id"].string ?? "", role: role(r["type"].string ?? "element"), title: label,
                           value: value == label ? nil : value, frame: frame,
                           enabled: r["enabled"].bool ?? true, focused: r["focused"].bool ?? false)
        if r["selected"].bool == true { el.value = el.value ?? "selected" }
        return el
    }

    /// "TextField" → "text field", "ListRow" → "list row": the type as the accessibility tools spell a role.
    static func role(_ type: String) -> String {
        var out = ""
        for (i, ch) in type.enumerated() {
            if ch.isUppercase, i > 0 { out += " " }
            out += ch.lowercased()
        }
        return out
    }

    /// A labelled element inside an earlier one with the same label (a button's hit area and its text) is left out:
    /// automation lists both, and the model needs one.
    static func folded(_ records: [JSONValue]) -> [JSONValue] {
        var kept: [JSONValue] = []
        var frames: [(String, UIRect)] = []
        for r in records {
            let el = element(r)
            if let label = el.title, let f = el.frame,
               frames.contains(where: { $0.0 == label && f.x >= $0.1.x - 1 && f.y >= $0.1.y - 1
                   && f.x + f.width <= $0.1.x + $0.1.width + 1 && f.y + f.height <= $0.1.y + $0.1.height + 1 }) {
                continue
            }
            kept.append(r)
            if let label = el.title, let f = el.frame { frames.append((label, f)) }
        }
        return kept
    }

    public func screenshot(of app: UIApp, window: String?) async throws -> UIShot {
        guard let w = try await windows(named: window).first else { throw ToolError("\(app.name) has no window open") }
        let r = try await run(["op": .string("capture"), "window": .string(w.id)])
        guard let base64 = r["image"].string, let png = Data(base64Encoded: base64),
              let source = CGImageSourceCreateWithData(png as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw ToolError("\(app.name) returned no picture of its window")
        }
        guard let url = ImageFiles.jpegDataURL(image, maxSide: 1280) else { throw ToolError("couldn't encode the screenshot") }
        let k = min(1, 1280 / Double(Swift.max(image.width, image.height)))
        let width = Int((Double(image.width) * k).rounded()), height = Int((Double(image.height) * k).rounded())
        let points = w.width > 0 ? w.width : Double(image.width)
        lock.withLock { shot = (w.id, Double(width) / points) }
        return UIShot(dataURL: url, width: width, height: height,
                      window: UIWindowInfo(title: w.title, frame: UIRect(x: 0, y: 0, width: w.width, height: w.height)))
    }

    public func frontWindowTitle(of app: UIApp) async -> String? {
        guard let w = try? await windows(named: nil).first else { return nil }
        return w.title.isEmpty ? w.scene : w.title
    }

    // MARK: acting

    /// The request fields that aim at `target`: an element of the last `elements` (by its automation id, in its
    /// window), the middle of a window, or a pixel of the last screenshot as a window point.
    func aim(_ target: UITarget) async throws -> [String: JSONValue] {
        switch target {
        case .element(let id):
            guard let t = lock.withLock({ ids[id] }) else {
                throw ToolError("no element \(id): ids last until the next ui_elements call; call it again")
            }
            if let element = t.element { return ["window": .string(t.window), "element": .string(element)] }
            let f = t.frame ?? UIRect(x: 0, y: 0, width: 0, height: 0)
            return ["window": .string(t.window), "point": .array([.number(f.midX), .number(f.midY)])]
        case .point(let x, let y):
            guard let s = lock.withLock({ shot }) else {
                throw ToolError("x and y are pixels of the last ui_screenshot: take one first, or use an element")
            }
            return ["window": .string(s.window), "point": .array([.number(x / s.scale), .number(y / s.scale)])]
        }
    }

    /// The middle of a target, in its window's points (a drag's end is a point).
    func point(_ target: UITarget) async throws -> (window: String, x: Double, y: Double) {
        let fields = try await aim(target)
        let window = fields["window"]?.string ?? ""
        if let p = fields["point"]?.array, p.count == 2 { return (window, p[0].number ?? 0, p[1].number ?? 0) }
        let id = fields["element"]?.string ?? ""
        let r = try await run(["op": .string("inspect"), "window": .string(window), "element": .string(id), "limit": .number(1)])
        let b = r["elements"].array?.first?["bounds"] ?? .null
        guard let x = b["x"].number, let y = b["y"].number, let w = b["width"].number, let h = b["height"].number else {
            throw ToolError("that element is gone: call ui_elements again")
        }
        return (window, x + w / 2, y + h / 2)
    }

    @discardableResult
    func act(_ fields: [String: JSONValue]) async throws -> JSONValue {
        var request = fields
        request["op"] = .string("act")
        if let refuse { request["refuse"] = refuse }
        let r = try await run(request)
        let said = Self.describe(changes: r["changes"], menu: r["menu"])
        lock.withLock { lastChanges = said }
        return r
    }

    /// "cmd" → "command", "ctrl" → "control", "opt"/"alt" → "option".
    static func modifiers(_ names: [String]) throws -> [JSONValue] {
        try names.map { m -> JSONValue in
            switch m.lowercased() {
            case "cmd", "command", "⌘": return .string("command")
            case "shift", "⇧": return .string("shift")
            case "option", "opt", "alt", "⌥": return .string("option")
            case "ctrl", "control", "⌃": return .string("control")
            default: throw ToolError("unknown modifier \(m): cmd, shift, option or ctrl")
            }
        }
    }

    /// "cmd+s" → key "s", modifiers [command]; "esc" → "escape".
    static func keystroke(_ keys: String) throws -> (key: String, modifiers: [JSONValue]) {
        var parts = keys.split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }
        if keys.hasSuffix("++") { parts.append("+") }
        guard let last = parts.popLast(), !last.isEmpty else { throw ToolError("keys is empty") }
        let names: [String: String] = [
            "esc": "escape", "escape": "escape", "return": "return", "enter": "return", "tab": "tab", "space": "space",
            "delete": "delete", "backspace": "delete", "forwarddelete": "deleteForward", "up": "up", "down": "down",
            "left": "left", "right": "right", "home": "home", "end": "end", "pageup": "pageUp", "pagedown": "pageDown",
        ]
        let key: String
        if let named = names[last.lowercased()] { key = named }
        else if last.count == 1 { key = last.lowercased() }
        else { throw ToolError("unknown key \(last): a letter, a digit, or return, tab, esc, delete, space, up, down, left, right, home, end, pageup, pagedown") }
        return (key, try modifiers(parts))
    }

    public func click(_ app: UIApp, at: UITarget, button: UIMouseButton, count: Int, modifiers: [String]) async throws {
        var f = try await aim(at)
        f["action"] = .string("click")
        if button == .right { f["button"] = .string("right") }
        if count > 1 { f["count"] = .number(Double(count)) }
        if !modifiers.isEmpty { f["modifiers"] = .array(try Self.modifiers(modifiers)) }
        try await act(f)
    }

    public func type(_ app: UIApp, text: String, into: UITarget?) async throws {
        var f: [String: JSONValue] = [:]
        if let into { f = try await aim(into) }
        if f["window"] == nil, let w = try await windows(named: nil).first { f["window"] = .string(w.id) }
        f["action"] = .string("type")
        f["text"] = .string(text)
        try await act(f)
    }

    public func key(_ app: UIApp, keys: String, repeat n: Int) async throws {
        let (key, mods) = try Self.keystroke(keys)
        var f: [String: JSONValue] = ["action": .string("key"), "key": .string(key)]
        if !mods.isEmpty { f["modifiers"] = .array(mods) }
        if let w = try await windows(named: nil).first { f["window"] = .string(w.id) }
        for _ in 0 ..< Swift.max(1, n) { try await act(f) }
    }

    public func scroll(_ app: UIApp, at: UITarget?, dx: Int, dy: Int) async throws {
        var f: [String: JSONValue]
        if let at {
            let p = try await point(at)
            f = ["window": .string(p.window), "point": .array([.number(p.x), .number(p.y)])]
        } else {
            guard let w = try await windows(named: nil).first else { throw ToolError("\(app.name) has no window open") }
            f = ["window": .string(w.id), "point": .array([.number(w.width / 2), .number(w.height / 2)])]
        }
        f["action"] = .string("scroll")
        // Automation scrolls by points, 12 to a line, as a wheel's line does; positive dy shows what is further down.
        f["delta"] = .array([.number(Double(dx) * 12), .number(Double(dy) * 12)])
        try await act(f)
    }

    public func drag(_ app: UIApp, from: UITarget, to: UITarget) async throws {
        var f = try await aim(from)
        let end = try await point(to)
        if let w = f["window"]?.string, w != end.window { throw ToolError("a drag stays in one window") }
        f["action"] = .string("drag")
        f["to"] = .array([.number(end.x), .number(end.y)])
        try await act(f)
    }

    public func startRecording(_ app: UIApp, window: String?, maxSeconds: Int) async throws -> URL {
        guard let fallback else { throw ToolError("\(app.name) can't be recorded here: use ui_screenshot between the steps") }
        return try await fallback.startRecording(app, window: window, maxSeconds: maxSeconds)
    }

    public func stopRecording() async throws -> UIRecording? { try await fallback?.stopRecording() }

    // MARK: what changed

    /// An action's `changes` in a sentence: what appeared, went, changed and took the focus, a few of each.
    static func describe(changes c: JSONValue, menu: JSONValue = .null) -> String? {
        var parts: [String] = []
        if let path = menu.array?.compactMap(\.string), !path.isEmpty { parts.append("chose the menu item " + path.joined(separator: " ▸ ")) }
        func name(_ e: JSONValue) -> String {
            let type = role(e["type"].string ?? "element")
            if let label = e["label"].string, !label.isEmpty { return "\(type) “\(label.prefix(60))”" }
            return type
        }
        func list(_ key: String, _ verb: String) {
            guard let items = c[key].array, !items.isEmpty else { return }
            var s = verb + " " + items.prefix(6).map(name).joined(separator: ", ")
            let more = items.count - 6 + Int(c["more"][key].number ?? 0)
            if more > 0 { s += " and \(more) more" }
            parts.append(s)
        }
        list("added", "appeared:")
        list("removed", "went away:")
        if let items = c["changed"].array, !items.isEmpty {
            let said = items.prefix(6).map { e -> String in
                let fields = e["changed"]
                if case .object(let o) = fields, let (field, change) = o.first {
                    return "\(name(e)) \(field) \(Self.text(change["from"])) → \(Self.text(change["to"]))"
                }
                return name(e)
            }
            parts.append("changed: " + said.joined(separator: ", ") + (items.count > 6 ? " and \(items.count - 6) more" : ""))
        }
        if c["focus"] != .null {
            let label = c["focus"]["label"].string ?? c["focus"]["focus"]["label"].string
            parts.append(label.map { "the focus is on “\($0)”" } ?? "the focus moved")
        }
        if let opened = c["opened"].array, !opened.isEmpty {
            parts.append("opened " + opened.map { "“\($0["title"].string ?? $0["scene"].string ?? "a window")”" }.joined(separator: ", "))
        }
        if let closed = c["closed"].array, !closed.isEmpty {
            parts.append("closed " + closed.map { "“\($0["title"].string ?? $0["scene"].string ?? "a window")”" }.joined(separator: ", "))
        }
        if parts.isEmpty { return c["none"].bool == true ? "Nothing on screen changed." : nil }
        return "Changes: " + parts.joined(separator: "; ") + "."
    }

    static func text(_ v: JSONValue) -> String {
        switch v {
        case .string(let s): return "“\(s.prefix(40))”"
        case .bool(let b): return b ? "on" : "off"
        case .number(let d): return d == d.rounded() ? String(Int(d)) : String(d)
        case .null: return "none"
        default: return "…"
        }
    }
}

extension JSONValue {
    subscript(_ key: String) -> JSONValue {
        if case .object(let o) = self { return o[key] ?? .null }
        return .null
    }
    var array: [JSONValue]? { if case .array(let a) = self { return a }; return nil }
    var bool: Bool? { if case .bool(let b) = self { return b }; return nil }
}
