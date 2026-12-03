import AppKit
import AIStudioLibrary
import SwiftUI

// The design system's Tooltip in place of `.help`: a short label on tooltip glass after the pointer rests, or a hover
// card for longer text. Like the system's, a second tooltip right after the first comes up at once.

@MainActor
package final class MGTooltipController {
    package static let delay: TimeInterval = 0.8
    package static let quickDelay: TimeInterval = 0.1

    private let panel: MGFloatingPanel = {
        let p = MGFloatingPanel()
        p.level = .floating
        return p
    }()
    private var timer: Timer?
    private var owner: UUID?
    private var hiddenAt = Date.distantPast
    private var monitor: Any?
    /// The text on screen (for tests).
    package private(set) var shownText: String?

    package var isShown: Bool { shownText != nil }

    /// The pointer entered a view with a tooltip.
    package func enter(_ id: UUID, text: String, window: NSWindow?) {
        guard !text.isEmpty else { return }
        timer?.invalidate()
        owner = id
        let quick = isShown || Date().timeIntervalSince(hiddenAt) < 0.5
        if isShown { hide() }
        timer = Timer.scheduledTimer(withTimeInterval: quick ? Self.quickDelay : Self.delay, repeats: false) { [weak self, weak window] _ in
            MainActor.assumeIsolated {
                guard let self, self.owner == id, NSApp.isActive, !MGFloating.shared.isMenuOpen else { return }
                self.show(text, at: NSEvent.mouseLocation, window: window)
            }
        }
    }

    /// The pointer left it.
    package func exit(_ id: UUID) {
        guard owner == id else { return }
        owner = nil
        timer?.invalidate()
        hide()
    }

    package func show(_ text: String, at point: CGPoint, window: NSWindow?) {
        let size = Self.size(of: text)
        let frame = SurfacePlacement.tooltip(at: point, size: size, screen: mgScreen(containing: point))
        panel.show(MGTooltipView(text: text, card: Self.isCard(text)), surface: frame, parent: window, interactive: false)
        shownText = text
        if monitor == nil {
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown,
                                                                  .keyDown, .scrollWheel]) { [weak self] e in
                MainActor.assumeIsolated {
                    self?.owner = nil
                    self?.hide()
                }
                return e
            }
        }
    }

    package func hide() {
        timer?.invalidate()
        if isShown { hiddenAt = Date() }
        shownText = nil
        panel.hide()
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    package static func isCard(_ text: String) -> Bool { text.contains("\n") || text.count > 60 }

    /// One line on callout glass (8 by 4 padding), or a card at most 420 wide (8 by 6).
    package static func size(of text: String) -> CGSize {
        let font = MGType.callout.nsFont
        if !isCard(text) {
            let s = (text as NSString).size(withAttributes: [.font: font])
            return CGSize(width: ceil(s.width) + 16, height: ceil(s.height) + 8)
        }
        let r = (text as NSString).boundingRect(with: CGSize(width: 420 - 16, height: 2000),
                                                options: [.usesLineFragmentOrigin, .usesFontLeading],
                                                attributes: [.font: font])
        return CGSize(width: min(ceil(r.width) + 16, 420), height: ceil(r.height) + 12)
    }
}

package struct MGTooltipView: View {
    package let text: String
    package let card: Bool
    package init(text: String, card: Bool) { self.text = text; self.card = card }

    package var body: some View {
        let radius = card ? 8 : MGRadius.md
        Text(text)
            .font(.mgCallout)
            .foregroundStyle(MG.label)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.vertical, card ? 6 : 4)
            .mgGlass(.tooltip, radius: radius)
            .mgHairline(RoundedRectangle(cornerRadius: radius, style: .continuous))
    }
}

private struct MGHelpModifier: ViewModifier {
    let text: String
    @State private var id = UUID()

    // No anchor view: the tooltip shows at the pointer, and its window is the one under the pointer. An AppKit anchor
    // view under every button with a tooltip made long chats (three per message) slow to open and scroll.
    func body(content: Content) -> some View {
        content
            .onHover { inside in
                if inside { MGFloating.shared.tooltip.enter(id, text: text, window: Self.windowUnderPointer()) }
                else { MGFloating.shared.tooltip.exit(id) }
            }
            .onDisappear { MGFloating.shared.tooltip.exit(id) }
            .accessibilityHint(text)
    }
}

extension MGHelpModifier {
    @MainActor static func windowUnderPointer() -> NSWindow? {
        let n = NSWindow.windowNumber(at: NSEvent.mouseLocation, belowWindowWithWindowNumber: 0)
        return NSApp.window(withWindowNumber: n) ?? NSApp.keyWindow
    }
}

extension View {
    /// A design-system tooltip (the `.help` of this app).
    package func mgHelp(_ text: String) -> some View { modifier(MGHelpModifier(text: text)) }
}
