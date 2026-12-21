import AIStudioLibrary
import Foundation
import MetalGraphicsLib
import MGSurfaces

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// The main window's alerts (docs/metalgraphics-migration-plan.md, phase 5.11): what model code asks through
/// `AlertPresenting` (`AppModel.alerts`) goes into the window's alert slot (`MainWindowModel.alert*`), which the tree
/// draws with the library's `.alert` (or `.confirmationDialog`) as a sheet on the window. A button's answer comes back
/// as `MainWindowAction.answerAlert` and runs its action on main; Escape runs the cancel button, or closes an alert
/// with none. A second alert asked while one is up waits in a queue and shows once the first has closed.
@MainActor
package final class WindowAlerts: AlertPresenting {
    struct Pending {
        var id: Int
        var title: String
        var message: String
        var confirm: Bool
        var actions: [AlertAction]
    }

    private let store: MainWindowStore
    private var window: MainWindowModel { self.store.model }
    private var current: Pending?
    private var queue: [Pending] = []
    private var nextID = 1
    private var writing = false
    private var watcher: ModelWatcher?

    package init(store: MainWindowStore = .shared) {
        self.store = store
    }

    /// Watches the tree's writes (Escape, a click outside), once the window is there.
    private func watch() {
        guard self.watcher == nil else { return }
        let watcher = ModelWatcher { [weak self] in self?.treeChanged() }
        self.store.model.__observers(named: "*").add(watcher, token: 0)
        self.watcher = watcher
    }

    // MARK: AlertPresenting

    package func alert(_ title: String, message: String?, actions: [AlertAction]) {
        self.ask(title, message: message, confirm: false, actions: actions.isEmpty ? [AlertAction(label: "OK")] : actions)
    }

    package func confirm(_ title: String, message: String?, actions: [AlertAction]) {
        var all = actions
        if !all.contains(where: { $0.role == .cancel }) { all.append(.cancel()) }
        self.ask(title, message: message, confirm: true, actions: all)
    }

    private func ask(_ title: String, message: String?, confirm: Bool, actions: [AlertAction]) {
        self.watch()
        let pending = Pending(id: self.nextID, title: title, message: message ?? "", confirm: confirm, actions: actions)
        self.nextID += 1
        if self.current == nil, self.queue.isEmpty, !self.window.alertShown, !self.window.confirmShown {
            self.show(pending)
        } else {
            self.queue.append(pending)
        }
    }

    private func show(_ p: Pending) {
        self.current = p
        self.writing = true
        defer { self.writing = false }
        put(self.window, \.alertID, p.id)
        put(self.window, \.alertTitle, p.title)
        put(self.window, \.alertMessage, p.message)
        put(self.window, \.alertButtons, p.actions.enumerated().map { i, a in
            WindowAlertButton(id: i, label: a.label, role: a.role == .cancel ? .cancel : a.role == .destructive ? .destructive : .plain)
        })
        if p.confirm { self.window.confirmShown = true } else { self.window.alertShown = true }
    }

    // MARK: Answers

    /// A button of the alert up (`MainWindowAction.answerAlert`): takes it down, then runs its action.
    package func answer(id: Int, button: Int) {
        guard let c = self.current, c.id == id, c.actions.indices.contains(button) else { return }
        self.current = nil
        self.writing = true
        put(self.window, \.alertShown, false)
        put(self.window, \.confirmShown, false)
        self.writing = false
        c.actions[button].action()
        self.showNextLater()
    }

    /// The tree took the alert down with no answer on its way (Escape with no cancel button, a click outside): the
    /// cancel button's action, if it has one.
    private func treeChanged() {
        guard !self.writing, let c = self.current, !self.window.alertShown, !self.window.confirmShown else { return }
        let id = c.id
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let c = self.current, c.id == id, !self.window.alertShown, !self.window.confirmShown else { return }
                self.current = nil
                c.actions.first { $0.role == .cancel }?.action()
                self.showNextLater()
            }
        }
    }

    /// The next alert in the queue, once the one answered has closed in the tree.
    private func showNextLater() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.current == nil, !self.queue.isEmpty else { return }
                if self.window.alertShown || self.window.confirmShown { self.showNextLater(); return }
                self.show(self.queue.removeFirst())
            }
        }
    }

    // MARK: Automation

    /// The alert up, for automation: its title, message, kind and buttons (label, role), and how many wait.
    package var pending: (id: Int, title: String, message: String, confirm: Bool, buttons: [(label: String, role: String)])? {
        guard let c = self.current else { return nil }
        return (c.id, c.title, c.message, c.confirm, c.actions.map {
            ($0.label, $0.role == .cancel ? "cancel" : $0.role == .destructive ? "destructive" : "")
        })
    }

    package var queued: Int { self.queue.count }

    /// Clicks a button of the alert up, by its label, as the tree's button does (through the window's store), for
    /// code that can't import MGSurfaces (the SwiftUI smoke checks). Whether there was such a button.
    @discardableResult package func press(_ label: String) -> Bool {
        guard let c = self.current, let i = c.actions.firstIndex(where: { $0.label == label }) else { return false }
        self.store.request(.answerAlert(id: c.id, button: i))
        return true
    }
}
