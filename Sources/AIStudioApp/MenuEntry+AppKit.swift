import AIStudioLibrary
import AppKit
import MetalGraphicsLib

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

extension MenuEntry {
    /// The entries as the menu bar's items (`AppMenuItem`, built into `NSMenuItem`s each time their menu opens): what
    /// the menu bar's dynamic submenus show (Graph ▸ Add to Workflow, Align). Separators at either end or in a run
    /// are dropped, as a menu shows them; a header is a disabled line; a submenu with no entries is disabled.
    static func menuItems(_ entries: [MenuEntry]) -> [AppMenuItem] {
        var items: [AppMenuItem] = []
        for entry in entries {
            switch entry.kind {
            case .separator:
                if let last = items.last, !last.isSeparator { items.append(.separator) }
            case .header:
                items.append(AppMenuItem(entry.title, enabled: false))
            case .action(let run):
                items.append(AppMenuItem(entry.title, enabled: entry.enabled, checked: entry.checked, action: run))
            case .submenu(let children):
                let built = menuItems(children)
                // An item with children and no action opens its submenu; with none it is a disabled line.
                items.append(built.isEmpty || !entry.enabled
                    ? AppMenuItem(entry.title, enabled: false)
                    : AppMenuItem(entry.title, checked: entry.checked, children: built))
            }
        }
        while items.last?.isSeparator == true { items.removeLast() }
        return items
    }
}
