import Agent
import AppKit
import LLMClient
import MGDesign
import UniformTypeIdentifiers
import WebKit

// HTML widgets the model draws with `show_widget`: a sandboxed web view per widget. What keeps them in:
// - the page's Content-Security-Policy (`WidgetPage`, parsed before the model's HTML): scripts and styles only
//   inline or from three CDNs, no fetch/XHR/WebSocket, no frames, no forms;
// - a content rule list that blocks every load but those CDNs (a second wall, in case the policy is got around);
// - a non-persistent data store per widget (no cookies or storage kept or shared);
// - navigation: only the first load; links open in the browser after a question; no new windows.
// The bridge (`aistudio.sendPrompt`, `aistudio.reportState`, the height) is one message handler.

/// The app's look for widgets: CSS variables for light and dark (the web view follows the app's appearance), and
/// base styles for text and controls.
@MainActor
enum WidgetTheme {
    static var css: String {
        func rgba(_ c: NSColor, _ name: NSAppearance.Name) -> String {
            var out = "transparent"
            NSAppearance(named: name)?.performAsCurrentDrawingAppearance {
                guard let s = c.usingColorSpace(.sRGB) else { return }
                out = String(format: "rgba(%d, %d, %d, %.3f)", Int(s.redComponent * 255), Int(s.greenComponent * 255),
                             Int(s.blueComponent * 255), s.alphaComponent)
            }
            return out
        }
        let vars: [(String, NSColor)] = [
            ("bg", MGColor.contentBackground), ("surface", MGColor.controlBackground), ("text", MGColor.label),
            ("text-2", MGColor.secondaryLabel), ("text-3", MGColor.tertiaryLabel), ("accent", MGColor.accent),
            ("border", MGColor.border), ("fill", MGColor.fill), ("success", MGColor.success),
            ("warning", MGColor.warning), ("danger", MGColor.destructive),
            ("series-1", MGColor.hueBlue), ("series-2", MGColor.hueOrange), ("series-3", MGColor.hueGreen),
            ("series-4", MGColor.huePurple), ("series-5", MGColor.huePink), ("series-6", MGColor.hueTeal),
        ]
        func block(_ name: NSAppearance.Name) -> String {
            vars.map { "--mg-\($0.0): \(rgba($0.1, name));" }.joined(separator: " ")
        }
        return """
            :root { color-scheme: light dark; \(block(.aqua)) --mg-radius: \(Int(MGRadius.md))px; \
            --mg-font: "JetBrains Mono", ui-monospace, SFMono-Regular, Menlo, monospace; \
            --mg-mono: "JetBrains Mono", ui-monospace, SFMono-Regular, Menlo, monospace; }
            @media (prefers-color-scheme: dark) { :root { \(block(.darkAqua)) } }
            html, body { margin: 0; padding: 0; background: transparent; color: var(--mg-text);
              font: 13px/1.45 var(--mg-font); -webkit-font-smoothing: antialiased; }
            body { padding: 10px 12px; overflow-wrap: anywhere; }
            h1, h2, h3, h4 { margin: 0.4em 0; font-weight: 600; }
            a { color: var(--mg-accent); }
            button, select, input, textarea { font: inherit; color: var(--mg-text); background: var(--mg-surface);
              border: 1px solid var(--mg-border); border-radius: var(--mg-radius); padding: 4px 10px; }
            button { cursor: pointer; } button:hover { background: var(--mg-fill); }
            input[type=range] { accent-color: var(--mg-accent); padding: 0; border: 0; background: transparent; }
            input[type=checkbox], input[type=radio] { accent-color: var(--mg-accent); }
            table { border-collapse: collapse; } th, td { border-bottom: 1px solid var(--mg-border); padding: 4px 8px; text-align: left; }
            code, pre { font-family: var(--mg-mono); }
            """
    }

    static func page(_ html: String, title: String, bridge: Bool = true) -> String {
        WidgetPage.html(body: html, title: title, theme: css, bridge: bridge)
    }
}

/// The content rule list every widget's web view gets: block everything but the CDNs.
@MainActor
enum WidgetRules {
    private static var list: WKContentRuleList?
    /// Why the rules didn't compile (shown instead of the widget).
    private(set) static var failure: String?
    private static var waiting: [CheckedContinuation<WKContentRuleList?, Never>]?

    static var json: String {
        let rules: [[String: Any]] = [
            ["trigger": ["url-filter": ".*"], "action": ["type": "block"]],
        ] + WidgetPage.cdnHosts.map { host in
            ["trigger": ["url-filter": "^https://" + NSRegularExpression.escapedPattern(for: host) + "/"],
             "action": ["type": "ignore-previous-rules"]]
        } + ["about", "data", "blob"].map { scheme in  // (content rules take no `a|b` alternation)
            ["trigger": ["url-filter": "^\(scheme):"], "action": ["type": "ignore-previous-rules"]]
        }
        let data = (try? JSONSerialization.data(withJSONObject: rules)) ?? Data("[]".utf8)
        return String(decoding: data, as: UTF8.self)
    }

    static func get() async -> WKContentRuleList? {
        if let list { return list }
        if waiting != nil { return await withCheckedContinuation { waiting?.append($0) } }
        waiting = []
        var compiled: WKContentRuleList?
        do {
            compiled = try await WKContentRuleListStore.default().compileContentRuleList(
                forIdentifier: "aistudio-widgets-2", encodedContentRuleList: json)
        } catch {
            failure = error.localizedDescription
        }
        list = compiled
        for c in waiting ?? [] { c.resume(returning: compiled) }
        waiting = nil
        return compiled
    }
}

/// The web view: passes wheel scrolling on to the chat while the page itself has nothing to scroll.
package final class WidgetWKWebView: WKWebView {
    var scrollsItself = false
    package override func scrollWheel(with event: NSEvent) {
        if scrollsItself { super.scrollWheel(with: event) } else { nextResponder?.scrollWheel(with: event) }
    }
}

/// One widget's page in a web view (AppKit; the chat's transcript and the widget's own window each host one in a
/// MetalGraphics `NativeView`), reporting its height, prompts and state.
@MainActor
package final class WidgetPageController: NSObject, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {
    package let view: WidgetWKWebView
    /// Taller pages scroll inside.
    package var maxHeight: CGFloat
    package var onHeight: (CGFloat) -> Void = { _ in }
    package var onPrompt: (String) -> Void = { _ in }
    package var onState: (String) -> Void = { _ in }
    private var loaded: (String, Int)?
    private var interacted = false
    private var lastPrompt = Date.distantPast
    private var firstLoadDone = false
    /// The last height the page reported (clamped).
    package private(set) var height: CGFloat?

    package init(maxHeight: CGFloat = 600) {
        self.maxHeight = maxHeight
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        self.view = WidgetWKWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 160), configuration: config)
        super.init()
        config.userContentController.add(WeakHandler(self), name: "aistudio")
        self.view.setValue(false, forKey: "drawsBackground")
        self.view.navigationDelegate = self
        self.view.uiDelegate = self
    }

    /// Loads the page, unless it is the one shown (`reload` changing loads it again).
    package func load(html: String, title: String, reload: Int = 0) {
        guard loaded?.0 != html || loaded?.1 != reload else { return }
        loaded = (html, reload)
        interacted = false
        firstLoadDone = false
        let page = WidgetTheme.page(html, title: title)
        Task { @MainActor [weak self] in
            guard let view = self?.view else { return }
            let rules = await WidgetRules.get()
            view.configuration.userContentController.removeAllContentRuleLists()
            if let rules { view.configuration.userContentController.add(rules) }
            guard rules != nil else {
                // No rule list, no widget: the page's policy alone isn't trusted to keep it in.
                let why = WidgetPage.escape(WidgetRules.failure ?? "unknown error")
                view.loadHTMLString("<p style='font:12px -apple-system;color:gray'>The widget can't be shown: its sandbox didn't load (\(why)).</p>", baseURL: nil)
                return
            }
            view.loadHTMLString(page, baseURL: nil)
        }
    }

    /// The page goes: its handler is removed and loading stops.
    package func close() {
        view.configuration.userContentController.removeScriptMessageHandler(forName: "aistudio")
        view.stopLoading()
    }

    package func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
        switch type {
        case "height":
            guard let h = (body["height"] as? NSNumber)?.doubleValue else { return }
            let clamped = min(max(CGFloat(h), 40), maxHeight)
            view.scrollsItself = CGFloat(h) > maxHeight
            height = clamped
            onHeight(clamped)
        case "interacted":
            interacted = true
        case "sendPrompt":
            // Only after the user clicked or typed in it, and not more than once every 2 s.
            guard interacted, Date().timeIntervalSince(lastPrompt) > 2,
                  let text = (body["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty else { return }
            lastPrompt = Date()
            onPrompt(String(text.prefix(4000)))
        case "state":
            guard let s = body["state"] as? String, s.utf8.count <= 4096 else { return }
            onState(s)
        default:
            break
        }
    }

    package func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        // The page itself (loadHTMLString: about:blank), and in-page anchors.
        if !firstLoadDone, action.navigationType == .other { return .allow }
        if let url = action.request.url, url.scheme == "about" { return .allow }  // in-page anchors
        if action.navigationType == .linkActivated, let url = action.request.url,
           ["http", "https"].contains(url.scheme ?? "") {
            openAfterAsking(url)
        }
        return .cancel
    }

    package func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { firstLoadDone = true }

    package func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                         for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = action.request.url, ["http", "https"].contains(url.scheme ?? ""), interacted { openAfterAsking(url) }
        return nil
    }

    package func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                         initiatedByFrame frame: WKFrameInfo) async {}

    private func openAfterAsking(_ url: URL) {
        let alert = NSAlert()
        alert.messageText = "Open this link in your browser?"
        alert.informativeText = url.absoluteString
        alert.addButton(withTitle: "Open")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn { NSWorkspace.shared.open(url) }
    }

    /// The content controller keeps its handlers strongly: this breaks the cycle with the controller.
    @MainActor
    final class WeakHandler: NSObject, WKScriptMessageHandler {
        weak var target: (any WKScriptMessageHandler)?
        init(_ target: any WKScriptMessageHandler) { self.target = target }
        func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {
            target?.userContentController(c, didReceive: message)
        }
    }
}

/// What a `show_widget` call's card and window do that isn't drawing: its title and HTML, Copy the HTML, Save as a web
/// page.
@MainActor
package enum WidgetFacts {
    /// The call's title ("Widget" when it has none) and HTML, once its arguments parse.
    package static func args(_ call: ToolCall) -> (title: String, html: String)? {
        guard let a = try? ToolArgs(json: call.arguments), let html = a.string("html") else { return nil }
        return (a.string("title") ?? "Widget", html)
    }

    package static func copy(_ html: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(html, forType: .string)
    }

    /// The page as a file of its own (no bridge to the app).
    package static func write(title: String, html: String, to url: URL) throws {
        try WidgetTheme.page(html, title: title, bridge: false).write(to: url, atomically: true, encoding: .utf8)
    }

    /// Save: a save panel, then the page.
    package static func save(title: String, html: String) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = title.replacingOccurrences(of: "/", with: "-") + ".html"
        panel.allowedContentTypes = [.html]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        try? write(title: title, html: html, to: url)
    }
}
