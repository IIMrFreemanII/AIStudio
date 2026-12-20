import AIStudioLibrary
import MGDesign
import MovieStudio
import SwiftUI
import UniformTypeIdentifiers
import Characters
import StudioUI
import ChatKit
import NodesRemote
import Object3DChats

/// The main window: icon rail and panel on the left, the graph (or a chat) and the results pane in the middle,
/// the inspector on the right, and the full-window viewer on top when it's open.
struct ContentView: View {
    @Environment(AppModel.self) private var model
    @AppStorage("showInspector", store: AppDefaults.shared) private var showInspector = true
    @AppStorage("sidebarOpen", store: AppDefaults.shared) private var panelOpen = true

    /// What's in front: the welcome page, a movie, a 3D object, a chat or the workflow.
    private var windowTitle: String {
        if model.welcomeInFront { return "Welcome" }
        if let t = model.activeMovie?.movie.title { return t }
        if let t = model.activeObject?.project.name { return t }
        if let t = model.activeChat?.title { return t }
        return model.active.name
    }

    /// The movie's stage, the object's job or version, or "Edited" for an unsaved workflow.
    private var windowSubtitle: String? {
        if let m = model.activeMovie { return m.stage.title }
        if let o = model.activeObject {
            if let job = o.job { return job.title }
            if let v = o.project.currentVersion { return "v\(v.number)" }
            return nil
        }
        return model.workflowInFront && model.active.isDirty ? "Edited" : nil
    }

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            MGTitleBar(bar: .unified, title: windowTitle, subtitle: windowSubtitle) {
                Button { withAnimation(.easeOut(duration: 0.18)) { panelOpen.toggle() } } label: {
                    Image(systemName: "sidebar.left")
                }
                .buttonStyle(.mg(.icon))
                .mgHelp(panelOpen ? "Hide the sidebar (⌃⌘S)" : "Show the sidebar (⌃⌘S)")
                Button { model.studio.toggle() } label: {
                    StudioOrb(actor: .architect, state: model.studio.isWorking ? .working : .idle, size: 16, pace: model.studio.pace,
                              talking: model.studio.isTalking(.architect))
                        .frame(width: 22, height: 22)
                }
                    .buttonStyle(.mg(.icon))
                    .mgHelp("Studio Agent: a chat that uses AIStudio for you while you watch (⌥⌘A)")
                    .accessibilityLabel("Studio Agent")
                    .mgTarget("studio-agent-button")
            } trailing: {
                if model.workflowInFront { toolbarContent }
            }
            // The rail, the sidebar, the canvas over the results (or what is in front instead), the Graph Helper and
            // the inspector: one MetalGraphics tree (phase 4.7).
            MainWindowHost()
        }
        .ignoresSafeArea(.container, edges: .top)
        .overlay {
            if model.viewerResult != nil { ViewerHost().transition(.opacity) }
            if model.chatViewer != nil { ChatMediaViewer().transition(.opacity) }
        }
        .navigationTitle(model.active.name + (model.active.isDirty ? " — Edited" : ""))
        .task { if model.autoloadModel { model.preloadModel(atLaunch: true) } }
        .mgSheet("upscale-cost-gate", item: $model.pendingCostGate) { gate in CostGateSheet(gate: gate) }
        .mgSheet("character-gallery", isPresented: $model.showCharacterGallery) { CharacterGallery() }
        .mgSheet("character-editor", item: $model.editingCharacter) { e in CharacterEditor(edit: e) }
        .mgSheet("character-creator", item: $model.creatingCharacter) { e in CharacterCreator(edit: e) }
        .mgSheet("character-memory", item: $model.memoryCharacter) { r in CharacterMemoryView(characterID: r.id) }
        .mgSheet("prompt-builder", item: $model.promptBuilderTarget) { target in PromptBuilderSheet(target: target) }
        .mgSheet("library-add", item: $model.libraryRequest) { r in
            if let lib = model.store?.library { LibraryAddSheet(request: r, library: lib) }
        }
        .mgSheet("llm-add", item: $model.llmAddRequest) { r in LLMAddSheet(request: r) }
        .mgSheet("llm-settings", item: $model.llmSettingsRequest) { r in LLMSettingsSheet(request: r) }
        .mgSheet("studio-run-gate", item: $model.studioRunGate) { gate in CostGateSheet(gate: gate) }
        .mgSheet("prompt-engine-gate", item: $model.promptEngineGate) { gate in CostGateSheet(gate: gate) }
        .task { model.llm.start() }
        .mgPresentationHost(model.presenter)
    }

    /// The tools in the title row, trailing.
    @ViewBuilder
    var toolbarContent: some View {
        HStack(spacing: 6) {
            MemoryGauge()
                .padding(.trailing, 6)
            if model.isRunning {
                Button { model.cancelCurrent() } label: { Image(systemName: "stop.fill") }
                    .buttonStyle(.mg(.icon, destructive: true))
                    .mgHelp("Cancel the running job (⌘.)")
                    .accessibilityLabel("Cancel")
            }
            Button { SheetsBridge.current?.openPlot() } label: { Image(systemName: "square.grid.3x3") }
                .buttonStyle(.mg(.icon))
                .mgHelp("XY Plot: queue a grid of results varying one or two inputs")
                .accessibilityLabel("XY Plot")
            RunTargetPicker()
            Button { model.enqueue(undoManager: model.activeUndoManager) } label: {
                let verb = model.isRunning ? "Queue" : "Generate"
                Label(model.batchCount > 1 ? "\(verb) \(model.batchCount)" : verb, systemImage: "sparkles")
                    .labelStyle(.titleAndIcon)
            }
            .buttonStyle(.mg(.prominent))
            .mgHelp("Queue the current workflow (⌘↩)")
            .mgTarget("generate-button")
            Button { withAnimation { model.showResultsPane.toggle() } } label: {
                Image(systemName: "rectangle.bottomhalf.inset.filled")
            }
            .buttonStyle(.mg(.icon))
            .mgHelp("Show or hide the results pane (⌥⌘R)")
            .accessibilityLabel("Results")
            .mgTestAnchor("results-button")
            Button { withAnimation(.easeOut(duration: 0.18)) { model.showHelper.toggle() } } label: {
                Image(systemName: "wand.and.sparkles")
            }
            .buttonStyle(.mg(.icon))
            .mgHelp("Graph Helper: a model that builds, changes, runs and fixes this workflow (⇧⌘H)")
            .accessibilityLabel("Graph Helper")
            Button { withAnimation(.easeOut(duration: 0.18)) { showInspector.toggle() } } label: {
                Image(systemName: "sidebar.right")
            }
            .buttonStyle(.mg(.icon))
            .mgHelp("Show or hide the inspector")
            .accessibilityLabel("Inspector")
        }
    }
}

struct MemoryGauge: View {
    @Environment(AppModel.self) private var model
    @State private var showModels = false

    var body: some View {
        gauge
            .contentShape(Rectangle())
            .onTapGesture { showModels.toggle() }
            .mgPopover(isPresented: $showModels, size: CGSize(width: 320, height: LoadedModelsView.height(model))) {
                LoadedModelsView().environment(model)
            }
    }

    @ViewBuilder var gauge: some View {
        let total = Double(ProcessInfo.processInfo.physicalMemory)
        let used = Double(model.activeMemory)
        HStack(spacing: 6) {
            MGProgress(value: min(used / total, 1), tint: used / total > 0.8 ? MG.destructive : MG.accent)
                .frame(width: 70)
            // Binary GB, the way Macs are sold ("48 GB"), not 10⁹ bytes.
            Text(String(format: "%.1f of %.0f GB", used / 1_073_741_824, total / 1_073_741_824))
                .font(.mgSubheadline.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .mgHelp("\(model.modelStatus) — MLX active memory \(String(format: "%.1f", used / 1_073_741_824)) of "
              + "\(String(format: "%.0f", total / 1_073_741_824)) GB · click for loaded models")
    }
}

/// Models in memory, with their estimated size and an Unload button.
struct LoadedModelsView: View {
    @Environment(AppModel.self) private var model

    /// Its height in the popover (it's sized up front, as floating panels are).
    static func height(_ model: AppModel) -> CGFloat {
        14 * 2 + 20 + (model.loadedModels.isEmpty ? 44 : CGFloat(model.loadedModels.count) * 44) + 11 + 62
    }

    var body: some View {
        let total = Double(ProcessInfo.processInfo.physicalMemory)
        VStack(alignment: .leading, spacing: 10) {
            Text("Loaded Models").font(.mgHeadline)
            if model.loadedModels.isEmpty {
                Text("None. Models load on first use and stay until memory is needed.")
                    .font(.mgSubheadline).foregroundStyle(.secondary)
            }
            ForEach(model.loadedModels) { m in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(m.name)
                        Text(String(format: "%.1f GB%@", Double(m.bytes) / 1e9, m.pinned ? " · in use" : ""))
                            .font(.mgSubheadline).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Unload") { model.unloadModel(m.key) }.disabled(m.pinned)
                }
            }
            MGDivider()
            Text(String(format: "Budget %.0f GB (%.0f%% of RAM). The least recently used model is unloaded when a new one doesn't fit; change it in Settings.",
                        total * model.memoryBudget / 1e9, model.memoryBudget * 100))
                .font(.mgSubheadline).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(width: 320)
    }
}
