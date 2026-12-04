import AIStudioLibrary
import Agent
import AppKit
import MGDesign
import SwiftUI
import WebKit

/// The web page of a coding chat's Browser tab. One web view per chat, kept while the chat is open, so switching tabs
/// (or chats) keeps the page, its history and where it was scrolled.
@MainActor @Observable
package final class ChatWebPage: NSObject, WKNavigationDelegate, WKUIDelegate {
    @ObservationIgnored package let view: WKWebView
    package private(set) var url: URL?
    package private(set) var title = ""
    package private(set) var loading = false
    package private(set) var progress = 0.0
    package private(set) var canGoBack = false
    package private(set) var canGoForward = false
    /// Why the last page didn't load (nil once another starts).
    package private(set) var error: String?
    /// Counts loads that finished or failed (the agent's `open_page` waits for it to move).
    package private(set) var settled = 0
    /// Called when the page settles on an address (the chat remembers it).
    @ObservationIgnored package var onNavigate: ((URL) -> Void)?
    @ObservationIgnored private var observers: [NSKeyValueObservation] = []

    package override init() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.preferences.isElementFullscreenEnabled = true
        view = WKWebView(frame: .zero, configuration: config)
        super.init()
        view.navigationDelegate = self
        view.uiDelegate = self
        view.allowsBackForwardNavigationGestures = true
        view.allowsMagnification = true
        view.isInspectable = true
        func watch<V>(_ key: KeyPath<WKWebView, V>, _ apply: @escaping (ChatWebPage, WKWebView) -> Void) -> NSKeyValueObservation {
            view.observe(key, options: [.initial, .new]) { [weak self] v, _ in
                MainActor.assumeIsolated { if let self { apply(self, v) } }
            }
        }
        observers = [
            watch(\.url) { p, v in if let u = v.url { p.url = u } },
            watch(\.title) { p, v in p.title = v.title ?? "" },
            watch(\.isLoading) { p, v in p.loading = v.isLoading },
            watch(\.estimatedProgress) { p, v in p.progress = v.estimatedProgress },
            watch(\.canGoBack) { p, v in p.canGoBack = v.canGoBack },
            watch(\.canGoForward) { p, v in p.canGoForward = v.canGoForward },
        ]
    }

    package func load(_ url: URL) {
        error = nil
        self.url = url
        if url.isFileURL {
            view.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        } else {
            view.load(URLRequest(url: url))
        }
    }

    package func reload() {
        error = nil
        if view.url == nil, let url { load(url) } else { view.reload() }
    }

    // MARK: WKNavigationDelegate

    package func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        let scheme = action.request.url?.scheme?.lowercased() ?? ""
        if ["http", "https", "file", "about", "data", "blob"].contains(scheme) {
            decisionHandler(.allow)
        } else {
            // mailto:, tel:, app links: the system handles them.
            if let u = action.request.url, action.navigationType == .linkActivated { NSWorkspace.shared.open(u) }
            decisionHandler(.cancel)
        }
    }

    package func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) { error = nil }

    package func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        settled += 1
        if let u = webView.url { onNavigate?(u) }
    }

    package func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { failed(error) }

    package func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        failed(error)
    }

    private func failed(_ e: Error) {
        let ns = e as NSError
        // A load replaced by another, or a download the page started.
        if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled { return }
        if ns.domain == "WebKitErrorDomain" && ns.code == 102 { return }
        error = ns.localizedDescription
        // A page that never loaded leaves the web view on the one before: show the address that failed.
        if let failing = ns.userInfo[NSURLErrorFailingURLErrorKey] as? URL { url = failing }
        settled += 1
    }

    // MARK: WKUIDelegate

    /// Links that open a new window (target=_blank) open here.
    package func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let u = action.request.url { load(u) }
        return nil
    }
}
