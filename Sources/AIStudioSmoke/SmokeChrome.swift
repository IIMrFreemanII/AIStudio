import AIStudioAppCore
import AppKit
import GraphRuntime
import AIStudioLibrary
import MGDesign
import SwiftUI

/// `--smoke-chrome` (no model needed; a throwaway library): `MGDesign`'s own chrome driven with real events posted to
/// the app's queue — tooltips, a pop-up menu in a popover — and that no system menu ever opens. The tree's chrome (the
/// canvas's menus, the title bar, alerts, the save picker) moved to `--smoke-metalgraphics` (`SmokeTreeChrome`),
/// driven through automation's input; these go with `MGDesign` (phase 6.5).
@MainActor
enum SmokeChrome {
    static func run(_ model: AppModel) async -> Bool {
        func say(_ s: String) { print("[smoke] \(s)"); fflush(stdout) }
        var failures: [String] = []
        func check(_ ok: Bool, _ what: String) {
            say((ok ? "✓ " : "✗ ") + what)
            if !ok { failures.append(what) }
        }
        func settle(_ s: Double = 0.35) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }
        var nativeMenus = 0
        let observer = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil,
                                                              queue: .main) { note in
            // The menu bar tracks too when it's used; only context and pop-up menus count.
            if let m = note.object as? NSMenu, m !== NSApp.mainMenu, m.supermenu == nil { nativeMenus += 1 }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        AppDefaults.shared.set(SidebarPanel.workflows.rawValue, forKey: "sidebarPanel")
        AppDefaults.shared.set(true, forKey: "sidebarOpen")
        await settle(1.5)
        guard let window = NSApp.windows.first(where: { !($0 is MGFloatingPanel) && $0.isVisible && $0.frame.width >= 900 }) else {
            say("no main window"); return false
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        await settle(0.6)
        say("window \(Int(window.frame.width))×\(Int(window.frame.height)), active \(NSApp.isActive)")

        // MARK: events

        func post(_ type: NSEvent.EventType, _ screen: CGPoint, flags: NSEvent.ModifierFlags = [], clicks: Int = 1) {
            let p = window.convertPoint(fromScreen: screen)
            if let e = NSEvent.mouseEvent(with: type, location: p, modifierFlags: flags,
                                          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                          context: nil, eventNumber: 0, clickCount: clicks, pressure: 1) {
                NSApp.postEvent(e, atStart: false)
            }
        }
        func click(_ p: CGPoint, clicks: Int = 1) async {
            post(.leftMouseDown, p, clicks: clicks); post(.leftMouseUp, p, clicks: clicks); await settle()
        }
        func key(_ code: UInt16, _ chars: String) async {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                if let e = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [],
                                            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                            context: nil, characters: chars, charactersIgnoringModifiers: chars,
                                            isARepeat: false, keyCode: code) {
                    NSApp.postEvent(e, atStart: false)
                }
            }
            await settle(0.25)
        }

        // The tree's chrome (the canvas's menus and their keys, the title bar, a card's and a wire's menus, F, the
        // window's alert, the save picker) is checked by --smoke-metalgraphics, through automation's input
        // (SmokeTreeChrome): those checks pass with the screen locked. What is left here is MGDesign's own.

        // MARK: tooltips

        MGFloating.shared.tooltip.enter(UUID(), text: "Queue the current workflow (⌘↩)", window: window)
        await settle(1.1)
        if NSApp.isActive {
            check(MGFloating.shared.tooltip.shownText == "Queue the current workflow (⌘↩)", "a tooltip shows after the delay")
            post(.leftMouseDown, CGPoint(x: window.frame.midX, y: window.frame.minY + 40))
            post(.leftMouseUp, CGPoint(x: window.frame.midX, y: window.frame.minY + 40))
            await settle()
            check(!MGFloating.shared.tooltip.isShown, "a click hides it")
        } else {
            say("– tooltip check skipped: the app is in the background")
        }

        model.selection = []
        model.selectedGroup = nil
        MGFloating.shared.closeAll()
        await settle(0.6)

        // MARK: a pop-up menu inside a popover (the 3D object's Make 3D… and Adjust… popovers)

        // A pop-up button in a popover opens its menu from the popover's panel. Before, that closed (and forgot) the
        // popover, the menu brought its panel back untracked, and Esc no longer closed it.
        let anchorRect = CGRect(x: window.frame.midX - 40, y: window.frame.midY, width: 80, height: 24)
        func popoverWithMenu() async -> MGFloatingPanel? {
            MGFloating.shared.openPopover(Text("Popover").padding(), size: CGSize(width: 240, height: 140), below: anchorRect,
                                          in: window) {}
            await settle()
            guard let panel = MGFloating.shared.popover?.panel else { return nil }
            let inside = CGRect(x: panel.surfaceFrame.minX + 20, y: panel.surfaceFrame.maxY - 60, width: 100, height: 22)
            MGFloating.shared.openMenu([.button("2K") {}, .button("4K") {}], below: inside, in: panel)
            await settle()
            return panel
        }
        if let panel = await popoverWithMenu() {
            check(MGFloating.shared.isMenuOpen && MGFloating.shared.isPopoverOpen && panel.isVisible,
                  "a menu opened from a popover leaves the popover open under it")
            await key(53, "\u{1B}")
            check(!MGFloating.shared.isMenuOpen && MGFloating.shared.isPopoverOpen && panel.isVisible,
                  "Esc closes the menu, the popover stays")
            await key(53, "\u{1B}")
            check(!MGFloating.shared.isPopoverOpen && !panel.isVisible, "a second Esc closes the popover")
        } else {
            check(false, "the test popover opened")
        }
        if let panel = await popoverWithMenu() {
            await key(125, "\u{F701}")
            await key(125, "\u{F701}")
            await key(36, "\r")
            check(MGFloating.shared.isPopoverOpen && panel.isVisible, "choosing in the menu keeps the popover")
            _ = await popoverWithMenu()
            if let p = MGFloating.shared.popover?.panel {
                await click(CGPoint(x: p.surfaceFrame.midX, y: p.surfaceFrame.minY + 12))
                check(!MGFloating.shared.isMenuOpen && MGFloating.shared.isPopoverOpen,
                      "a click on the popover around its menu closes just the menu")
            }
            await click(CGPoint(x: window.frame.minX + 60, y: window.frame.minY + 60))
            check(!MGFloating.shared.isPopoverOpen, "a click outside closes the popover")
        } else {
            check(false, "the test popover opened again")
        }
        MGFloating.shared.closeAll()

        check(nativeMenus == 0, "no system context or pop-up menu opened (\(nativeMenus))")
        say(failures.isEmpty ? "all chrome checks passed" : "\(failures.count) failed: \(failures.joined(separator: "; "))")
        return failures.isEmpty
    }
}
