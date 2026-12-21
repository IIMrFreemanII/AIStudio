import AppKit
import ChatKit
import Foundation
import MetalGraphicsLib

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// The live widgets' pages (`show_widget`, docs/metalgraphics-migration-plan.md, phase 5.11): one
/// `WidgetPageController` per call for the transcript's card (its web view in the card's `NativeView`, sized to the
/// page), and the widgets opened in their own windows (Expand): an `NSWindow` whose content is one MetalGraphics tree
/// (scene `widget`) with the page's web view in a `NativeView` filling it.
@MainActor
final class WidgetHosts {
    static let shared = WidgetHosts()

    private var pages: [String: WidgetPageController] = [:]
    private var loaded: [String: (title: String, html: String)] = [:]
    private var reloads: [String: Int] = [:]
    private(set) var windows: [String: WidgetWindow] = [:]

    /// The card's web view for `callID`, made once; its page reports its height to `host`.
    func view(_ doc: ChatDocument, _ callID: String, host: NativeViewHost, chats: ChatsModel) -> NSView {
        let page = self.pages[callID] ?? WidgetPageController(maxHeight: 600)
        self.pages[callID] = page
        page.onHeight = { [weak host] h in host?.setContentSize(CGSize(width: 600, height: h)) }
        page.onPrompt = { [weak doc, weak chats] text in if let doc { chats?.sendText(doc, text) } }
        page.onState = { [weak doc] s in doc?.widgetStates[callID] = s }
        if let call = doc.transcript.turns.lazy.flatMap(\.toolCalls).first(where: { $0.id == callID }), let a = WidgetFacts.args(call) {
            self.loaded[callID] = a
            page.load(html: a.html, title: a.title, reload: self.reloads[callID] ?? 0)
        }
        return page.view
    }

    /// The card's page, if it was made (for the commands).
    func page(_ callID: String) -> WidgetPageController? { self.pages[callID] }

    /// Reload: the card's page, and its window's.
    func reload(_ callID: String) {
        let n = (self.reloads[callID] ?? 0) + 1
        self.reloads[callID] = n
        if let page = self.pages[callID], let a = self.loaded[callID] { page.load(html: a.html, title: a.title, reload: n) }
        self.windows[callID]?.reload()
    }

    func reloadCount(_ callID: String) -> Int { self.reloads[callID] ?? 0 }

    /// Expand: the widget in a window of its own, kept until closed (in front if it is open).
    func expand(_ doc: ChatDocument, _ callID: String, title: String, html: String, chats: ChatsModel) {
        if let w = self.windows[callID] {
            w.makeKeyAndOrderFront(nil)
            return
        }
        let window = WidgetWindow(doc: doc, callID: callID, title: title, html: html, chats: chats)
        window.onClose = { [weak self] in self?.windows[callID] = nil }
        self.windows[callID] = window
        window.center()
        window.makeKeyAndOrderFront(nil)
    }

    func closeWindow(_ callID: String) { self.windows[callID]?.close() }
}

/// A widget in its own window (Expand): its page, taller than in the card, in a MetalGraphics tree's `NativeView`.
@MainActor
final class WidgetWindow: NSWindow, NSWindowDelegate {
    let page = WidgetPageController(maxHeight: 10_000)
    private let html: String
    private let pageTitle: String
    private var reloads = 0
    private var content: RetainedWindowContent?
    var onClose: (() -> Void)?

    init(doc: ChatDocument, callID: String, title: String, html: String, chats: ChatsModel) {
        self.html = html
        self.pageTitle = title
        super.init(contentRect: NSRect(x: 0, y: 0, width: 900, height: 640),
                   styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        self.title = title
        self.isReleasedWhenClosed = false
        self.delegate = self
        let page = self.page
        page.onPrompt = { [weak doc, weak chats] text in if let doc { chats?.sendText(doc, text) } }
        page.onState = { [weak doc] s in doc?.widgetStates[callID] = s }
        page.load(html: html, title: title)
        nonisolated(unsafe) let view: NSView = page.view
        let host = NativeViewHost(label: "Widget", idealSize: CGSize(width: 900, height: 640)) { view }
        let content = RetainedWindowContent(sceneID: "widget", chrome: .standard) { _ in
            Background(.windowBackground) {
                NativeView(host).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        self.content = content
        self.contentView = content.view
    }

    func reload() {
        self.reloads += 1
        self.page.load(html: self.html, title: self.pageTitle, reload: self.reloads)
    }

    func windowWillClose(_ notification: Notification) {
        self.page.close()
        self.content?.close()
        self.content = nil
        self.onClose?()
    }
}
