import MGDesign
import UniformTypeIdentifiers
import AppKit
import GraphRuntime
import ImageIO
import MLXDiffusionCore
import AIStudioLibrary
import NodesRemote
import NodesStandard
import SwiftUI
import ChatKit

/// Bindings onto literal node inputs, with undo.
@MainActor
struct LiteralBindings {
    let model: AppModel
    let undoManager: UndoManager?
    /// Bind to nodes at the editor's level (inside a subgraph) instead of the top-level graph.
    var editor = false

    func get(_ node: String, _ input: String) -> JSONValue? {
        editor ? model.editorLiteral(node, input) : model.literal(node, input)
    }

    func set(_ v: JSONValue, _ node: String, _ input: String) {
        if editor { model.setEditorLiteral(v, node: node, input: input, undoManager: undoManager) }
        else { model.setLiteral(v, node: node, input: input, undoManager: undoManager) }
    }

    func string(_ node: String, _ input: String) -> Binding<String> {
        Binding(
            get: { get(node, input)?.description ?? "" },
            set: { set(.string($0), node, input) })
    }

    func int(_ node: String, _ input: String) -> Binding<Int> {
        Binding(
            get: {
                switch get(node, input) {
                case .int(let v)?: return v
                case .double(let d)?: return Int(d)
                default: return 0
                }
            },
            set: { set(.int($0), node, input) })
    }

    func double(_ node: String, _ input: String) -> Binding<Double> {
        Binding(
            get: {
                switch get(node, input) {
                case .int(let v)?: return Double(v)
                case .double(let d)?: return d
                default: return 0
                }
            },
            set: { set(.double($0), node, input) })
    }

    func bool(_ node: String, _ input: String) -> Binding<Bool> {
        Binding(
            get: { if case .bool(let b)? = get(node, input) { return b } else { return false } },
            set: { set(.bool($0), node, input) })
    }
}

struct InspectorView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if model.selection.count == 1, let id = model.selection.first, let node = model.editorGraph[id] {
            NodeInspector(node: node)
        } else if model.selection.isEmpty, let gid = model.selectedGroup,
                  let group = model.editorGraph.groups?.first(where: { $0.id == gid }) {
            GroupInspector(group: group)
        } else if model.selection.count > 1 {
            MGEmptyState(symbol: "square.on.square", title: "\(model.selection.count) nodes selected",
                         message: "Select a single node to edit its values, or use Graph › Align and Arrange.")
                .background(MG.groupedBackground)
        } else {
            WorkflowInspector()
        }
    }
}

/// Nothing selected: the workflow itself — name and file, how it runs, and what can be added to it.
struct WorkflowInspector: View {
    @Environment(AppModel.self) private var model
    @State private var name = ""

    var body: some View {
        @Bindable var model = model
        let doc = model.active
        MGForm(padding: 12) {
            MGSection("Workflow") {
                MGFormRow("Name") {
                    TextField("Name", text: $name)
                        .mgTestAnchor("inspector-name")
                        .onSubmit { rename(doc) }
                        .frame(maxWidth: 180)
                }
                LabeledContent("File") {
                    Text(doc.fileURL.map { $0.path.replacingOccurrences(of: model.library.workflows.path + "/", with: "") }
                         ?? "Not saved")
                        .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                }
                HStack {
                    Button(doc.fileURL == nil ? "Save…" : "Save") { TabCommands.save(doc, model: model) }
                        .disabled(doc.fileURL != nil && !doc.isDirty)
                    Button("Save As…") { TabCommands.saveAs(doc, model: model) }
                    Button("Save as Preset…") { model.showSavePresetSheet = true }
                }
                .controlSize(.small)
            }
            MGSection("Run") {
                MGFormRow("Batch") {
                    Text("\(model.batchCount) run\(model.batchCount == 1 ? "" : "s")").foregroundStyle(MG.secondaryLabel)
                    MGStepper(value: $model.batchCount, in: 1...16)
                }
                Toggle("Randomize seed each run", isOn: $model.randomizeSeed)
                if let err = model.validationError {
                    Label(err, systemImage: "exclamationmark.triangle").font(.mgSubheadline).foregroundStyle(MG.warning)
                }
            }
            MGSection {
                ForEach(AddOn.allCases.filter { model.canAdd($0) || model.isActive($0) }, id: \.self) { a in
                    HStack {
                        Text(a.title.replacingOccurrences(of: "…", with: ""))
                        Spacer()
                        if model.isActive(a) {
                            Image(systemName: "checkmark").foregroundStyle(MG.success)
                            if a == .inpaint || a == .reference || a == .firstFrame {
                                Button("Change") { model.add(a) }.controlSize(.small)
                            } else if a == .lora {
                                Button("Add Another") { model.add(a) }.controlSize(.small)
                            }
                            Button("Remove") { model.remove(a) }.controlSize(.small)
                        } else {
                            Button("Add") { model.add(a) }.controlSize(.small)
                        }
                    }
                }
            } header: {
                Text("Add to Workflow")
            } footer: {
                Text("Splices a ready-made chain into the graph, wired to its sampler. Also in the Graph menu and the canvas's context menu.")
                    .font(.mgSubheadline).foregroundStyle(.secondary)
            }
            MGSection("Model") {
                LabeledContent("Loaded") {
                    HStack(spacing: 6) {
                        if model.modelLoading { MGSpinner().controlSize(.mini) }
                        Text(model.modelStatus).lineLimit(1).truncationMode(.middle)
                    }
                }
            }
        }
        .onAppear { name = doc.name }
        .onChange(of: doc.id) { _, _ in name = model.active.name }
        .onChange(of: doc.name) { _, n in name = n }
    }

    func rename(_ doc: WorkflowDocument) {
        let n = WorkflowStore.sanitize(name)
        guard n != doc.name else { return }
        if let url = doc.fileURL { model.renameWorkflow(url, to: n) } else { doc.name = model.uniqueTabName(n) }
        name = doc.name
    }
}

/// Graph mode: every literal input of the selected node.
struct NodeInspector: View {
    @Environment(AppModel.self) private var model
    private var undoManager: UndoManager? { model.activeUndoManager }
    let node: GraphNode

    var body: some View {
        let b = LiteralBindings(model: model, undoManager: undoManager, editor: true)
        let schema = model.schema(for: node)
        let bound = model.boundInputs[node.id] ?? [:]
        MGForm(padding: 12) {
            MGSection {
                MGFormRow("Title") {
                    TextField("Title", text: Binding(get: { node.title ?? "" },
                                                     set: { model.setTitle($0, node: node.id, undoManager: undoManager) }),
                              prompt: Text(schema?.displayName ?? node.type))
                        .frame(maxWidth: 180)
                }
                LabeledContent("Type", value: node.type == Graph.subgraphType ? "Subgraph" : (schema?.displayName ?? node.type))
                LabeledContent("ID", value: node.id)
                if let state = model.nodeStates[model.nodeStatePrefix + node.id] {
                    LabeledContent("Last run", value: describe(state))
                }
            }
            if node.type == Graph.subgraphType {
                MGSection {
                    HStack {
                        Button("Open Subgraph") { model.enterSubgraph(node.id) }
                        Button("Expand") { model.expandSubgraph(node.id, undoManager: undoManager) }
                    }
                    if let def = model.graph.subgraphDef(for: node)?.def {
                        Text("\(def.graph.nodes.count) nodes inside; \(def.inputs.count) input\(def.inputs.count == 1 ? "" : "s"), "
                             + "\(def.outputs.count) output\(def.outputs.count == 1 ? "" : "s").")
                            .font(.mgSubheadline).foregroundStyle(.secondary)
                    }
                }
            }
            NodeExtras(node: node)
            if let schema {
                MGSection("Inputs") {
                    ForEach(schema.inputs.filter { !(RemoteNodes.types.contains(node.type) && $0.name == "server")
                                                       && !hidesPath(node, $0) && !hidesCharacter(node, $0) },
                            id: \.name) { spec in
                        if case .link(let src, let out)? = node.inputs[spec.name] {
                            LabeledContent(spec.name, value: "← \(src).\(out)")
                        } else if let port = bound[spec.name] {
                            LabeledContent(spec.name, value: "← subgraph input \(port)")
                        } else if spec.type.isScalar {
                            editor(spec, b)
                        } else {
                            LabeledContent(spec.name) {
                                Text("not connected").foregroundStyle(spec.optional ? MG.secondaryLabel : MG.destructive)
                            }
                        }
                    }
                }
                if !schema.outputs.isEmpty {
                    MGSection("Outputs") {
                        ForEach(schema.outputs, id: \.name) { o in
                            LabeledContent(o.name, value: o.type.rawValue)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    func editor(_ spec: InputSpec, _ b: LiteralBindings) -> some View {
        switch (spec.type, spec.widget) {
        case (.string, .text(multiline: true)?):
            VStack(alignment: .leading, spacing: 6) {
                Text(spec.name).font(.mgSubheadline).foregroundStyle(MG.secondaryLabel)
                MGTextEditor(text: b.string(node.id, spec.name)).frame(minHeight: 120)
            }
        case (.string, .filePath?):
            MGFormRow(spec.name) {
                TextField(spec.name, text: b.string(node.id, spec.name))
                Button("Choose…") {
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = true
                    if panel.runModal() == .OK, let url = panel.url { b.string(node.id, spec.name).wrappedValue = url.path }
                }
            }
        case (.string, .library?):
            MGFormRow(spec.name) { LibraryPicker(node: node, input: spec.name) }
        case (.string, .choice(let options)?):
            MGFormRow(spec.name) {
                MGPicker(selection: b.string(node.id, spec.name), options: options.map { ($0, $0) })
                    .mgTestAnchor("inspector-choice:\(spec.name)")
            }
        case (.string, _):
            MGFormRow(spec.name) { TextField(spec.name, text: b.string(node.id, spec.name)).frame(maxWidth: 180) }
        case (.int, .seed?):
            MGFormRow(spec.name) {
                TextField(spec.name, value: b.int(node.id, spec.name), format: .number.grouping(.never))
                    .multilineTextAlignment(.trailing).frame(maxWidth: 120)
                Button { b.int(node.id, spec.name).wrappedValue = Int.random(in: 0...Int(Int32.max)) } label: {
                    Image(systemName: "dice")
                }.buttonStyle(.mg(.icon))
            }
        case (.int, _):
            MGFormRow(spec.name) {
                TextField(spec.name, value: b.int(node.id, spec.name), format: spec.intFormat)
                    .multilineTextAlignment(.trailing).frame(maxWidth: 120)
            }
        case (.float, _):
            MGFormRow(spec.name) {
                TextField(spec.name, value: b.double(node.id, spec.name), format: spec.doubleFormat)
                    .multilineTextAlignment(.trailing).frame(maxWidth: 120)
            }
        case (.bool, _):
            Toggle(spec.name, isOn: b.bool(node.id, spec.name))
        default:
            LabeledContent(spec.name, value: spec.type.rawValue)
        }
    }

    /// A LoRA node's file path is only for graphs saved before the library: hidden once a library LoRA is picked.
    func hidesPath(_ node: GraphNode, _ spec: InputSpec) -> Bool {
        guard spec.name == "path", node.type == "LoRA" || node.type == "RemoteLoRA" else { return false }
        if case .value(.string(let id))? = node.inputs["lora"], !id.isEmpty { return true }
        if case .value(.string(let p))? = node.inputs["path"], !p.isEmpty { return false }
        return true  // neither: the menu is the way in
    }

    /// The Prompt Engine node's character is set with the menu in its own section (shown here only when wired).
    func hidesCharacter(_ node: GraphNode, _ spec: InputSpec) -> Bool {
        guard node.type == "PromptEngine", spec.name == "character" else { return false }
        if case .link? = node.inputs["character"] { return false }
        return true
    }

    func describe(_ s: NodeRunState) -> String {
        switch s {
        case .pending: return "waiting"
        case .running(let step, let total): return total > 0 ? "running \(step)/\(total)" : "running"
        case .cached: return "cached"
        case .done(let secs, let peak):
            return String(format: "%.2fs", secs) + (peak.map { String(format: ", peak %.1f GB", Double($0) / 1e9) } ?? "")
        case .failed(let m): return "failed: \(m)"
        }
    }
}

/// The Settings window: General, drawn by MetalGraphics (docs/metalgraphics-migration-plan.md, phase 3), and the
/// coding agent's settings, which stay SwiftUI until ChatKit moves (phase 5).
struct SettingsView: View {
    var body: some View {
        TabView {
            SettingsGeneralTab()
                .tabItem { Label("General", systemImage: "gearshape") }
            CodingAgentSettingsTab()
                .tabItem { Label("Coding Agent", systemImage: "terminal") }
        }
        .frame(width: 600, height: 720)
    }
}

/// The Coding Agent tab: ChatKit's section in a form.
struct CodingAgentSettingsTab: View {
    var body: some View {
        MGForm { AgentSettingsSection() }
    }
}


/// Small image preview with the inpainting mask tinted red on top.
package struct Thumbnail: View {
    let path: String
    let maskPath: String?
    @State private var image: CGImage?
    @State private var mask: CGImage?

    package var body: some View {
        ZStack {
            if let image {
                Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: .fill)
            } else {
                Rectangle().fill(MG.fill)
            }
            if let mask {
                Image(decorative: mask, scale: 1).resizable().aspectRatio(contentMode: .fill).opacity(0.55)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .task(id: path + (maskPath ?? "")) {
            image = Self.thumb(path)
            mask = maskPath.flatMap(Self.thumb).flatMap { MaskEditorView.redOverlay($0) }
        }
    }

    static func thumb(_ path: String) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(src, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 192,
        ] as CFDictionary)
    }
}

extension Thumbnail {
    /// Pixel size from the image header, without decoding it.
    package static func pixelSize(_ path: String) -> (width: Int, height: Int)? {
        guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int
        else { return nil }
        return (w, h)
    }
}

/// The selected group: title, color, delete.
struct GroupInspector: View {
    @Environment(AppModel.self) private var model
    private var undoManager: UndoManager? { model.activeUndoManager }
    let group: GraphGroup

    var body: some View {
        MGForm(padding: 12) {
            MGSection("Group") {
                MGFormRow("Title") {
                    TextField("Title", text: Binding(get: { group.title }, set: { t in
                        model.updateGroup(group.id, actionName: "Rename Group", undoManager: undoManager) { $0.title = t }
                    }))
                    .frame(maxWidth: 180)
                }
                MGFormRow("Color") {
                    HStack(spacing: 6) {
                        ForEach(AppModel.groupColors, id: \.self) { c in
                            Circle().fill(GraphGroup(id: "", title: "", x: 0, y: 0, width: 0, height: 0, color: c).tint)
                                .frame(width: 16, height: 16)
                                .overlay(Circle().strokeBorder(MG.label, lineWidth: group.color == c ? 2 : 0))
                                .onTapGesture {
                                    model.updateGroup(group.id, actionName: "Group Color", undoManager: undoManager) { $0.color = c }
                                }
                                .mgHelp(c.capitalized)
                        }
                    }
                }
                LabeledContent("Nodes inside", value: "\(model.nodes(in: group.id).count)")
            }
            MGSection {
                HStack {
                    Button("Delete Group") { model.deleteGroup(group.id, withNodes: false, undoManager: undoManager) }
                    Button("Delete Group and Its Nodes", role: .destructive) {
                        model.deleteGroup(group.id, withNodes: true, undoManager: undoManager)
                    }
                }
            }
        }
    }
}
