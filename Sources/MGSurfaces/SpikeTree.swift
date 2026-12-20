import AppKit
import MetalGraphicsLib
import ReactiveUI

// Spike (4.7, not merged): SwiftUI inside a MetalGraphics tree through NativeView(NSHostingView).
// This file imports MetalGraphics only.

/// The tree: a field of its own over two hosted SwiftUI panes side by side, the right one inside a tree ScrollView
/// with rows above and below it, so a scroll of the tree moves it.
@Component
public final class SpikeTree: SingleChildElement {
    let left: NativeViewHost
    let right: NativeViewHost
    @State var text: String = ""

    public init(left: NativeViewHost, right: NativeViewHost) {
        self.left = left
        self.right = right
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("Tree field")
                TextField("", text: $text, prompt: "Typed in the MetalGraphics tree")
                    .frame(width: 320)
                Text(self.text)
            }
            .padding(10)
            HStack(spacing: 8) {
                NativeView(self.left).frame(maxWidth: .infinity, maxHeight: .infinity)
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Tree rows above the pane (scroll the tree here)")
                        Text("row 1")
                        Text("row 2")
                        Text("row 3")
                        Text("row 4")
                        Text("row 5")
                        NativeView(self.right).frame(height: 620)
                        Text("row 6")
                        Text("row 7")
                        Text("row 8")
                        Text("row 9")
                        Text("row 10")
                    }
                    .padding(8)
                }
                .frame(width: 460)
            }
        }
    }
}

@MainActor
public enum SpikeTreeWindow {
    /// The tree's view, drawn by its own window thread.
    public static func make(left: NSView, right: NSView) -> (NSView, RetainedWindowContent) {
        let l = NativeViewHost(left, label: "Chat pane")
        let r = NativeViewHost(right, label: "Test pane")
        let content = RetainedWindowContent(sceneID: "spike") { _ in SpikeTree(left: l, right: r) }
        return (content.view, content)
    }
}
