import Foundation

/// One button of an alert. The first one without a role is the default (Return); `.cancel` answers Escape.
public struct AlertAction {
    public enum Role { case cancel, destructive }
    public var label: String
    public var role: Role? = nil
    public var action: @MainActor () -> Void = {}

    public init(label: String, role: Role? = nil, action: @escaping @MainActor () -> Void = {}) {
        self.label = label; self.role = role; self.action = action
    }

    public static func cancel(_ label: String = "Cancel", action: @escaping @MainActor () -> Void = {}) -> AlertAction {
        AlertAction(label: label, role: .cancel, action: action)
    }
    public static func destructive(_ label: String, action: @escaping @MainActor () -> Void) -> AlertAction {
        AlertAction(label: label, role: .destructive, action: action)
    }
}

/// Where model code asks the user something or tells them something, with no UI of its own: the app draws it
/// (today the window's SwiftUI presenter, later the window's MetalGraphics tree; docs/metalgraphics-migration-plan.md,
/// phase 5.1).
@MainActor
public protocol AlertPresenting: AnyObject {
    /// An alert: two buttons or fewer side by side, more stacked; no buttons shows OK.
    func alert(_ title: String, message: String?, actions: [AlertAction])
    /// A confirmation: always stacked, with Cancel added when there's none.
    func confirm(_ title: String, message: String?, actions: [AlertAction])
}

extension AlertPresenting {
    public func alert(_ title: String, actions: [AlertAction]) { alert(title, message: nil, actions: actions) }
    public func confirm(_ title: String, actions: [AlertAction]) { confirm(title, message: nil, actions: actions) }
}
