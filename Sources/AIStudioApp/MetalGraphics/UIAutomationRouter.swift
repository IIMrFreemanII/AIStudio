import Agent
import AppKit
import Foundation
import LLMClient
import MetalGraphicsAutomation

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// Where coding chats' `ui_*` tools reach a MetalGraphics app through its automation instead of the accessibility API,
/// which sees nothing inside a MetalGraphics view (docs/Automation.md ▸ The chat's ui_* tools):
/// - AIStudio itself: `AutomationHost.inProcess`, refusing every chat's surface (the asking one's transcript, field,
///   Send and Stop among them), the UI-control pill and the Quit, Close, Hide and Minimize menu keys;
/// - another MetalGraphics app that serves an automation session (a second AIStudio launched through MCP, the
///   Renderer, the Demo): its socket, found in automation's discovery folder by the app's pid.
/// Any other app: nil, and the tools use accessibility.
final class UIAutomationRouter: UIAutomationRouting, @unchecked Sendable {
    /// What an action in AIStudio's own windows may not reach: automation's `refuse`.
    static let ownRefusals: JSONValue = .object([
        "inside": .array(["ChatSurface", "UIControlPillView"].map(JSONValue.string)),
        "menus": .array(["Quit", "Close", "Hide", "Minimize"].map(JSONValue.string)),
    ])

    private let lock = NSLock()
    /// The drivers made so far, by pid and socket ("" for this app): one app keeps its ids from call to call.
    private var drivers: [Int32: (socket: String, driver: AutomationUIDriver)] = [:]

    func driver(for app: UIApp, isSelf: Bool, accessibility: (any UIDriving)?) -> (any UIDriving)? {
        let socket: String
        if isSelf { socket = "" } else {
            guard let found = Self.session(pid: app.pid) else { return nil }
            socket = found
        }
        let driver: AutomationUIDriver = lock.withLock {
            if let made = drivers[app.pid], made.socket == socket { return made.driver }
            let made: AutomationUIDriver
            if isSelf {
                made = AutomationUIDriver(execute: { request in
                    Self.json(await AutomationHost.inProcess(Self.automation(request)))
                }, refuse: Self.ownRefusals)
            } else {
                let connection = SessionConnection(socket: socket)
                made = AutomationUIDriver(execute: { request in await connection.call(request) })
            }
            drivers = drivers.filter { kill($0.key, 0) == 0 }
            drivers[app.pid] = (socket, made)
            return made
        }
        driver.fallback = accessibility
        return driver
    }

    /// The socket of the automation session `pid` serves (not an agent link or an Agent app), if any.
    static func session(pid: Int32) -> String? {
        AutomationDiscovery.sessions().first { $0["pid"].number.map { Int32($0) } == pid }?["socket"].string
    }

    static func automation(_ v: JSONValue) -> AutomationValue {
        switch v {
        case .null: .null
        case .bool(let b): .bool(b)
        case .number(let n): .number(n)
        case .string(let s): .string(s)
        case .array(let a): .array(a.map(automation))
        case .object(let o): .object(o.mapValues(automation))
        }
    }

    static func json(_ v: AutomationValue) -> JSONValue {
        switch v {
        case .null: .null
        case .bool(let b): .bool(b)
        case .number(let n): .number(n)
        case .string(let s): .string(s)
        case .array(let a): .array(a.map(json))
        case .object(let o): .object(o.mapValues(json))
        }
    }
}

/// One connection to another app's automation session, opened on first use and again after it drops; its calls block,
/// so they run off the main thread.
private final class SessionConnection: @unchecked Sendable {
    private let socket: String
    private let lock = NSLock()
    private var connection: AutomationConnection?

    init(socket: String) { self.socket = socket }

    func call(_ request: JSONValue) async -> JSONValue {
        let value = UIAutomationRouter.automation(request)
        return await withCheckedContinuation { done in
            DispatchQueue.global(qos: .userInitiated).async {
                done.resume(returning: UIAutomationRouter.json(self.send(value)))
            }
        }
    }

    private func send(_ request: AutomationValue) -> AutomationValue {
        lock.withLock {
            do {
                if connection == nil { connection = try AutomationConnection(path: socket, timeout: 20) }
                return try connection!.call(request)
            } catch {
                connection = nil
                let e = (error as? AutomationError) ?? AutomationError("disconnected", "\(error)")
                return ["error": ["code": .string(e.code), "message": .string("The app's automation session: " + e.message)]]
            }
        }
    }
}
