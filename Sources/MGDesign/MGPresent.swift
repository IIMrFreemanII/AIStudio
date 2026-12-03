import AppKit
import SwiftUI

// Alerts, confirmation dialogs, prompts and sheets drawn by the design system inside the window: a Scrim dims the
// window and centres the Alert or Sheet on it. The window underneath is disabled while one is up, so its buttons and
// keyboard shortcuts can't fire through.

package struct MGAlertAction {
    package enum Role { case cancel, destructive }
    package var label: String
    package var role: Role? = nil
    package var action: @MainActor () -> Void = {}

    package init(label: String, role: Role? = nil, action: @escaping @MainActor () -> Void = {}) {
        self.label = label; self.role = role; self.action = action
    }

    package static func cancel(_ label: String = "Cancel", action: @escaping @MainActor () -> Void = {}) -> MGAlertAction {
        MGAlertAction(label: label, role: .cancel, action: action)
    }
    package static func destructive(_ label: String, action: @escaping @MainActor () -> Void) -> MGAlertAction {
        MGAlertAction(label: label, role: .destructive, action: action)
    }
}

/// Closes the sheet it's read in (the presenter's version of SwiftUI's `dismiss`).
package struct MGDismissAction {
    package var run: @MainActor () -> Void = {}
    @MainActor package func callAsFunction() { run() }
}

extension EnvironmentValues {
    @Entry package var mgDismiss = MGDismissAction()
}

@MainActor @Observable
package final class MGPresenter {
    package enum Kind {
        /// Two actions or fewer side by side (Cancel on the left), more stacked.
        case alert
        /// Always stacked; Cancel is added when there's none.
        case dialog
    }

    package struct Entry: Identifiable {
        package let id: String
        package var kind: Kind? = nil
        package var title = ""
        package var message: String? = nil
        package var actions: [MGAlertAction] = []
        package var sheet: AnyView? = nil
        package var onDismiss: (@MainActor () -> Void)? = nil
    }

    package private(set) var stack: [Entry] = []

    package init() {}

    package var isPresenting: Bool { !stack.isEmpty }
    package var top: Entry? { stack.last }

    /// Shows an alert. The first action without a role is the default (prominent, Return); Cancel answers Esc.
    package func alert(_ title: String, message: String? = nil, actions: [MGAlertAction]) {
        push(Entry(id: "alert-\(UUID().uuidString)", kind: .alert, title: title, message: message,
                   actions: actions.isEmpty ? [MGAlertAction(label: "OK")] : actions))
    }

    package func confirm(_ title: String, message: String? = nil, actions: [MGAlertAction]) {
        var all = actions
        if !all.contains(where: { $0.role == .cancel }) { all.append(.cancel()) }
        push(Entry(id: "dialog-\(UUID().uuidString)", kind: .dialog, title: title, message: message, actions: all))
    }

    /// Shows `content` as a sheet; `id` keeps one sheet per id.
    package func present<Content: View>(id: String, onDismiss: (@MainActor () -> Void)? = nil, @ViewBuilder _ content: () -> Content) {
        guard !stack.contains(where: { $0.id == id }) else { return }
        push(Entry(id: id, sheet: AnyView(content()), onDismiss: onDismiss))
    }

    package func dismiss(_ id: String) {
        guard let i = stack.firstIndex(where: { $0.id == id }) else { return }
        let e = stack.remove(at: i)
        e.onDismiss?()
    }

    /// Runs an alert's action after taking the alert down.
    package func choose(_ action: MGAlertAction, in id: String) {
        stack.removeAll { $0.id == id }
        action.action()
    }

    private func push(_ e: Entry) {
        MGFloating.shared.closeAll()
        MGFloating.shared.tooltip.hide()
        withAnimation(.easeOut(duration: 0.16)) { stack.append(e) }
    }
}

/// Puts a presenter in the environment and draws its alerts and sheets over the content.
private struct MGPresentationHost: ViewModifier {
    let presenter: MGPresenter

    func body(content: Content) -> some View {
        content
            .disabled(presenter.isPresenting)
            .overlay {
                if !presenter.stack.isEmpty {
                    ZStack {
                        MG.scrim.ignoresSafeArea()
                            .contentShape(Rectangle())
                            .onTapGesture {}
                        ForEach(presenter.stack) { entry in
                            let topmost = entry.id == presenter.top?.id
                            Group {
                                if let kind = entry.kind {
                                    MGAlertView(entry: entry, kind: kind, presenter: presenter)
                                } else if let sheet = entry.sheet {
                                    sheet
                                        .environment(\.mgDismiss, MGDismissAction { presenter.dismiss(entry.id) })
                                        .mgSheetChrome()
                                }
                            }
                            .disabled(!topmost)
                            .opacity(topmost ? 1 : 0)
                            .transition(.scale(scale: 0.96).combined(with: .opacity))
                        }
                        .padding(40)
                    }
                }
            }
            .environment(presenter)
    }
}

extension View {
    /// The design system's Sheet around this content: sheet glass, radius 12, a hairline and the sheet shadow.
    package func mgSheetChrome() -> some View {
        mgGlass(.sheet, radius: MGRadius.xl)
            .clipShape(RoundedRectangle(cornerRadius: MGRadius.xl, style: .continuous))
            .mgHairline(RoundedRectangle(cornerRadius: MGRadius.xl, style: .continuous))
            .background(RoundedRectangle(cornerRadius: MGRadius.xl).fill(MG.windowBackground.opacity(0.01)).mgShadow(MGShadow.sheet))
    }

    /// The window's presenter for alerts and sheets (put on each window's content, inside its environment).
    package func mgPresentationHost(_ presenter: MGPresenter) -> some View {
        modifier(MGPresentationHost(presenter: presenter))
    }
}

/// The design system's Alert and ConfirmationDialog: a 260-wide sheet, title centred, message, full-width buttons.
package struct MGAlertView: View {
    package let entry: MGPresenter.Entry
    package let kind: MGPresenter.Kind
    package let presenter: MGPresenter

    package var stacked: Bool { kind == .dialog || entry.actions.count > 2 }

    /// Cancel on the left when side by side; last when stacked.
    package var ordered: [MGAlertAction] {
        let cancel = entry.actions.filter { $0.role == .cancel }
        let rest = entry.actions.filter { $0.role != .cancel }
        return stacked ? rest + cancel : cancel + rest
    }

    package var defaultIndex: Int? { ordered.firstIndex { $0.role == nil } }

    package var body: some View {
        VStack(spacing: 12) {
            if !entry.title.isEmpty {
                Text(entry.title).font(.mgHeadline).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let message = entry.message {
                Text(message).font(.mgCallout).foregroundStyle(MG.secondaryLabel).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            let layout = stacked ? AnyLayout(VStackLayout(spacing: 6)) : AnyLayout(HStackLayout(spacing: 8))
            layout {
                ForEach(ordered.indices, id: \.self) { i in
                    let a = ordered[i]
                    let isDefault = i == defaultIndex
                    Button { presenter.choose(a, in: entry.id) } label: { Text(a.label).frame(maxWidth: .infinity) }
                        .buttonStyle(.mg(isDefault ? .prominent : .bordered, destructive: a.role == .destructive))
                        .keyboardShortcut(isDefault ? .defaultAction : a.role == .cancel ? .cancelAction : nil)
                }
            }
            .padding(.top, 4)
        }
        .padding(20)
        .frame(width: 260)
        .mgGlass(.sheet, radius: MGRadius.xl)
        .mgHairline(RoundedRectangle(cornerRadius: MGRadius.xl, style: .continuous))
    }
}

// MARK: - declarative presentation

private struct MGSheetModifier<Sheet: View>: ViewModifier {
    @Binding var isPresented: Bool
    let id: String
    var onDismiss: (() -> Void)?
    @ViewBuilder var sheet: () -> Sheet
    @Environment(MGPresenter.self) private var presenter: MGPresenter?

    func body(content: Content) -> some View {
        content
            .onChange(of: isPresented, initial: true) { _, shown in
                guard let presenter else { return }
                if shown {
                    presenter.present(id: id, onDismiss: {
                        isPresented = false
                        onDismiss?()
                    }, sheet)
                } else {
                    presenter.dismiss(id)
                }
            }
    }
}

private struct MGItemSheetModifier<Item: Identifiable, Sheet: View>: ViewModifier {
    @Binding var item: Item?
    let id: String
    @ViewBuilder var sheet: (Item) -> Sheet
    @Environment(MGPresenter.self) private var presenter: MGPresenter?

    func body(content: Content) -> some View {
        content
            .onChange(of: item?.id, initial: true) { old, new in
                guard let presenter else { return }
                if old != nil, old != new { presenter.dismiss(id) }
                if let current = item {
                    presenter.present(id: id, onDismiss: { if item?.id == current.id { item = nil } }) { sheet(current) }
                } else {
                    presenter.dismiss(id)
                }
            }
    }
}

private struct MGAlertModifier: ViewModifier {
    @Binding var isPresented: Bool
    let title: String
    let message: String?
    let kind: MGPresenter.Kind
    let actions: () -> [MGAlertAction]
    @Environment(MGPresenter.self) private var presenter: MGPresenter?

    func body(content: Content) -> some View {
        content
            .onChange(of: isPresented) { _, shown in
                guard shown, let presenter else { return }
                let wrapped = actions().map { a in
                    MGAlertAction(label: a.label, role: a.role) { isPresented = false; a.action() }
                }
                if kind == .alert { presenter.alert(title, message: message, actions: wrapped) }
                else { presenter.confirm(title, message: message, actions: wrapped) }
            }
    }
}

extension View {
    package func mgSheet<Content: View>(_ id: String, isPresented: Binding<Bool>, onDismiss: (() -> Void)? = nil,
                                @ViewBuilder content: @escaping () -> Content) -> some View {
        modifier(MGSheetModifier(isPresented: isPresented, id: id, onDismiss: onDismiss, sheet: content))
    }

    package func mgSheet<Item: Identifiable, Content: View>(_ id: String, item: Binding<Item?>,
                                                    @ViewBuilder content: @escaping (Item) -> Content) -> some View {
        modifier(MGItemSheetModifier(item: item, id: id, sheet: content))
    }

    package func mgAlert(_ title: String, isPresented: Binding<Bool>, message: String? = nil,
                 actions: @escaping () -> [MGAlertAction]) -> some View {
        modifier(MGAlertModifier(isPresented: isPresented, title: title, message: message, kind: .alert, actions: actions))
    }

    package func mgConfirmationDialog(_ title: String, isPresented: Binding<Bool>, message: String? = nil,
                              actions: @escaping () -> [MGAlertAction]) -> some View {
        modifier(MGAlertModifier(isPresented: isPresented, title: title, message: message, kind: .dialog, actions: actions))
    }
}

// MARK: - prompt

/// A Sheet asking for one line of text (rename and the like).
package struct MGPromptSheet: View {
    package let title: String
    package var message: String? = nil
    package var actionTitle = "OK"
    @State package var text: String
    package let onCommit: (String) -> Void
    @Environment(\.mgDismiss) private var dismiss
    @FocusState private var focused: Bool

    package init(title: String, message: String? = nil, actionTitle: String = "OK", text: String, onCommit: @escaping (String) -> Void) {
        self.title = title; self.message = message; self.actionTitle = actionTitle
        _text = State(initialValue: text)
        self.onCommit = onCommit
    }

    package var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title).font(.mgHeadline)
            if let message { Text(message).font(.mgCallout).foregroundStyle(MG.secondaryLabel) }
            TextField("", text: $text)
                .focused($focused)
                .onSubmit { commit() }
            HStack(spacing: 8) {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(actionTitle) { commit() }
                    .buttonStyle(.mg(.prominent))
                    .keyboardShortcut(.defaultAction)
                    .disabled(text.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 320)
        .onAppear { focused = true }
    }

    package func commit() {
        let t = text.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return }
        dismiss()
        onCommit(t)
    }
}
