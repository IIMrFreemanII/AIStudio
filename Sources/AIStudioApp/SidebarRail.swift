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
        case .presets: PresetsPanel()
        case .assets: AssetsPanel()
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

// MARK: - presets

struct PresetsPanel: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let installed = model.installedModelIDs
        VStack(spacing: 0) {
            PanelHeader(title: "Presets") {
                Button("Gallery…") { model.showPresetGallery = true }
                    .buttonStyle(.mg(.borderless)).controlSize(.small)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(Preset.Category.allCases) { cat in
                    let items = model.presets.filter { $0.category == cat }
                    if !items.isEmpty {
                        MGListHeader(title: cat.title)
                            ForEach(items) { p in
                                let ok = model.presetAvailable(p, installed: installed)
                                HStack(spacing: 8) {
                                    MGKindBadge(color: ok ? cat.hue : MG.hueGray, symbol: p.symbol, size: 20)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(p.name).lineLimit(1)
                                        Text(p.modelName).font(.mgFootnote).foregroundStyle(MG.secondaryLabel).lineLimit(1)
                                    }
                                    Spacer()
                                    if !ok {
                                        if p.needsServer == "gpu", model.connections.gpuServers.isEmpty {
                                            Button("Add") { model.showServersPanel = true }
                                                .controlSize(.mini).mgHelp("Add a GPU server (Servers panel)")
                                        } else {
                                            Button("Get") { openWindow(id: "models") }
                                                .controlSize(.mini).mgHelp("Get \(p.modelName) in the Models window")
                                        }
                                    }
                                }
                                .mgRow(height: 38)
                                .opacity(ok ? 1 : 0.55)
                                .onTapGesture { if ok { model.openPreset(p) } else { NSSound.beep() } }
                                .mgHelp(p.summary)
                                .mgContextMenu {
                                    MGMenuItem.button("Open", enabled: ok) { model.openPreset(p) }
                                    if !p.isBuiltIn {
                                        MGMenuItem.divider
                                        MGMenuItem.button("Delete Preset", destructive: true) { model.deletePreset(p) }
                                    }
                                }
                            }
                    }
                }
                }
                .padding(.bottom, 8)
            }
            .mgScrollIndicators()
            MGDivider()
            Button("Save Current Workflow as Preset…") { model.showSavePresetSheet = true }
                .buttonStyle(.mg(.borderless)).padding(10)
        }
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

/// Assets: Input (files to use in workflows, copied into the library's input folder) and Output (everything
/// generated).
struct AssetsPanel: View {
    @Environment(AppModel.self) private var model
    @AppStorage("assetsTab", store: AppDefaults.shared) private var tab = "input"

    var body: some View {
        VStack(spacing: 0) {
            PanelHeader(title: "Assets") {
                if tab == "input" {
                    Button { importPanel() } label: { Image(systemName: "square.and.arrow.down") }
                        .mgHelp("Import files into the input folder")
                    Button { NSWorkspace.shared.open(model.library.input) } label: { Image(systemName: "arrow.up.forward.app") }
                        .mgHelp("Open the input folder in Finder")
                    Button { model.reloadAssets() } label: { Image(systemName: "arrow.clockwise") }.mgHelp("Refresh")
                } else {
                    Button { NSWorkspace.shared.open(URL(fileURLWithPath: (model.outputDirectory as NSString).expandingTildeInPath)) } label: {
                        Image(systemName: "arrow.up.forward.app")
                    }
                    .mgHelp("Open the output folder in Finder")
                    Button { model.reloadHistory() } label: { Image(systemName: "arrow.clockwise") }.mgHelp("Refresh")
                }
            }
            MGSegmentedPicker(selection: $tab, options: [("input", "Input"), ("output", "Output")])
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
            if tab == "input" { InputAssetsView() } else { OutputList() }
        }
        .onAppear { model.reloadAssets() }
    }

    func importPanel() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.image, .movie, .audio] + [UTType(filenameExtension: "glb")].compactMap { $0 }
        panel.message = "Choose images, videos, sounds or 3D models to copy into the input folder."
        if panel.runModal() == .OK { model.importAssets(panel.urls) }
    }
}

struct InputAssetsView: View {
    @Environment(AppModel.self) private var model
    @State private var query = ""
    @State private var filter: AssetKind? = nil
    @State private var dropTargeted = false

    var body: some View {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        let items = model.assets.filter { (filter == nil || $0.kind == filter) && (q.isEmpty || $0.relativePath.lowercased().contains(q)) }
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                MGSearchField(prompt: "Search files", text: $query)
                MGPicker(selection: $filter, options: [(AssetKind?.none, "All"), (AssetKind?.some(.image), "Images"),
                                                      (AssetKind?.some(.mask), "Masks"), (AssetKind?.some(.video), "Videos"),
                                                      (AssetKind?.some(.audio), "Sounds"),
                                                      (AssetKind?.some(.model3d), "3D Models")])
                    .mgTestAnchor("assets-filter")
            }
            .padding(.horizontal, 12)
            ScrollView {
                if model.assets.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "tray.and.arrow.down").font(.largeTitle).foregroundStyle(.tertiary)
                        Text("Drop images, videos or sounds here, or click Import. They are copied into \(model.library.input.path), and Load nodes refer to them by name.")
                            .font(.mgCallout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }
                    .padding(24)
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 82, maximum: 130), spacing: 8)], spacing: 8) {
                    ForEach(items) { item in
                        VStack(spacing: 3) {
                            AssetThumb(url: item.url, kind: item.kind)
                                .aspectRatio(1, contentMode: .fit)
                                .overlay(RoundedRectangle(cornerRadius: MGRadius.md, style: .continuous).strokeBorder(
                                    model.displayedURL == item.url ? MG.accent : MG.separator,
                                    lineWidth: model.displayedURL == item.url ? 2 : 0.5))
                            Text(item.relativePath).font(.mgFootnote).lineLimit(1).truncationMode(.middle)
                                .foregroundStyle(MG.secondaryLabel)
                        }
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) { model.showFile(item.url, kind: item.kind); model.openViewer() }
                        .onTapGesture { model.showFile(item.url, kind: item.kind) }
                        .draggable(item.url)
                        .mgHelp("\(item.relativePath) — drag onto the graph for a Load node, or onto a Load node to use it there")
                        .mgContextMenu { menu(item) }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 10)
            }
            .mgScrollIndicators()
            .overlay {
                if dropTargeted {
                    RoundedRectangle(cornerRadius: 10).strokeBorder(MG.accent, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                        .padding(6).allowsHitTesting(false)
                }
            }
            .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
                for p in providers {
                    _ = p.loadObject(ofClass: URL.self) { url, _ in
                        guard let url else { return }
                        Task { @MainActor in model.importAssets([url]) }
                    }
                }
                return !providers.isEmpty
            }
        }
    }

    func menu(_ item: AssetItem) -> [MGMenuItem] {
        var items: [MGMenuItem] = [
            .button("Add to Workflow as \(item.kind.loadNodeType.replacingOccurrences(of: "Load", with: "Load "))") {
                model.assetAddRequest = item.url
            },
        ]
        if item.kind == .image && model.canAdd(.reference) {
            items.append(.button("Use as Reference Image") {
                model.setReferenceImage(item.url, undoManager: model.activeUndoManager)
            })
        }
        if item.kind == .image && model.canAdd(.firstFrame) {
            items.append(.button("Use as First Frame") { model.setFirstFrame(item.url, undoManager: model.activeUndoManager) })
        }
        let name = item.url.deletingPathExtension().lastPathComponent
        items += [
            .divider,
            .button("Rename…") {
                model.presenter.present(id: "rename") {
                    MGPromptSheet(title: "Rename “\(name)”", actionTitle: "Rename", text: name) { model.renameAsset(item.url, to: $0) }
                }
            },
            .button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([item.url]) },
            .button("Move to Trash", destructive: true) { model.trashAsset(item.url) },
        ]
        return items
    }
}

/// An input asset's thumbnail: the image, a video's first frame, a waveform, or a mask on dark.
struct AssetThumb: View {
    let url: URL
    let kind: AssetKind
    @State private var image: CGImage?

    var body: some View {
        Rectangle().fill(kind == .mask ? AnyShapeStyle(Color.black) : AnyShapeStyle(MG.fill))
            .overlay {
                if let image {
                    Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: kind == .mask ? .fit : .fill)
                } else if kind == .audio {
                    AudioThumb(url: url)
                } else if kind == .model3d {
                    Model3DThumb(url: url)
                }
            }
            .overlay(alignment: .bottomLeading) {
                if kind == .video {
                    Image(systemName: "play.fill").font(.system(size: 8)).foregroundStyle(.white)
                        .padding(3).background(.black.opacity(0.55), in: Circle()).padding(4)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: MGRadius.md, style: .continuous))
            .task(id: url) {
                switch kind {
                case .video: image = await MediaIO.posterFrame(url, maxSize: 240)
                case .audio, .model3d: break
                case .image, .mask:
                    let u = url
                    image = await Task.detached(priority: .utility) { () -> CGImage? in
                        guard let src = CGImageSourceCreateWithURL(u as CFURL, nil) else { return nil }
                        return CGImageSourceCreateThumbnailAtIndex(src, 0, [
                            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 240,
                        ] as CFDictionary)
                    }.value
                }
            }
    }
}
