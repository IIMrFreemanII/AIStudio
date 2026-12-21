import AIStudioLibrary
import Agent
import AppKit
import Foundation
import LLMClient
import MGDesign
import UniformTypeIdentifiers
import WebKit

// What a coding chat's side panel needs that isn't UI (docs/metalgraphics-migration-plan.md, phase 5.5): the panes'
// widths, git's letters, a file's preview kind, the Browser tab's page. The MetalGraphics side panel's bridge reads
// it. This file imports no SwiftUI.

/// Each side pane's width, kept as JSON in one setting (`[pane: points]`). Until resized, a pane gets its default
/// (Changes and Flow start from the widths the single panel and the flow panel had).
package enum SidePanelWidths {
    package static let key = "sidePanelWidths"
    package static let range: ClosedRange<Double> = 300...1000

    package static func defaultWidth(_ pane: SidePanel) -> Double {
        let d = AppDefaults.shared
        switch pane {
        case .files: return 340
        case .changes: return d.object(forKey: "changesWidth") as? Double ?? 440
        case .plans: return 420
        case .web: return 560
        case .terminal: return 520
        case .flow: return d.object(forKey: "flowPanelWidth") as? Double ?? 460
        }
    }

    static func decode(_ json: String) -> [String: Double] {
        (try? JSONDecoder().decode([String: Double].self, from: Data(json.utf8))) ?? [:]
    }

    package static func width(_ json: String, _ pane: SidePanel) -> Double {
        min(max(decode(json)[pane.rawValue] ?? defaultWidth(pane), range.lowerBound), range.upperBound)
    }

    /// The setting with the pane's width set.
    package static func setting(_ json: String, _ pane: SidePanel, _ width: Double) -> String {
        var all = decode(json)
        all[pane.rawValue] = min(max(width, range.lowerBound), range.upperBound).rounded()
        return (try? JSONEncoder().encode(all)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
    }

    /// The pane's width as saved.
    package static func width(_ pane: SidePanel) -> Double { width(AppDefaults.shared.string(forKey: key) ?? "", pane) }

    /// Saves the pane's width.
    package static func set(_ pane: SidePanel, _ width: Double) {
        let d = AppDefaults.shared
        d.set(setting(d.string(forKey: key) ?? "", pane, width), forKey: key)
    }
}

/// Git's marks as the panes show them.
package enum GitFacts {
    /// A change's letter and its colour's role ("warning", "success", "destructive", "accent").
    package static func letter(_ kind: GitChangeKind) -> (String, String) {
        switch kind {
        case .modified: return ("M", "warning")
        case .added: return ("A", "success")
        case .untracked: return ("U", "success")
        case .deleted: return ("D", "destructive")
        case .renamed: return ("R", "accent")
        case .conflicted: return ("!", "destructive")
        }
    }

    /// Asks before pushing, then runs `then`.
    @MainActor package static func confirmPush(_ model: ChatsModel, branch: String, then: @escaping @MainActor () -> Void) {
        model.host.alerts.alert("Push \(branch) to origin?", message: "This sends its commits to the remote.", actions: [
            MGAlertAction(label: "Push") { then() },
            .cancel(),
        ])
    }

    /// A pull request's state in words, the role of its colour, and whether its checks are running.
    package static func pullRequestState(_ pr: PRInfo) -> (String, String, Bool) {
        if pr.state == "MERGED" { return ("Merged", "accent", false) }
        if pr.state == "CLOSED" { return ("Closed", "secondary", false) }
        if pr.draft { return ("Draft", "secondary", false) }
        if pr.failed > 0 { return ("\(pr.failed) failed", "destructive", false) }
        if pr.pending > 0 { return ("Checks running", "secondary", true) }
        if pr.passed > 0 { return ("Checks passed", "success", false) }
        return ("Open", "secondary", false)
    }

    package static func pullRequestHelp(_ pr: PRInfo) -> String {
        var s = pr.title
        if pr.review == "APPROVED" { s += " · approved" }
        if pr.review == "CHANGES_REQUESTED" { s += " · changes requested" }
        return s
    }
}

/// What kind of viewer a file gets.
package enum PreviewKind: Equatable {
    case image, video, audio, model3d, pdf, markdown, text, other

    package static let videoExtensions: Set<String> = ["mp4", "mov", "m4v", "webm", "avi", "mkv"]

    /// By the file's type; files of no known kind are read as text when they have no NUL bytes.
    package static func of(_ url: URL) -> PreviewKind {
        let ext = url.pathExtension.lowercased()
        if ["md", "markdown", "mdown"].contains(ext) { return .markdown }
        if videoExtensions.contains(ext) { return .video }
        if ["glb", "usdz"].contains(ext) { return .model3d }
        // Extensions TypeScript shares with MPEG transport streams (which the system calls video): text is code.
        if ["ts", "mts", "cts"].contains(ext), looksLikeText(url) { return .text }
        if let t = UTType(filenameExtension: ext) {
            if t.conforms(to: .pdf) { return .pdf }
            if t.conforms(to: .image) { return .image }
            if t.conforms(to: .movie) || t.conforms(to: .video) { return .video }
            if t.conforms(to: .audio) { return .audio }
            if t.conforms(to: .rtf) || t.conforms(to: .rtfd) || t.conforms(to: .webArchive) { return .other }
            if t.conforms(to: .text) || t.conforms(to: .sourceCode) || t.conforms(to: .json)
                || t.conforms(to: .xml) || t.conforms(to: .propertyList) { return .text }
            if t.conforms(to: .archive) || t.conforms(to: .executable) || t.conforms(to: .presentation)
                || t.conforms(to: .spreadsheet) { return .other }
        }
        return looksLikeText(url) ? .text : .other
    }

    /// No NUL byte in its first 8 KB (an empty file counts as text).
    static func looksLikeText(_ url: URL) -> Bool {
        guard let h = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? h.close() }
        let head = (try? h.read(upToCount: 8192)) ?? Data()
        return !head.contains(0)
    }
}


extension ChatsModel {
    /// The chat's web page (made the first time it's needed; the address it last showed is loaded again).
    package func webPage(_ doc: ChatDocument) -> ChatWebPage {
        if let p = doc.webPage { return p }
        let p = ChatWebPage()
        p.onNavigate = { [weak self, weak doc] url in
            guard let self, let doc, doc.transcript.browserURL != url.absoluteString else { return }
            doc.transcript.browserURL = url.absoluteString
            self.saveChat(doc)
        }
        doc.webPage = p
        if let s = doc.transcript.browserURL, let u = URL(string: s) { p.load(u) }
        return p
    }

    /// Shows `url` in the chat's Browser tab.
    package func openWebPage(_ doc: ChatDocument, _ url: URL) {
        guard doc.isCoding else { NSWorkspace.shared.open(url); return }
        let page = webPage(doc)
        page.load(url)
        doc.transcript.browserURL = url.absoluteString
        showSidePanel(doc, .web)
    }

    /// `open_page`: shows `url` in the Browser tab, waits for it to load (30 s at most), and reads its title, visible
    /// text and (if asked) a screenshot.
    package func agentOpenPage(_ doc: ChatDocument, _ url: URL, screenshot: Bool) async -> PageView {
        guard doc.isCoding else { return PageView(url: url.absoluteString, error: "this chat has no browser") }
        let page = webPage(doc)
        let before = page.settled
        openWebPage(doc, url)
        let start = Date()
        while page.settled == before, !Task.isCancelled, Date().timeIntervalSince(start) < 30 {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        let shown = page.url?.absoluteString ?? url.absoluteString
        if let e = page.error { return PageView(url: shown, title: page.title, error: e) }
        if page.settled == before {
            return PageView(url: shown, title: page.title, error: "the page didn't finish loading in 30 seconds")
        }
        // Scripts often draw the page just after it loads.
        try? await Task.sleep(nanoseconds: 400_000_000)
        let text = (try? await page.view.evaluateJavaScript("document.body ? document.body.innerText : ''")) as? String
        var image: String?
        // The Browser tab may only now be placing the page in the window (a frame of its tree, then main).
        if screenshot {
            let shown = Date()
            while page.view.window == nil, !Task.isCancelled, Date().timeIntervalSince(shown) < 3 {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }
        if screenshot, page.view.window != nil, let shot = try? await page.view.takeSnapshot(configuration: nil) {
            image = Self.jpegDataURL(shot, maxWidth: 1280)
        }
        return PageView(url: page.url?.absoluteString ?? shown, title: page.title, text: text ?? "", image: image)
    }

    /// An image as a JPEG `data:` URL, scaled down to `maxWidth` points at most.
    static func jpegDataURL(_ image: NSImage, maxWidth: CGFloat) -> String? {
        let scale = min(1, maxWidth / max(image.size.width, 1))
        let size = NSSize(width: (image.size.width * scale).rounded(), height: (image.size.height * scale).rounded())
        guard size.width > 0, size.height > 0,
              let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(origin: .zero, size: size))
        NSGraphicsContext.restoreGraphicsState()
        guard let data = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.8]) else { return nil }
        return "data:image/jpeg;base64," + data.base64EncodedString()
    }

    /// Empties the Browser tab (and forgets its page).
    package func closeWebPage(_ doc: ChatDocument) {
        doc.webPage?.view.stopLoading()
        doc.webPage?.view.removeFromSuperview()
        doc.webPage = nil
        doc.transcript.browserURL = nil
        saveChat(doc)
    }
}
