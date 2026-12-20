import AIStudioLibrary
import AppKit
import ChatKit
import MGDesign
import MGSurfaces
import SwiftUI

// Spike (4.7, not merged): the SwiftUI side. This file imports SwiftUI only.

/// A pane of SwiftUI controls to try inside the tree: fields, a text editor, a menu, a popover, an `.mgSheet` (on
/// the pane's own presenter and on the window-wide one), a picker, a long list.
struct SpikeTestPane: View {
    @Environment(MGPresenter.self) private var presenter: MGPresenter?
    let windowPresenter: MGPresenter
    @State private var field = ""
    @State private var notes = "Multi-line: type here, Return makes a new line."
    @State private var choice = "One"
    @State private var popover = false
    @State private var log: [String] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("SwiftUI test pane").font(.mgHeadline)
            TextField("SwiftUI field", text: $field).onSubmit { log.append("submit: \(field)") }
            TextEditor(text: $notes).frame(height: 70).border(MG.separator)
            HStack {
                Menu("SwiftUI Menu") {
                    Button("First") { log.append("menu: First") }
                    Button("Second") { log.append("menu: Second") }
                }
                .frame(width: 150)
                Button("Popover") { popover = true }
                    .popover(isPresented: $popover) {
                        VStack {
                            Text("A popover from inside the tree")
                            TextField("Popover field", text: $field).frame(width: 200)
                        }
                        .padding()
                    }
                Picker("", selection: $choice) { ForEach(["One", "Two", "Three"], id: \.self) { Text($0) } }
                    .frame(width: 100)
            }
            HStack {
                Button("Sheet in the pane") {
                    presenter?.present(id: "spike-pane") { SpikeSheet(where: "the pane's presenter") }
                }
                Button("Sheet on the window") {
                    windowPresenter.present(id: "spike-window") { SpikeSheet(where: "the window-wide overlay") }
                }
            }
            Text(log.suffix(3).joined(separator: " · ")).font(.mgSubheadline).foregroundStyle(MG.secondaryLabel)
            ScrollView {
                LazyVStack(alignment: .leading) {
                    ForEach(0..<300, id: \.self) { i in Text("SwiftUI row \(i)").frame(maxWidth: .infinity, alignment: .leading) }
                }
            }
        }
        .padding(12)
    }
}

struct SpikeSheet: View {
    @Environment(\.mgDismiss) private var dismiss
    let `where`: String
    @State private var text = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("An .mgSheet on \(self.where)").font(.mgHeadline)
            TextField("Sheet field", text: $text).frame(width: 280)
            HStack { Spacer(); Button("Close") { dismiss() }.keyboardShortcut(.cancelAction) }
        }
        .padding(20)
    }
}

/// The window-wide presenter's overlay: a transparent SwiftUI view above the tree, shown only while presenting.
struct SpikeOverlay: View {
    let presenter: MGPresenter
    var body: some View {
        Color.clear.allowsHitTesting(false).mgPresentationHost(presenter)
    }
}

@MainActor
enum SpikeHosting {
    static var window: NSWindow?
    static var keep: [AnyObject] = []

    static func open(model: AppModel, store: ModelStore) {
        if let window { window.makeKeyAndOrderFront(nil); return }
        let windowPresenter = MGPresenter()
        let panePresenter = MGPresenter()
        let doc = model.chatsModel.newChat()
        let chat = NSHostingView(rootView: ChatView(doc: doc)
            .environment(model).environment(store).environment(model.chatsModel)
            .mgPresentationHost(MGPresenter()).mgRoot())
        let pane = NSHostingView(rootView: SpikeTestPane(windowPresenter: windowPresenter)
            .environment(model).environment(store)
            .mgPresentationHost(panePresenter).mgRoot())
        let (treeView, content) = SpikeTreeWindow.make(left: chat, right: pane)
        let overlay = NSHostingView(rootView: SpikeOverlay(presenter: windowPresenter).mgRoot())
        let container = SpikeContainer(tree: treeView, overlay: overlay, presenter: windowPresenter)
        let w = NSWindow(contentRect: NSRect(x: 120, y: 120, width: 1200, height: 820),
                         styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        w.title = "Spike: SwiftUI in a tree"
        w.contentView = container
        w.isReleasedWhenClosed = false
        w.makeKeyAndOrderFront(nil)
        window = w
        keep = [content, container]
    }
}

/// The tree's view filling the window, the presenter's overlay above it, shown only while it presents (so it takes
/// no clicks otherwise).
final class SpikeContainer: NSView {
    let tree: NSView
    let overlay: NSView
    let presenter: MGPresenter

    init(tree: NSView, overlay: NSView, presenter: MGPresenter) {
        self.tree = tree
        self.overlay = overlay
        self.presenter = presenter
        super.init(frame: .zero)
        for v in [tree, overlay] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
            NSLayoutConstraint.activate([
                v.leadingAnchor.constraint(equalTo: leadingAnchor), v.trailingAnchor.constraint(equalTo: trailingAnchor),
                v.topAnchor.constraint(equalTo: topAnchor), v.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
        }
        overlay.isHidden = true
        watch()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func watch() {
        let presenting = withObservationTracking { presenter.isPresenting } onChange: { [weak self] in
            Task { @MainActor in self?.watch() }
        }
        overlay.isHidden = !presenting
    }
}
