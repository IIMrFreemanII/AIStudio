import AppKit
import MGDesign

// The SwiftUI side of the MetalGraphics canvas's bridge (`EditorBridge` imports MetalGraphics and names nothing
// SwiftUI shares): the menus' items it reads, and the Studio agent's anchors it registers.

extension AppModel {
    /// Whether the tab's results pane has anything to show: a result, a live preview, a file shown from Assets, or a
    /// run going.
    func resultsHaveContent(_ doc: WorkflowDocument) -> Bool {
        doc.previewImage != nil || doc.displayedImage != nil || doc.displayedURL != nil
            || doc.displayedMediaURL != nil || !doc.outputs.isEmpty || runningDocID == doc.id
    }

    /// Workflow ▸ Add to Workflow's items as the canvas menu shows them: their titles and whether they can run now.
    func addOnEntries() -> [(title: String, enabled: Bool)] {
        addToWorkflowItems().map { ($0.title, $0.enabled) }
    }

    /// Runs Add to Workflow's item `index`, as choosing it in the menu does.
    func runAddOn(_ index: Int) {
        let items = addToWorkflowItems()
        guard items.indices.contains(index), items[index].enabled, case .action(let action) = items[index].kind else { return }
        action()
    }
}

/// The Studio agent's targets for what MetalGraphics draws: named frames, asked for each time they are used.
@MainActor
enum EditorAnchors {
    static func set(_ name: String, frame: @escaping () -> CGRect?, window: @escaping () -> NSWindow?) {
        MGTestAnchors.anchors[name] = MGScreenAnchor(frame: frame, window: window)
    }

    static func remove(_ name: String) {
        MGTestAnchors.anchors[name] = nil
    }
}
