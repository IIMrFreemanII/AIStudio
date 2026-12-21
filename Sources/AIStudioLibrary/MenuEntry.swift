import Foundation

/// One entry of a menu, as data with its action: how model code and the app's bridges describe a menu, with no UI of
/// its own. Whatever shows the menu draws it: the MetalGraphics surfaces through their bridges (`ChatMirror.entries`
/// turns these into `ChatMenuEntry`s), the menu bar through the shell.
public struct MenuEntry {
    public enum Kind {
        case action(@MainActor () -> Void)
        case submenu([MenuEntry])
        case separator
        case header
    }

    public var kind: Kind
    public var title = ""
    /// An SF Symbol beside the title, where the menu draws one.
    public var icon: String? = nil
    public var checked = false
    public var enabled = true
    public var destructive = false

    public init(kind: Kind, title: String = "", icon: String? = nil, checked: Bool = false, enabled: Bool = true,
                destructive: Bool = false) {
        self.kind = kind
        self.title = title
        self.icon = icon
        self.checked = checked
        self.enabled = enabled
        self.destructive = destructive
    }

    public static func button(_ title: String, icon: String? = nil, checked: Bool = false, enabled: Bool = true,
                              destructive: Bool = false, action: @escaping @MainActor () -> Void) -> MenuEntry {
        MenuEntry(kind: .action(action), title: title, icon: icon, checked: checked, enabled: enabled,
                  destructive: destructive)
    }

    /// A submenu; disabled when it has no entries.
    public static func menu(_ title: String, icon: String? = nil, enabled: Bool = true,
                            @MenuEntryBuilder _ entries: () -> [MenuEntry]) -> MenuEntry {
        let sub = entries()
        return MenuEntry(kind: .submenu(sub), title: title, icon: icon, enabled: enabled && !sub.isEmpty)
    }

    public static var divider: MenuEntry { MenuEntry(kind: .separator) }
    public static func header(_ title: String) -> MenuEntry { MenuEntry(kind: .header, title: title) }

    public var isSeparator: Bool { if case .separator = kind { return true } else { return false } }
    public var isHeader: Bool { if case .header = kind { return true } else { return false } }
    public var submenu: [MenuEntry]? { if case .submenu(let s) = kind { return s } else { return nil } }
}

@resultBuilder
public enum MenuEntryBuilder {
    public static func buildExpression(_ entry: MenuEntry) -> [MenuEntry] { [entry] }
    public static func buildExpression(_ entries: [MenuEntry]) -> [MenuEntry] { entries }
    public static func buildBlock(_ parts: [MenuEntry]...) -> [MenuEntry] { parts.flatMap { $0 } }
    public static func buildOptional(_ part: [MenuEntry]?) -> [MenuEntry] { part ?? [] }
    public static func buildEither(first part: [MenuEntry]) -> [MenuEntry] { part }
    public static func buildEither(second part: [MenuEntry]) -> [MenuEntry] { part }
    public static func buildArray(_ parts: [[MenuEntry]]) -> [MenuEntry] { parts.flatMap { $0 } }
}
