import AppKit
import GraphRuntime
import ImageIO
import AIStudioLibrary
import MGDesign
import MLXDiffusionCore
import MovieStudio
import SwiftUI
import UniformTypeIdentifiers
import Objects3D
import Viewer3D
import ChatKit
import NodesRemote

/// The panels the icon rail switches between.
package enum SidebarPanel: String, CaseIterable, Identifiable {
    case workflows, movies, objects, chats, presets, assets, queue, nodes, servers
    /// Drawn by MetalGraphics; only while `MetalGraphicsPreview.isEnabled`.
    case metalGraphics = "metalgraphics"
    package var id: String { rawValue }

    /// The panels the rail shows: the MetalGraphics preview only when it is on.
    package static var visible: [SidebarPanel] {
        allCases.filter { $0 != .metalGraphics || MetalGraphicsPreview.isEnabled }
    }

    package var title: String {
        switch self {
        case .workflows: return "Workflows"
        case .movies: return "Movies"
        case .objects: return "3D Objects"
        case .chats: return "Sessions"
        case .presets: return "Presets"
        case .assets: return "Assets"
        case .queue: return "Queue"
        case .nodes: return "Node Library"
        case .servers: return "Servers"
        case .metalGraphics: return "MetalGraphics Preview"
        }
    }

    /// The rail's caption under the icon (short enough for its width).
    var caption: String { self == .nodes ? "Nodes" : self == .objects ? "3D" : self == .metalGraphics ? "MG" : title }

    var symbol: String {
        switch self {
        case .workflows: return "folder"
        case .movies: return "film.stack"
        case .objects: return "cube"
        case .chats: return "bubble.left.and.bubble.right"
        case .presets: return "square.grid.2x2"
        case .assets: return "photo.stack"
        case .queue: return "list.bullet.rectangle"
        case .nodes: return "point.3.connected.trianglepath.dotted"
        case .servers: return "server.rack"
        case .metalGraphics: return "sparkles.rectangle.stack"
        }
    }
}

/// The app's left edge: a slim column with an icon per panel (the queue's count on its own), the same look as a coding
/// chat's right-edge rail. Clicking a panel opens the sidebar on it; clicking the one that's open hides the sidebar,
/// and the rail stays, so every panel is a click away.
struct SidebarRail: View {
    @Environment(AppModel.self) private var model
    @Binding var selection: SidebarPanel
    @Binding var open: Bool

    static let width: CGFloat = 44

    var body: some View {
        VStack(spacing: 2) {
            // Home: the welcome page (in front of the main area, not a sidebar panel).
            SidebarRailItem(symbol: "house", title: "Welcome (⌘0)", selected: model.welcomeInFront, anchor: "rail-welcome") {
                model.showWelcome()
            }
            MGDivider().frame(width: 22).padding(.vertical, 3)
            ForEach(SidebarPanel.visible) { p in
                SidebarRailItem(symbol: p.symbol, title: p.title, selected: open && selection == p,
                                badge: p == .queue ? model.pendingCount + (model.isRunning ? 1 : 0) : 0,
                                anchor: "sidebar-tab:\(p.rawValue)") {
                    if open && selection == p { open = false } else { selection = p; open = true }
                }
            }
            Spacer(minLength: 8)
        }
        .padding(.vertical, 8)
        .frame(width: Self.width)
        .frame(maxHeight: .infinity)
        .mgChrome(MG.sidebarTint)
        .mgTestAnchor("sidebar-rail")
    }
}

/// The open sidebar: the chosen panel (the rail beside it switches panels).
struct AppSidebar: View {
    let selection: SidebarPanel

    var body: some View {
        VStack(spacing: 0) {  // the anchor on a stack, not on the panel's switch (it would leave with the old panel)
            SidebarPanelView(panel: selection)
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .mgTestAnchor("app-sidebar")
    }
}

/// One icon on the rail (a panel's, or Home): 30pt, the shown one in the accent on an accent tint with a 2pt bar on
/// the edge facing the panel (as SidePanelRailItem).
private struct SidebarRailItem: View {
    let symbol: String
    let title: String
    let selected: Bool
    var badge = 0
    let anchor: String
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(selected ? MG.accent : hover ? MG.label : MG.secondaryLabel)
                .frame(width: 30, height: 30)
                .background(RoundedRectangle(cornerRadius: MGRadius.sm, style: .continuous)
                    .fill(selected ? MG.accent.opacity(0.15) : hover ? MG.hover : .clear))
                .overlay(alignment: .topTrailing) {
                    if badge > 0 {
                        Text("\(badge)")
                            .font(.mg(size: 8.5, weight: .bold)).foregroundStyle(MG.accentForeground)
                            .padding(.horizontal, 3.5).frame(minHeight: 12)
                            .background(Capsule().fill(MG.warning))
                            .offset(x: 4, y: -3)
                    }
                }
                .frame(width: SidebarRail.width, height: 34)
                .overlay(alignment: .trailing) {
                    if selected { Capsule().fill(MG.accent).frame(width: 2, height: 18) }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .mgHelp(title)
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .mgTestAnchor(anchor)
    }
}

struct SidebarPanelView: View {
    let panel: SidebarPanel

    var body: some View {
        switch panel {
        case .workflows: WorkflowsPanel()
        case .movies: MoviesPanel()
        case .objects: Objects3DPanel()
        case .chats: SessionsPanel()
        case .presets: PresetsPanelHost()
        case .assets: AssetsPanelHost()
        case .queue: QueuePanelHost()
        case .nodes: NodeLibraryPanel()
        case .servers: ServersRailPanel()
        case .metalGraphics: MetalGraphicsPreviewPanel()
        }
    }
}


// MARK: - workflows

struct WorkflowsPanel: View {
    @Environment(AppModel.self) private var model
    @State private var query = ""
    @State private var expanded = Set<URL>()

    var body: some View {
        VStack(spacing: 0) {
            PanelHeader(title: "Workflows") {
                Button { model.newWorkflowFolder(in: nil) } label: { Image(systemName: "folder.badge.plus") }
                    .mgHelp("New folder")
                Button { NSWorkspace.shared.open(model.library.workflows) } label: { Image(systemName: "arrow.up.forward.app") }
                    .mgHelp("Open the workflows folder in Finder")
                Button { model.reloadWorkflows() } label: { Image(systemName: "arrow.clockwise") }
                    .mgHelp("Refresh")
            }
            MGSearchField(prompt: "Search workflows", text: $query)
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    OpenWorkflowsSection()
                    let q = query.trimmingCharacters(in: .whitespaces).lowercased()
                    if q.isEmpty {
                        folderContents(model.workflowTree, depth: 0)
                    } else {
                        ForEach(model.workflowTree.allWorkflows.filter { $0.name.lowercased().contains(q) }) { w in
                            row(w, depth: 0)
                        }
                    }
                    if model.workflowTree.allWorkflows.isEmpty {
                        Text("Saved workflows appear here. Press ⌘S to save the current workflow.")
                            .font(.mgCallout).foregroundStyle(MG.secondaryLabel)
                            .padding(.horizontal, 16).padding(.vertical, 6)
                    }
                }
                .padding(.bottom, 8)
            }
            .mgScrollIndicators()
            .dropDestination(for: URL.self) { urls, _ in
                for u in urls where u.pathExtension == "json" { model.moveWorkflow(u, to: model.library.workflows) }
                return true
            }
        }
        .onAppear { model.reloadWorkflows() }
    }

    func rename(_ url: URL, name: String) {
        model.presenter.present(id: "rename") {
            MGPromptSheet(title: "Rename “\(name)”", actionTitle: "Rename", text: name) { model.renameWorkflow(url, to: $0) }
        }
    }

    func folderContents(_ folder: WorkflowFolder, depth: Int) -> AnyView {
        AnyView(Group {
            ForEach(folder.folders) { sub in
                let isOpen = expanded.contains(sub.url)
                HStack(spacing: 4) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold)).foregroundStyle(MG.secondaryLabel)
                        .rotationEffect(.degrees(isOpen ? 90 : 0))
                        .frame(width: 12)
                    Image(systemName: isOpen ? "folder.fill" : "folder").foregroundStyle(MG.hueFolder)
                    Text(sub.name).lineLimit(1)
                    Spacer()
                }
                .mgRow(indent: CGFloat(depth) * 14)
                .onTapGesture {
                    withAnimation(.easeOut(duration: 0.18)) {
                        if isOpen { expanded.remove(sub.url) } else { expanded.insert(sub.url) }
                    }
                }
                .mgContextMenu { folderMenu(sub) }
                .dropDestination(for: URL.self) { urls, _ in
                    for u in urls { model.moveWorkflow(u, to: sub.url) }
                    return true
                }
                if isOpen { folderContents(sub, depth: depth + 1) }
            }
            ForEach(folder.workflows) { w in row(w, depth: depth) }
        })
    }

    func row(_ w: WorkflowEntry, depth: Int) -> some View {
        let open = model.tabs.first { $0.fileURL == w.url }
        let active = open?.id == model.activeTabID
        return HStack(spacing: 6) {
            Image(systemName: "doc.text").foregroundStyle(active ? MG.accent : MG.secondaryLabel)
            Text(w.name).lineLimit(1)
            Spacer()
            if let open {
                Circle().fill(open.id == model.activeTabID ? MG.accent : MG.tertiaryLabel)
                    .frame(width: 6, height: 6).mgHelp("Open")
            }
        }
        .mgRow(selected: active, indent: CGFloat(depth) * 14 + 16)
        .mgTestAnchor("workflow-row:\(w.name)")
        .onTapGesture { model.open(w.url) }
        .draggable(w.url)
        .mgContextMenu {
            MGMenuItem.button("Open") { model.open(w.url) }
            MGMenuItem.button("Rename…") { rename(w.url, name: w.name) }
            MGMenuItem.button("Duplicate") { model.duplicateWorkflow(w.url) }
            MGMenuItem.menu("Move to", icon: nil) {
                MGMenuItem.button("Workflows", icon: "folder") { model.moveWorkflow(w.url, to: model.library.workflows) }
                for f in allFolders(model.workflowTree) {
                    MGMenuItem.button(f.path.replacingOccurrences(of: model.library.workflows.path + "/", with: ""),
                                      icon: "folder") { model.moveWorkflow(w.url, to: f) }
                }
            }
            MGMenuItem.divider
            MGMenuItem.button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([w.url]) }
            MGMenuItem.button("Move to Trash", destructive: true) { model.trashWorkflow(w.url) }
        }
    }

    func folderMenu(_ f: WorkflowFolder) -> [MGMenuItem] {
        [
            .button("New Folder Inside") { model.newWorkflowFolder(in: f.url) },
            .button("Rename…") { rename(f.url, name: f.name) },
            .button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([f.url]) },
            .divider,
            .button("Move to Trash", destructive: true) { model.trashWorkflow(f.url) },
        ]
    }

    func allFolders(_ f: WorkflowFolder) -> [URL] {
        f.folders.flatMap { [$0.url] + allFolders($0) }
    }
}

// MARK: - node library

struct NodeLibraryPanel: View {
    @Environment(AppModel.self) private var model
    @State private var query = ""

    var body: some View {
        let q = query.lowercased()
        let matches = model.schemas.filter {
            q.isEmpty || $0.displayName.lowercased().contains(q) || $0.type.lowercased().contains(q)
                || $0.category.lowercased().contains(q)
        }
        let categories = Array(Set(matches.map(\.category))).sorted()
        VStack(spacing: 0) {
            PanelHeader(title: "Node Library") { EmptyView() }
            MGSearchField(prompt: "Search nodes", text: $query)
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(categories, id: \.self) { cat in
                        MGListHeader(title: cat.capitalized)
                        ForEach(matches.filter { $0.category == cat }, id: \.type) { s in
                            HStack(spacing: 8) {
                                MGKindBadge(color: s.tint, letter: String(s.displayName.prefix(1)), size: 16)
                                Text(s.displayName).lineLimit(1)
                                Spacer()
                            }
                            .mgRow()
                            .onTapGesture { model.nodeAddRequest = NodeAddRequest(type: s.type) }
                            .draggable(NodeAddRequest.dragPrefix + s.type)
                            .mgHelp("Click to add at the centre of the graph, or drag onto it")
                        }
                    }
                }
                .padding(.bottom, 8)
            }
            .mgScrollIndicators()
        }
    }
}

/// A node the library asked the editor to add (at the view centre, or where it was dropped).
struct NodeAddRequest: Equatable {
    static let dragPrefix = "aistudio-node:"
    let id = UUID()
    let type: String
}

// MARK: - assets

// The Assets panel is MetalGraphics: `AssetsPanel` in MGSurfaces, kept in step by `AssetsBridge`.
