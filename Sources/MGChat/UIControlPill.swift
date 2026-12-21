import Foundation
import MetalGraphicsLib
import ReactiveUI

/// What the UI-control pill shows (docs/metalgraphics-migration-plan.md, phase 5.11): "AIStudio is controlling
/// <app>" (or recording), while the agent uses another app. The app's window bridge writes it; Stop asks main.
@Model
public final class UIControlPillModel {
    public static let shared = UIControlPillModel()

    public var shown: Bool = false
    /// "AIStudio is controlling <app>" or "… recording <app>".
    public var line: String = ""

    public init() {}
}

/// The pill's store: its model, and Stop's way back to main.
public final class UIControlPillStore: @unchecked Sendable {
    public static let shared = UIControlPillStore()

    public let model: UIControlPillModel
    private let lock = NSLock()
    private var stop: @MainActor @Sendable () -> Void = {}

    public init(model: UIControlPillModel = .shared) { self.model = model }

    public func setStop(_ stop: @escaping @MainActor @Sendable () -> Void) {
        self.lock.withLock { self.stop = stop }
    }

    /// From the tree, on its window thread: runs on main.
    public func requestStop() {
        let stop = self.lock.withLock { self.stop }
        DispatchQueue.main.async { stop() }
    }
}

/// The pill over every Space while the agent uses or records another app: a busy dot, what it is doing, and Stop, so
/// the user can take back the mouse and keyboard at any moment. On the library's glass, in a capsule. (The SwiftUI
/// pill's dot pulsed; this one is still, so the pill's window idles.)
@Component
public final class UIControlPillView: SingleChildElement {
    @Bindable let model: UIControlPillModel
    let store: UIControlPillStore

    public init(store: UIControlPillStore = .shared) {
        self.model = store.model
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        HStack(spacing: 8) {
            // A still dot: the pill's window draws nothing while it waits.
            Rectangle(.clear).frame(width: 8, height: 8).background(.accent, in: .circle)
            Text(self.model.line).font(Theme.current.typography.footnote).foregroundColor(.label).lineLimit(1)
            Button("Stop") { self.store.requestStop() }
                .buttonStyle(.bordered)
                .help("Stop the reply and take back the mouse and keyboard")
        }
        .padding(Inset(vertical: 0, horizontal: 12))
        .frame(height: 30)
        .glass(.floatingPanel, in: .capsule)
        .border(.border, width: 0.5, in: .capsule)
        .fixedSize()
        .padding(4)
    }
}
