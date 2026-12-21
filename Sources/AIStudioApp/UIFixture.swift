import AppKit

/// `AIStudioApp --ui-fixture`: a tiny standalone app for testing the `ui_*` tools' accessibility path (`--smoke-ui`
/// starts it as a child process). It runs before any of AIStudio's startup: no models, stores, servers or user data.
/// Plain AppKit, so the accessibility API sees every control: a Name field, a Count button and its count, an Enabled
/// checkbox, and a list long enough to scroll.
package enum UIFixture {
    /// The list's rows, long enough to scroll: Apple, Banana, Cherry, then Item 4…Item 40.
    package static let rows = ["Apple", "Banana", "Cherry"] + (4...40).map { "Item \($0)" }

    @MainActor static func run() -> Never {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        app.mainMenu = menu()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 300),
                              styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "UI Fixture"
        let content = FixtureView()
        window.contentView = content
        window.center()
        window.isReleasedWhenClosed = false
        window.makeKeyAndOrderFront(nil)
        app.activate(ignoringOtherApps: true)
        withExtendedLifetime(content) { app.run() }
        exit(0)
    }

    /// The app and Edit menus a real app has: without them ⌘A, ⌘C, ⌘V and ⌘Z do nothing in a text field.
    @MainActor private static func menu() -> NSMenu {
        let bar = NSMenu()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit UI Fixture", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        for sub in [appMenu, edit] {
            let item = NSMenuItem()
            item.submenu = sub
            bar.addItem(item)
        }
        return bar
    }
}

/// The fixture's one view: the controls in a column, 16 points in, 12 apart.
@MainActor
private final class FixtureView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    private var count = 0
    private let countLabel = NSTextField(labelWithString: "Count: 0")

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 420, height: 300))
        let name = NSTextField()
        name.placeholderString = "Name"
        name.setAccessibilityLabel("Name")
        let button = NSButton(title: "Count", target: nil, action: nil)
        button.target = self
        button.action = #selector(countUp)
        let toggle = NSButton(checkboxWithTitle: "Enabled", target: nil, action: nil)

        let table = NSTableView()
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("row"))
        column.width = 380
        table.addTableColumn(column)
        table.headerView = nil
        table.dataSource = self
        table.delegate = self
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder

        let row = NSStackView(views: [button, self.countLabel])
        row.orientation = .horizontal
        let stack = NSStackView(views: [name, row, toggle, scroll])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        stack.translatesAutoresizingMaskIntoConstraints = false
        self.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: self.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: self.trailingAnchor),
            stack.topAnchor.constraint(equalTo: self.topAnchor),
            name.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32),
            scroll.heightAnchor.constraint(equalToConstant: 100),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    @objc private func countUp() {
        self.count += 1
        self.countLabel.stringValue = "Count: \(self.count)"
    }

    func numberOfRows(in tableView: NSTableView) -> Int { UIFixture.rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        NSTextField(labelWithString: UIFixture.rows[row])
    }
}
