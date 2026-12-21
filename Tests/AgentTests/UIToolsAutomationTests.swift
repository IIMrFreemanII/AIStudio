import CoreGraphics
import Foundation
import ImageIO
import LLMClient
import Testing
import UniformTypeIdentifiers
@testable import Agent

/// A router that drives `automated` (pids) through `driver`, as the app's `UIAutomationRouter` drives AIStudio itself
/// and apps serving an automation session.
private final class FakeRouter: UIAutomationRouting, @unchecked Sendable {
    let driver: FakeUIDriver
    let automated: Set<Int32>
    init(_ driver: FakeUIDriver, automated: Set<Int32>) { self.driver = driver; self.automated = automated }
    func driver(for app: UIApp, isSelf: Bool, accessibility: (any UIDriving)?) -> (any UIDriving)? {
        automated.contains(app.pid) ? driver : nil
    }
}

/// AIStudio (pid 1, this process), Notes (100) and the Renderer (300, serving an automation session).
private func apps() -> [UIApp] {
    let win = UIWindowInfo(title: "Main", frame: UIRect(x: 0, y: 0, width: 800, height: 600))
    return [
        UIApp(name: "AIStudio", bundleID: "local.aistudio", pid: 1, isFrontmost: true, windows: [win]),
        UIApp(name: "Notes", bundleID: "com.apple.Notes", pid: 100, windows: [win]),
        UIApp(name: "Renderer", bundleID: nil, pid: 300, windows: [win]),
    ]
}

private func context(ax: FakeUIDriver, router: FakeRouter?) throws -> ToolContext {
    let ctx = ToolContext(root: try tempProject())
    ctx.ui = ax
    ctx.automation = router
    ctx.ownPID = 1
    return ctx
}

struct UIToolsRoutingTests {
    @Test func thisAppGoesThroughItsAutomationAndIsRefusedWithout() async throws {
        let ax = FakeUIDriver(apps: apps()), automation = FakeUIDriver(apps: apps())
        let routed = try context(ax: ax, router: FakeRouter(automation, automated: [1]))
        let p = try UIClickTool().preview(ToolArgs(["app": "AIStudio", "element": "e2"]), routed)
        #expect(p.app == "local.aistudio" && p.appName == "AIStudio", "asked once per chat for AIStudio, as for any app")
        _ = try await UIClickTool().run(ToolArgs(["app": "AIStudio", "element": "e2", "screenshot": false]), routed)
        #expect(automation.calls == ["click e2 left 1"] && ax.calls.isEmpty)
        // Without a router (or one that won't drive it), AIStudio itself is refused as before.
        let plain = try context(ax: ax, router: nil)
        #expect(throws: ToolError.self) { try UIClickTool().preview(ToolArgs(["app": "AIStudio", "element": "e2"]), plain) }
        let declining = try context(ax: ax, router: FakeRouter(automation, automated: []))
        #expect(throws: ToolError.self) { try UIClickTool().preview(ToolArgs(["app": "AIStudio", "element": "e2"]), declining) }
    }

    @Test func anotherMetalGraphicsAppGoesThroughItsSessionOthersThroughAccessibility() async throws {
        let ax = FakeUIDriver(apps: apps()), automation = FakeUIDriver(apps: apps())
        let ctx = try context(ax: ax, router: FakeRouter(automation, automated: [1, 300]))
        _ = try await UIElementsTool().run(ToolArgs(["app": "Renderer"]), ctx)
        _ = try await UIElementsTool().run(ToolArgs(["app": "Notes"]), ctx)
        #expect(automation.calls == ["elements Renderer - 200"])
        #expect(ax.calls == ["elements Notes - 200"])
        let listed = try await UIAppsTool().run(ToolArgs([:]), ctx).text
        #expect(listed.contains("driven through its own automation, except its chats"))
        #expect(listed.contains("Renderer (no bundle id, pid 300) — a MetalGraphics app: driven through its automation"))
        #expect(!listed.contains("Notes (com.apple.Notes, pid 100) —"))
    }

    @Test func aRunningCopyStillWinsTheNameOverThisApp() throws {
        let copy = UIApp(name: "AIStudio", bundleID: "local.aistudio", pid: 500,
                         windows: [UIWindowInfo(title: "UI Fixture", frame: UIRect(x: 0, y: 0, width: 400, height: 300))])
        let ax = FakeUIDriver(apps: apps() + [copy])
        let ctx = try context(ax: ax, router: FakeRouter(FakeUIDriver(apps: apps()), automated: [1]))
        #expect(try UIPolicy.resolve("AIStudio", driver: ax, ownPID: 1, selfDriven: true).pid == 500)
        #expect(try UIPolicy.resolve("1", driver: ax, ownPID: 1, selfDriven: true).pid == 1)
        _ = ctx
    }

    @Test func actingOnThisAppAsksOncePerChatWithAlways() async throws {
        let ax = FakeUIDriver(apps: apps()), automation = FakeUIDriver(apps: apps())
        let model = ScriptedModel([
            [call("ui_click", ["app": "AIStudio", "element": "e1"], id: "a")],
            [call("ui_click", ["app": "AIStudio", "element": "e2"], id: "b")],
            [.content("done")],
        ])
        let rec = Recorder()
        let config = AgentConfig(model: "m", tools: UITools.all, mode: .ask)
        _ = try await AgentLoop.run(client: model, messages: [.user("test it")], config: config,
                                    context: try context(ax: ax, router: FakeRouter(automation, automated: [1])),
                                    ask: { rec.ask($0); return .allowAlways }, rulesChanged: { _ in }, events: { _ in })
        #expect(rec.asks.count == 1 && rec.asks.first?.preview.app == "local.aistudio")
        #expect(automation.calls.filter { $0.hasPrefix("click") }.count == 2)
    }
}

// MARK: the automation driver

/// Answers automation requests as an app's would, and keeps them.
private final class FakeAutomation: @unchecked Sendable {
    private let lock = NSLock()
    private var _requests: [JSONValue] = []
    var requests: [JSONValue] { lock.withLock { _requests } }
    var acts: [JSONValue] { requests.filter { $0["op"].string == "act" } }
    var answer: @Sendable (JSONValue) -> JSONValue

    init(answer: @escaping @Sendable (JSONValue) -> JSONValue = { _ in .object(["ok": .bool(true)]) }) { self.answer = answer }

    func execute(_ request: JSONValue) -> JSONValue {
        lock.withLock { _requests.append(request) }
        switch request["op"].string {
        case "windows":
            return .object(["windows": .array([.object([
                "id": .string("W1"), "title": .string("AIStudio"), "scene": .string("main"), "key": .bool(true),
                "visible": .bool(true), "size": .array([.number(100), .number(50)]),
            ])])])
        case "inspect" where request["element"] == .null:
            func record(_ id: String, _ type: String, _ label: String?, _ b: (Double, Double, Double, Double), value: JSONValue = .null) -> JSONValue {
                var o: [String: JSONValue] = ["id": .string(id), "type": .string(type), "enabled": .bool(true),
                                              "bounds": .object(["x": .number(b.0), "y": .number(b.1), "width": .number(b.2), "height": .number(b.3)])]
                if let label { o["label"] = .string(label) }
                o["value"] = value
                return .object(o)
            }
            return .object(["elements": .array([
                record("W1:e5", "Button", "Run", (10, 10, 40, 20)),
                record("W1:e6", "Text", "Run", (14, 12, 30, 16)),
                record("W1:e7", "TextField", "Prompt", (10, 32, 80, 14), value: .string("hi")),
            ]), "total": .number(3)])
        case "inspect":
            return .object(["elements": .array([.object(["bounds": .object(["x": .number(10), "y": .number(32), "width": .number(80), "height": .number(14)])])])])
        case "capture":
            return .object(["image": .string(Self.png(width: 200, height: 100)), "width": .number(200), "height": .number(100)])
        default:
            return answer(request)
        }
    }

    static func png(width: Int, height: Int) -> String {
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let data = NSMutableData()
        let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
        CGImageDestinationFinalize(dest)
        return (data as Data).base64EncodedString()
    }
}

private let app = UIApp(name: "AIStudio", bundleID: "local.aistudio", pid: 1)
private let refuse: JSONValue = .object(["inside": .array([.string("ChatSurface")])])

private func driver(_ fake: FakeAutomation) -> AutomationUIDriver {
    AutomationUIDriver(execute: { fake.execute($0) }, refuse: refuse)
}

struct AutomationUIDriverTests {
    @Test func elementsListTheWindowsLabelledControlsFoldedWithShortIDs() async throws {
        let fake = FakeAutomation()
        let r = try await driver(fake).elements(of: app, window: nil, query: nil, max: 200)
        #expect(r.elements.map(\.line) == [
            "e1 window \"AIStudio\" (0,0 100×50)",
            "  e2 button \"Run\" (10,10 40×20)",
            "  e3 text field \"Prompt\" value=\"hi\" (10,32 80×14)",
        ])
        let inspect = try #require(fake.requests.first { $0["op"].string == "inspect" })
        #expect(inspect["window"].string == "W1" && inspect["labelled"].bool == true && inspect["visible"].bool == true)
        let found = try await driver(fake).elements(of: app, window: nil, query: "prompt", max: 200)
        #expect(found.elements.map(\.id) == ["e1", "e2"] && found.elements.last?.title == "Prompt")
    }

    @Test func actionsGoToTheTreeWithTheRefusals() async throws {
        let fake = FakeAutomation()
        let d = driver(fake)
        _ = try await d.elements(of: app, window: nil, query: nil, max: 200)
        try await d.click(app, at: .element("e2"), button: .left, count: 2, modifiers: ["cmd", "shift"])
        var act = try #require(fake.acts.last)
        #expect(act["window"].string == "W1" && act["element"].string == "W1:e5" && act["action"].string == "click")
        #expect(act["count"].number == 2 && act["modifiers"] == .array([.string("command"), .string("shift")]))
        #expect(act["refuse"] == refuse)
        try await d.type(app, text: "a cat", into: .element("e3"))
        act = try #require(fake.acts.last)
        #expect(act["action"].string == "type" && act["text"].string == "a cat" && act["element"].string == "W1:e7")
        try await d.key(app, keys: "cmd+s", repeat: 2)
        #expect(fake.acts.suffix(2).allSatisfy { $0["key"].string == "s" && $0["modifiers"] == .array([.string("command")]) })
        try await d.key(app, keys: "esc", repeat: 1)
        #expect(fake.acts.last?["key"].string == "escape")
        try await d.scroll(app, at: nil, dx: 0, dy: 2)
        act = try #require(fake.acts.last)
        #expect(act["delta"] == .array([.number(0), .number(24)]) && act["point"] == .array([.number(50), .number(25)]))
        try await d.drag(app, from: .element("e2"), to: .element("e3"))
        act = try #require(fake.acts.last)
        #expect(act["action"].string == "drag" && act["to"] == .array([.number(50), .number(39)]))
        await #expect(throws: ToolError.self) { try await d.click(app, at: .element("e9"), button: .left, count: 1, modifiers: []) }
        await #expect(throws: ToolError.self) { try await d.key(app, keys: "hyper+x", repeat: 1) }
    }

    @Test func aPixelOfTheScreenshotIsAPointOfTheWindow() async throws {
        let fake = FakeAutomation()
        let d = driver(fake)
        await #expect(throws: ToolError.self) { try await d.click(app, at: .point(x: 1, y: 1), button: .left, count: 1, modifiers: []) }
        let shot = try await d.screenshot(of: app, window: nil)
        #expect(shot.dataURL.hasPrefix("data:image/jpeg;base64,") && shot.width == 200 && shot.height == 100)
        #expect(shot.window.title == "AIStudio" && shot.window.frame.width == 100)
        try await d.click(app, at: .point(x: 40, y: 20), button: .right, count: 1, modifiers: [])
        let act = try #require(fake.acts.last)
        #expect(act["point"] == .array([.number(20), .number(10)]) && act["button"].string == "right")
    }

    @Test func aRefusalIsAnErrorTheModelReadsAndChangesAreSaid() async throws {
        let fake = FakeAutomation { request in
            if request["element"].string == "W1:e7" {
                return .object(["error": .object(["code": .string("refused_target"),
                                                  "message": .string("\"Prompt\" is inside the agent's own ChatSurface")])])
            }
            return .object(["ok": .bool(true), "changes": .object([
                "added": .array([.object(["type": .string("Button"), "label": .string("Stop")])]),
                "changed": .array([.object(["type": .string("Toggle"), "label": .string("Minimap"),
                                            "changed": .object(["value": .object(["from": .bool(false), "to": .bool(true)])])])]),
                "focus": .object(["id": .string("W1:e7"), "label": .string("Prompt")]),
            ])])
        }
        let d = driver(fake)
        _ = try await d.elements(of: app, window: nil, query: nil, max: 200)
        do {
            try await d.type(app, text: "hi", into: .element("e3"))
            Issue.record("should be refused")
        } catch let e as ToolError {
            #expect(e.message.contains("inside the agent's own ChatSurface"))
        }
        try await d.click(app, at: .element("e2"), button: .left, count: 1, modifiers: [])
        let said = try #require(await d.takeChanges())
        #expect(said == "Changes: appeared: button “Stop”; changed: toggle “Minimap” value off → on; the focus is on “Prompt”.")
        #expect(await d.takeChanges() == nil, "said once")
        #expect(d.settleNanoseconds == 0 && d.access() == UIAccess(accessibility: true, screenRecording: true))
    }
}
