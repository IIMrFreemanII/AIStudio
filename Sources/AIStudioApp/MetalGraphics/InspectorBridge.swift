import AIStudioLibrary
import AppKit
import Foundation
import GraphRuntime
import ImageIO
import MGSurfaces
import MLXDiffusionCore
import NodesRemote
import NodesStandard
import Observation
import PromptStudio
import UniformTypeIdentifiers

// This file imports MGSurfaces but neither SwiftUI nor MetalGraphicsLib: it names neither UI's views.

/// Keeps the MetalGraphics inspector (`InspectorStore`) in step with the front tab, on main
/// (docs/metalgraphics-migration-plan.md, phase 4.4): it describes what the selection shows as rows — a node's title,
/// its extras (model, size, prompt tools, picture and mask, GPU server, LoRA…), its inputs and outputs; a group; several
/// nodes; or the workflow — and turns what the user does in a row into the same model calls the SwiftUI inspector made,
/// one undo step each.
@MainActor
package final class InspectorBridge {
    package static var current: InspectorBridge?

    /// One row as built: what it shows and what its edits do.
    struct Row {
        var id: String
        var kind: InspectorRowKind
        var label = ""
        var value = ""
        var prompt = ""
        var tone = 0
        var options: [InspectorOption] = []
        var enabled = true
        var isOn = false
        var number = 0
        var image: NSImage?
        var detail = ""
        var set: ((String) -> Void)?
        var toggle: ((Bool) -> Void)?
        var step: ((Int) -> Void)?
        var press: ((String) -> Void)?
    }

    private weak var model: AppModel?
    private let store: InspectorStore
    private var rows: [String: Row] = [:]
    private var items: [String: InspectorRowItem] = [:]
    private var watchers: [String: ModelWatcher] = [:]
    /// What each row's item said after the last mirror: a change from the tree is what differs.
    private var mirrored: [String: (value: String, isOn: Bool, number: Int, commits: Int, pressed: String)] = [:]
    /// Fields being typed in: kept after a pause, and left alone by the mirror meanwhile.
    private var pending: [String: DispatchWorkItem] = [:]
    private var mirroring = false
    private var mirrorPending = false
    private var thumbs: [String: NSImage] = [:]
    /// Servers and LoRAs checked once already.
    private var checked: Set<String> = []
    /// How long typing pauses before a field's text is kept.
    static let pause: TimeInterval = 0.7

    package init(model: AppModel, store: InspectorStore = .shared) {
        self.model = model
        self.store = store
        self.mirror()
    }

    private func scheduleMirror() {
        guard !self.mirrorPending else { return }
        self.mirrorPending = true
        DispatchQueue.main.async {
            self.mirrorPending = false
            self.mirror()
        }
    }

    /// The rows for the selection; again on any change to what they show.
    package func mirror() {
        guard let model else { return }
        let built = withObservationTracking { self.build(model) } onChange: { [weak self] in
            Task { @MainActor in self?.scheduleMirror() }
        }
        self.mirroring = true
        defer { self.mirroring = false }
        var list: [InspectorRowItem] = []
        var keep: Set<String> = []
        for row in built {
            keep.insert(row.id)
            self.rows[row.id] = row
            let item = self.items[row.id] ?? self.makeItem(row.id)
            put(item, \.kind, row.kind)
            put(item, \.label, row.label)
            put(item, \.prompt, row.prompt)
            put(item, \.tone, row.tone)
            put(item, \.options, row.options)
            put(item, \.enabled, row.enabled)
            put(item, \.isOn, row.isOn)
            put(item, \.number, row.number)
            put(item, \.detail, row.detail)
            if let image = row.image {
                if item.image !== image { item.image = image }
                put(item, \.hasImage, true)
            }
            // A field being typed in keeps what is typed.
            if self.pending[row.id] == nil { put(item, \.value, row.value) }
            self.mirrored[row.id] = (item.value, item.isOn, item.number, item.commits, item.pressed)
            list.append(item)
        }
        for id in self.rows.keys where !keep.contains(id) {
            self.rows[id] = nil
            self.pending[id]?.cancel()
            self.pending[id] = nil
        }
        self.store.setRows(list)
    }

    private func makeItem(_ id: String) -> InspectorRowItem {
        let item = InspectorRowItem(id: id)
        self.items[id] = item
        let watcher = ModelWatcher { [weak self] in self?.itemChanged(id) }
        item.__observers(named: "*").add(watcher, token: 0)
        self.watchers[id] = watcher
        return item
    }

    /// The tree wrote to a row: a choice, a switch, a count, a button, or a field's text.
    private func itemChanged(_ id: String) {
        guard !self.mirroring, let item = self.items[id], let row = self.rows[id] else { return }
        let last = self.mirrored[id] ?? ("", false, 0, 0, "")
        self.mirrored[id] = (item.value, item.isOn, item.number, item.commits, item.pressed)
        if !item.pressed.isEmpty, item.pressed != last.pressed {
            let pressed = item.pressed
            item.pressed = ""
            self.mirrored[id]?.pressed = ""
            row.press?(pressed)
            return
        }
        if item.isOn != last.isOn { row.toggle?(item.isOn) }
        if item.number != last.number { row.step?(item.number) }
        switch row.kind {
        case .text, .number, .seed, .path, .multiline:
            if item.commits != last.commits {
                self.commit(id)
            } else if item.value != last.value {
                self.pending[id]?.cancel()
                let work = DispatchWorkItem { [weak self] in self?.commit(id) }
                self.pending[id] = work
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.pause, execute: work)
            }
        case .choice:
            if item.value != last.value { row.set?(item.value) }
        default:
            break
        }
    }

    /// Keeps what was typed in a field.
    private func commit(_ id: String) {
        self.pending[id]?.cancel()
        self.pending[id] = nil
        guard let item = self.items[id], let row = self.rows[id] else { return }
        row.set?(item.value)
        self.scheduleMirror()
    }

    /// The row with `label` (an input's name, "Title", "Model"…): automation's way to a row.
    package func row(labelled label: String) -> InspectorRowItem? {
        self.store.shown.first { $0.label == label && $0.kind != .header }
    }

    /// Sets a row as typing (and Return), picking, or switching it does.
    package func set(_ item: InspectorRowItem, to value: String) -> Bool {
        guard let row = self.rows[item.id] else { return false }
        switch row.kind {
        case .toggle:
            row.toggle?(value == "true")
        case .stepper:
            guard let n = Int(value) else { return false }
            row.step?(n)
        case .choice:
            guard row.options.contains(where: { $0.value == value || $0.title == value }) else { return false }
            let option = row.options.first { $0.value == value } ?? row.options.first { $0.title == value }!
            if option.value.hasPrefix(InspectorRowItem.actionPrefix) { row.press?(option.value) } else { row.set?(option.value) }
        case .text, .number, .seed, .path, .multiline:
            row.set?(value)
        default:
            return false
        }
        self.mirror()
        return true
    }

    /// Presses a button of a row, as a click does.
    package func press(_ item: InspectorRowItem, _ button: String) -> Bool {
        guard let row = self.rows[item.id], let press = row.press else { return false }
        let id = row.options.first { $0.value == button || $0.title == button }?.value ?? button
        press(id)
        self.mirror()
        return true
    }

    // MARK: What the selection shows

    private func build(_ model: AppModel) -> [Row] {
        let level = model.editorGraph
        _ = model.active.nodeStates
        if model.selection.count == 1, let id = model.selection.first, let node = level[id] {
            return self.nodeRows(model, node)
        }
        if model.selection.isEmpty, let gid = model.selectedGroup, let group = level.groups?.first(where: { $0.id == gid }) {
            return self.groupRows(model, group)
        }
        if model.selection.count > 1 {
            return [
                Row(id: "multi", kind: .header, label: "\(model.selection.count) nodes selected"),
                Row(id: "multi.note", kind: .note,
                    value: "Select a single node to edit its values, or use Graph › Align and Arrange."),
            ]
        }
        return self.workflowRows(model)
    }

    private func workflowRows(_ model: AppModel) -> [Row] {
        let doc = model.active
        var rows: [Row] = [Row(id: "wf", kind: .header, label: "Workflow")]
        rows.append(Row(id: "wf.name", kind: .text, label: "Name", value: doc.name, set: { [weak model] name in
            guard let model else { return }
            let n = WorkflowStore.sanitize(name)
            guard n != doc.name, !n.isEmpty else { return }
            if let url = doc.fileURL { model.renameWorkflow(url, to: n) } else { doc.name = model.uniqueTabName(n) }
        }))
        rows.append(Row(id: "wf.file", kind: .info, label: "File",
                        value: doc.fileURL.map { $0.path.replacingOccurrences(of: model.library.workflows.path + "/", with: "") }
                            ?? "Not saved", tone: 1))
        rows.append(Row(id: "wf.save", kind: .buttons, options: [
            InspectorOption("save", doc.fileURL == nil ? "Save…" : "Save", enabled: doc.fileURL == nil || doc.isDirty),
            InspectorOption("saveAs", "Save As…"), InspectorOption("preset", "Save as Preset…"),
        ], press: { [weak model] b in
            guard let model else { return }
            switch b {
            case "save": TabCommands.save(doc, model: model)
            case "saveAs": TabCommands.saveAs(doc, model: model)
            default: model.showSavePresetSheet = true
            }
        }))
        rows.append(Row(id: "run", kind: .header, label: "Run"))
        rows.append(Row(id: "run.batch", kind: .stepper, label: "Batch",
                        value: "\(model.batchCount) run\(model.batchCount == 1 ? "" : "s")", number: model.batchCount,
                        step: { [weak model] n in model?.batchCount = min(max(n, 1), 16) }))
        rows.append(Row(id: "run.random", kind: .toggle, label: "Randomize seed each run", isOn: model.randomizeSeed,
                        toggle: { [weak model] on in model?.randomizeSeed = on }))
        if let err = model.validationError {
            rows.append(Row(id: "run.error", kind: .note, value: err, tone: 2))
        }
        rows.append(Row(id: "addons", kind: .header, label: "Add to Workflow"))
        for a in AddOn.allCases where model.canAdd(a) || model.isActive(a) {
            var buttons: [InspectorOption]
            if model.isActive(a) {
                buttons = []
                if a == .inpaint || a == .reference || a == .firstFrame { buttons.append(InspectorOption("add", "Change")) }
                if a == .lora { buttons.append(InspectorOption("add", "Add Another")) }
                buttons.append(InspectorOption("remove", "Remove"))
            } else {
                buttons = [InspectorOption("add", "Add")]
            }
            let title = a.title.replacingOccurrences(of: "…", with: "") + (model.isActive(a) ? " ✓" : "")
            rows.append(Row(id: "addon.\(a.rawValue)", kind: .buttons, label: title, options: buttons, press: { [weak model] b in
                if b == "remove" { model?.remove(a) } else { model?.add(a) }
            }))
        }
        rows.append(Row(id: "addons.note", kind: .note,
                        value: "Splices a ready-made chain into the graph, wired to its sampler. Also in the Graph menu and the canvas's context menu."))
        rows.append(Row(id: "model", kind: .header, label: "Model"))
        rows.append(Row(id: "model.loaded", kind: .info, label: "Loaded", value: model.modelStatus,
                        tone: model.modelLoading ? 1 : 0))
        return rows
    }

    private func groupRows(_ model: AppModel, _ group: GraphGroup) -> [Row] {
        let id = group.id
        let undo = model.activeUndoManager
        return [
            Row(id: "group", kind: .header, label: "Group"),
            Row(id: "group.title", kind: .text, label: "Title", value: group.title, set: { [weak model] t in
                model?.updateGroup(id, actionName: "Rename Group", undoManager: undo) { $0.title = t }
            }),
            Row(id: "group.color", kind: .choice, label: "Color", value: group.color,
                options: EditorStore.groupColors.map { InspectorOption($0, $0.capitalized) }, set: { [weak model] c in
                    model?.updateGroup(id, actionName: "Group Color", undoManager: undo) { $0.color = c }
                }),
            Row(id: "group.count", kind: .info, label: "Nodes inside", value: "\(model.nodes(in: id).count)"),
            Row(id: "group.delete", kind: .buttons, options: [
                InspectorOption("delete", "Delete Group"), InspectorOption("deleteAll", "Delete Group and Its Nodes", destructive: true),
            ], press: { [weak model] b in model?.deleteGroup(id, withNodes: b == "deleteAll", undoManager: undo) }),
        ]
    }

    private func nodeRows(_ model: AppModel, _ node: GraphNode) -> [Row] {
        let undo = model.activeUndoManager
        let schema = model.schema(for: node)
        let id = node.id
        var rows: [Row] = [Row(id: "node", kind: .header, label: node.title ?? schema?.displayName ?? node.type)]
        rows.append(Row(id: "node.title", kind: .text, label: "Title", value: node.title ?? "",
                        prompt: schema?.displayName ?? node.type, set: { [weak model] t in
                            model?.setTitle(t, node: id, undoManager: undo)
                        }))
        rows.append(Row(id: "node.type", kind: .info, label: "Type",
                        value: node.type == Graph.subgraphType ? "Subgraph" : (schema?.displayName ?? node.type)))
        rows.append(Row(id: "node.id", kind: .info, label: "ID", value: node.id, tone: 1))
        if let state = model.nodeStates[model.nodeStatePrefix + node.id] {
            var tone = 0
            if case .failed = state { tone = 3 }
            rows.append(Row(id: "node.state", kind: .info, label: "Last run", value: Self.describe(state), tone: tone))
        }
        if node.type == Graph.subgraphType {
            rows.append(Row(id: "sub.buttons", kind: .buttons, options: [
                InspectorOption("open", "Open Subgraph"), InspectorOption("expand", "Expand"),
            ], press: { [weak model] b in
                if b == "open" { model?.enterSubgraph(id) } else { model?.expandSubgraph(id, undoManager: undo) }
            }))
            if let def = model.graph.subgraphDef(for: node)?.def {
                rows.append(Row(id: "sub.note", kind: .note, value: "\(def.graph.nodes.count) nodes inside; \(def.inputs.count) input\(def.inputs.count == 1 ? "" : "s"), "
                                + "\(def.outputs.count) output\(def.outputs.count == 1 ? "" : "s")."))
            }
        }
        if model.editingPath.isEmpty { rows += self.extras(model, node) }
        guard let schema else { return rows }
        let bound = model.boundInputs[node.id] ?? [:]
        rows.append(Row(id: "inputs", kind: .header, label: "Inputs"))
        for spec in schema.inputs where !(RemoteNodes.types.contains(node.type) && spec.name == "server")
            && !Self.hidesPath(node, spec) && !Self.hidesCharacter(node, spec) {
            let rid = "in.\(spec.name)"
            if case .link(let src, let out)? = node.inputs[spec.name] {
                rows.append(Row(id: rid, kind: .info, label: spec.name, value: "← \(src).\(out)"))
            } else if let port = bound[spec.name] {
                rows.append(Row(id: rid, kind: .info, label: spec.name, value: "← subgraph input \(port)"))
            } else if spec.type.isScalar {
                rows.append(self.editor(model, node, spec, id: rid))
            } else {
                rows.append(Row(id: rid, kind: .info, label: spec.name, value: "not connected", tone: spec.optional ? 1 : 3))
            }
        }
        if !schema.outputs.isEmpty {
            rows.append(Row(id: "outputs", kind: .header, label: "Outputs"))
            for o in schema.outputs {
                rows.append(Row(id: "out.\(o.name)", kind: .info, label: o.name, value: o.type.rawValue, tone: 1))
            }
        }
        return rows
    }

    /// An input's editor, by its widget.
    private func editor(_ model: AppModel, _ node: GraphNode, _ spec: InputSpec, id rid: String) -> Row {
        let undo = model.activeUndoManager
        let id = node.id, name = spec.name
        let value = model.editorLiteral(id, name)
        let text = GraphCards.format(value, spec)
        let setText: (String) -> Void = { [weak model] t in
            guard let model else { return }
            guard let literal = GraphCards.parse(t, spec) else { NSSound.beep(); return }
            model.setEditorLiteral(literal, node: id, input: name, undoManager: undo)
        }
        switch (spec.type, spec.widget) {
        case (.string, .text(multiline: true)?):
            return Row(id: rid, kind: .multiline, label: name, value: text, set: setText)
        case (.string, .filePath?):
            return Row(id: rid, kind: .path, label: name, value: text, set: setText, press: { _ in
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true
                if panel.runModal() == .OK, let url = panel.url { setText(url.path) }
            })
        case (.string, .library?):
            return self.libraryRow(model, node, input: name, id: rid)
        case (.string, .choice(let options)?):
            return Row(id: rid, kind: .choice, label: name, value: text,
                       options: options.map { InspectorOption($0, $0) } + (options.contains(text) || text.isEmpty ? [] : [InspectorOption(text, text)]),
                       set: setText)
        case (.int, .seed?):
            return Row(id: rid, kind: .seed, label: name, value: text, set: setText, press: { [weak model] _ in
                model?.setEditorLiteral(.int(Int.random(in: 0...Int(Int32.max))), node: id, input: name, undoManager: undo)
            })
        case (.int, _), (.float, _):
            return Row(id: rid, kind: .number, label: name, value: text, prompt: spec.zeroLabel ?? "", set: setText)
        case (.bool, _):
            return Row(id: rid, kind: .toggle, label: name, isOn: value == .bool(true), toggle: { [weak model] on in
                model?.setEditorLiteral(.bool(on), node: id, input: name, undoManager: undo)
            })
        case (.string, _):
            return Row(id: rid, kind: .text, label: name, value: text, set: setText)
        default:
            return Row(id: rid, kind: .info, label: name, value: spec.type.rawValue)
        }
    }

    /// The library picker: a base model or a LoRA from the Models window's library, and Add from Link… / Add File….
    private func libraryRow(_ model: AppModel, _ node: GraphNode, input: String, id rid: String) -> Row {
        let lib = model.store?.library
        let current: String = { if case .value(.string(let s))? = node.inputs[input] { return s }; return "" }()
        let isModel = input == "model"
        let family = RemoteNodes.libraryFamilies[node.type] ?? "flux.1"
        let id = node.id
        let p = InspectorRowItem.actionPrefix
        var options: [InspectorOption] = []
        if isModel {
            options.append(InspectorOption("", RemoteNodes.baseTitle(family: family)))
            for item in lib?.models(for: family) ?? [] { options.append(InspectorOption(item.id, item.title)) }
            options.append(InspectorOption(p + "link", "Add from Link…"))
        } else {
            options.append(InspectorOption("", "None"))
            for item in lib?.loras(for: model.loraFamily(for: node)) ?? [] { options.append(InspectorOption(item.id, item.title)) }
            options.append(InspectorOption(p + "link", "Add from Link…"))
            options.append(InspectorOption(p + "file", "Add File…"))
        }
        if !current.isEmpty, !options.contains(where: { $0.value == current }) {
            options.insert(InspectorOption(current, "Missing: \(current)"), at: 1)
        }
        return Row(id: rid, kind: .choice, label: input, value: current, options: options, set: { [weak model] v in
            model?.setLiteral(.string(v), node: id, input: input, undoManager: model?.activeUndoManager)
        }, press: { [weak model] action in
            guard let model else { return }
            if action == p + "link" {
                model.libraryRequest = isModel ? LibraryAddRequest(source: .link, node: id, input: input)
                    : LibraryAddRequest(source: .link, node: id)
            } else if action == p + "file", let url = chooseLoRAFile() {
                model.libraryRequest = LibraryAddRequest(source: .file(url), node: id)
            }
        })
    }

    // MARK: Extras: friendlier ways to set some nodes (NodeExtras)

    private func extras(_ model: AppModel, _ node: GraphNode) -> [Row] {
        let undo = model.activeUndoManager
        let id = node.id
        var rows: [Row] = []
        func note(_ key: String, _ text: String, tone: Int = 1) { rows.append(Row(id: "x.\(key)", kind: .note, value: text, tone: tone)) }
        func string(_ input: String) -> String {
            if case .string(let s)? = model.editorLiteral(id, input) { return s }
            return model.editorLiteral(id, input)?.description ?? ""
        }
        func int(_ input: String) -> Int {
            switch model.editorLiteral(id, input) {
            case .int(let v)?: return v
            case .double(let d)?: return Int(d)
            default: return 0
            }
        }
        switch node.type {
        case "LoadModel":
            let path = string("path")
            let current = URL(fileURLWithPath: path).standardizedFileURL.path
            let store = model.store
            let catalog = ModelCatalog.entries.compactMap { e in store?.installedURL(e.id).map { ($0.standardizedFileURL.path, e.name) } }
            let linked = store?.library.macModels().map { ($0.url.standardizedFileURL.path, "\($0.title) (fine-tune)") } ?? []
            var installed = catalog + linked
            if !installed.contains(where: { $0.0 == current }) { installed.append((current, (path as NSString).lastPathComponent)) }
            let setModel: (String) -> Void = { [weak model] p in
                model?.mutate("Change Model", undoManager: undo) { g in
                    try? g.setValue(.string(p), node: id, input: "path")
                    g = AppModel.syncingImg2Img(g)
                }
            }
            rows.append(Row(id: "x.model", kind: .header, label: "Model"))
            rows.append(Row(id: "x.model.pick", kind: .choice, label: "Model", value: current,
                            options: installed.map { InspectorOption($0.0, $0.1) }, set: setModel))
            rows.append(Row(id: "x.model.folder", kind: .buttons, label: model.modelStatus,
                            options: [InspectorOption("choose", "Choose Folder…")], press: { _ in
                                let panel = NSOpenPanel()
                                panel.canChooseDirectories = true
                                panel.canChooseFiles = false
                                panel.message = "Choose a model folder (with model_index.json or the model's config)."
                                if panel.runModal() == .OK, let url = panel.url { setModel(url.path) }
                            }))
        case "EmptyLatent", "EmptyVideoLatent":
            let video = node.type == "EmptyVideoLatent"
            let modelPath: String = {
                guard let m = model.firstNode(ofType: "LoadModel"), case .value(.string(let p))? = m.inputs["path"] else { return "" }
                return p
            }()
            let presets = !video ? GraphTemplates.sizePresets
                : (VideoFamily.of(path: modelPath) == .wan ? GraphTemplates.wanSizePresets : GraphTemplates.videoSizePresets)
            let w = int("width"), h = int("height")
            let selected = w == 0 && h == 0 ? -2 : (presets.firstIndex { $0.width == w && $0.height == h } ?? -1)
            var options = (video ? [] : [InspectorOption("-2", "Match reference image")])
            options += presets.indices.map { InspectorOption("\($0)", presets[$0].name) }
            options.append(InspectorOption("-1", "Custom"))
            rows.append(Row(id: "x.size", kind: .header, label: "Size"))
            rows.append(Row(id: "x.size.preset", kind: .choice, label: "Preset", value: "\(selected)", options: options,
                            set: { [weak model] v in
                                guard let i = Int(v), i >= 0 || i == -2 else { return }
                                let (pw, ph) = i == -2 ? (0, 0) : (presets[i].width, presets[i].height)
                                model?.mutate("Change Size", undoManager: undo) { g in
                                    try? g.setValue(.int(pw), node: id, input: "width")
                                    try? g.setValue(.int(ph), node: id, input: "height")
                                }
                            }))
        case "TextEncode":
            rows.append(Row(id: "x.prompt", kind: .header, label: "Prompt Tools"))
            if let mode = model.assistantMode {
                rows.append(Row(id: "x.prompt.running", kind: .status,
                                value: mode == .describe ? "Describing the image…" : "Rewriting the prompt…",
                                press: { [weak model] _ in model?.stopAssistant() }))
            } else {
                rows.append(Row(id: "x.prompt.tools", kind: .buttons, options: [
                    InspectorOption("enhance", "Enhance", enabled: model.canEnhance(id)),
                    InspectorOption("describe", "Describe Image", enabled: model.canDescribe(id)),
                ], press: { [weak model] b in
                    model?.runAssistant(b == "describe" ? .describe : .enhance, node: id, undoManager: undo)
                }))
            }
            rows.append(Row(id: "x.prompt.style", kind: .choice, label: "Style",
                            value: model.graph.metadata?[AppModel.styleKey(id)] ?? "",
                            options: [InspectorOption("", "None")] + model.styles.map { InspectorOption($0.name, $0.name) },
                            set: { [weak model] v in model?.setStyle(v.isEmpty ? nil : v, node: id, undoManager: undo) }))
            if let style = model.style(of: id) { note("prompt.template", style.template) }
            note("prompt.syntax", "{a|b|c} picks one option per run; __name__ picks a line from wildcards/name.txt.")
        case "LoadImage", "LoadMask":
            let isMask = node.type == "LoadMask"
            let path = model.resolvedPath(string("path"))
            let isReference = model.referenceImageNode?.id == id
            rows.append(Row(id: "x.image", kind: .header, label: isMask ? "Mask" : "Image"))
            if !path.isEmpty {
                var detail: [String] = []
                if let size = Self.pixelSize(path) { detail.append("\(size.width) × \(size.height)") }
                if isReference {
                    detail.append(model.maskPath != nil ? "Inpainting: only the painted area changes."
                                  : model.isOutpainting ? "Outpainting: the new border is generated."
                                  : model.isImg2Img ? "Image to image: redrawn from the prompt."
                                  : "Editing: describe the change in the prompt.")
                }
                rows.append(Row(id: "x.image.thumb", kind: .thumbnail, label: (path as NSString).lastPathComponent,
                                image: self.thumbnail(path), detail: detail.joined(separator: "\n")))
            }
            var buttons = [InspectorOption("choose", "Choose…")]
            if isReference, !path.isEmpty, model.hasImageSampler {
                buttons.append(InspectorOption("mask", model.maskPath == nil ? "Paint Mask…" : "Edit Mask…"))
                if model.maskPath != nil { buttons.append(InspectorOption("clear", "Clear Mask")) }
            }
            rows.append(Row(id: "x.image.buttons", kind: .buttons, options: buttons, press: { [weak model] b in
                guard let model else { return }
                switch b {
                case "mask": model.maskEditorTarget = MaskEditorTarget(imageNode: id, imagePath: path)
                case "clear": model.remove(.inpaint)
                default:
                    model.chooseAsset([.image], title: isMask ? "Mask" : "Image",
                                      message: "Images from elsewhere are copied into Assets › Input.", asMask: isMask) { url in
                        model.setEditorLiteral(.string(model.storedPath(url)), node: id, input: "path", undoManager: undo)
                    }
                }
            }))
        case "LoadVideo", "LoadAudio":
            let isVideo = node.type == "LoadVideo"
            let stored = string("path")
            rows.append(Row(id: "x.media", kind: .header, label: isVideo ? "Video" : "Sound"))
            rows.append(Row(id: "x.media.choose", kind: .buttons, label: (stored as NSString).lastPathComponent,
                            options: [InspectorOption("choose", "Choose…")], press: { [weak model] _ in
                                guard let model else { return }
                                model.chooseAsset(isVideo ? [.movie] : [.audio], title: isVideo ? "Video" : "Sound",
                                                  message: "Files from elsewhere are copied into Assets › Input.") { url in
                                    model.setEditorLiteral(.string(model.storedPath(url)), node: id, input: "path", undoManager: undo)
                                }
                            }))
        case "TextToSpeech":
            let modelPath: String = {
                guard let m = model.firstNode(ofType: "LoadModel"), case .value(.string(let p))? = m.inputs["path"] else { return "" }
                return p
            }()
            rows.append(Row(id: "x.voice", kind: .header, label: "Voice"))
            rows.append(Row(id: "x.voice.preview", kind: .buttons, options: [
                InspectorOption("preview", "Preview Voice", enabled: !model.isRunning),
            ], press: { [weak model] _ in
                let speed: Double = {
                    switch model?.editorLiteral(id, "speed") {
                    case .double(let d)?: return d
                    case .int(let i)?: return Double(i)
                    default: return 1
                    }
                }()
                model?.previewVoice(string("voice"), speed: speed, modelPath: modelPath)
            }))
            note("voice.grades", "Grades (A to F) are from the model's authors: how well each voice was trained.")
        case let t where RemoteNodes.types.contains(t):
            rows += self.promptBuilderRows(model, node)
            rows += self.gpuServerRows(model, node)
        case "PromptEngine":
            let names = model.promptsModel.savedCharacters().map(\.name).sorted()
            let linked: Bool = { if case .link? = node.inputs["character"] { return true }; return false }()
            let current = string("character")
            rows.append(Row(id: "x.engine", kind: .header, label: "Prompt Engine"))
            if !linked {
                var options = [InspectorOption("", "None")] + names.map { InspectorOption($0, $0) }
                if !current.isEmpty, !names.contains(current) { options.append(InspectorOption(current, "\(current) (not saved)")) }
                rows.append(Row(id: "x.engine.character", kind: .choice, label: "Character", value: current, options: options,
                                enabled: !(names.isEmpty && current.isEmpty), set: { [weak model] v in
                                    model?.setEditorLiteral(.string(v), node: id, input: "character", undoManager: undo)
                                }))
            }
            note("engine.about", "An agent turns the idea into a prompt for the target model: it drafts it on the GPU server, looks, fixes "
                 + "what's wrong and passes the best prompt, negative, LoRAs, seed and picture on. Each draft waits on a cost "
                 + "sheet; the engine's language model is billed per GPU second too. The same idea and settings reuse the "
                 + "last result.")
            if let s = model.promptEngineNodeSession {
                note("engine.status", s.record.status.isEmpty ? "Starting…" : s.record.status)
            }
        case "RemoteLoRA", "LoRA":
            rows += self.loraCard(model, node)
            note("lora.about", node.type == "RemoteLoRA"
                 ? "A LoRA for a Cloud GPU image or video node (FLUX.1 dev, Qwen-Image, SD 3.5 Large, SDXL, Anima, Chroma, Wan 2.2, MiniMax H3, LTX-2.3), picked from the library (Models window). One "
                   + "added from a link is downloaded by the server itself; a file is uploaded with the first job. "
                   + "Chain up to four; strength 0 skips one."
                 : "A LoRA for this workflow's model, picked from the library (Models window): add one from a "
                   + "Civitai or Hugging Face link, or a file. One that isn't on this Mac yet is downloaded on the "
                   + "first run. Trigger words from Civitai show on the node.")
        default:
            break
        }
        return rows
    }

    /// The Prompt Builder and Engine Chat for a Cloud GPU image or video node, unless its prompt is wired.
    private func promptBuilderRows(_ model: AppModel, _ node: GraphNode) -> [Row] {
        guard let target = Self.promptBuilderTarget(model, node) else { return [] }
        let linked: Bool = { if case .link? = node.inputs["prompt"] { return true }; return false }()
        return [
            Row(id: "x.builder", kind: .header, label: "Prompt"),
            Row(id: "x.builder.buttons", kind: .buttons, options: [
                InspectorOption("builder", "Prompt Builder…", enabled: !linked),
                InspectorOption("engine", "Engine Chat…", enabled: !linked),
            ], press: { [weak model] b in
                guard let model else { return }
                if b == "builder" { model.promptBuilderTarget = target } else { model.openPromptDock(target, in: model.active) }
            }),
        ]
    }

    /// What the Prompt Builder writes into for a node: its prompt model (and an SDXL fine-tune's base), whether it has
    /// a negative, and its LoRAs' family; nil for a node that takes no prompt the builder can write.
    static func promptBuilderTarget(_ model: AppModel, _ node: GraphNode) -> PromptBuilderTarget? {
        let base: String? = {
            guard case .value(.string(let id))? = node.inputs["model"], !id.isEmpty else { return nil }
            return model.store?.library.item(id)?.baseModel
        }()
        guard let pm = PromptBuilderDraft.promptModel(nodeType: node.type, baseModel: base) else { return nil }
        let schema = model.schema(for: node)
        return PromptBuilderTarget(id: node.id, model: pm, takesNegative: schema?.input("negative") != nil,
                                   loraFamily: schema?.input("loras") != nil ? RemoteNodes.libraryFamilies[node.type] : nil)
    }

    /// A Cloud GPU node's server: which one, and what it says about this node's task.
    private func gpuServerRows(_ model: AppModel, _ node: GraphNode) -> [Row] {
        let store = model.connections
        let servers = store.gpuServers
        let id = node.id
        let undo = model.activeUndoManager
        var rows: [Row] = [Row(id: "x.gpu", kind: .header, label: "GPU Server")]
        let selection: String = { if case .string(let s)? = model.editorLiteral(id, "server") { return s }; return "" }()
        if servers.isEmpty {
            rows.append(Row(id: "x.gpu.none", kind: .note,
                            value: "These nodes run on a GPU server: Modal (billed per second) or your own GPU box."))
            rows.append(Row(id: "x.gpu.add", kind: .buttons, options: [InspectorOption("add", "Add a GPU Server…")],
                            press: { [weak model] _ in model?.showServersPanel = true }))
        } else {
            var options = [InspectorOption("", "First (\(servers[0].name))")] + servers.map { InspectorOption($0.id, $0.name) }
            if !selection.isEmpty, !servers.contains(where: { $0.id == selection }) {
                options.append(InspectorOption(selection, "Removed server"))
            }
            rows.append(Row(id: "x.gpu.server", kind: .choice, label: "Server", value: selection, options: options,
                            set: { [weak model] v in model?.setEditorLiteral(.string(v), node: id, input: "server", undoManager: undo) }))
            let sid = selection.isEmpty ? servers[0].id : selection
            if case .gpuOnline(let info)? = store.status[sid], let taskID = RemoteNodes.taskID(forNodeType: node.type),
               let task = info.task(taskID) {
                rows.append(Row(id: "x.gpu.task", kind: .note, value: task.installed
                                ? "\(task.gpu)" + (task.pricePerSecond.map { String(format: ", $%.2f an hour with its memory and CPU, billed per second", $0 * 3600) } ?? "")
                                : "\(task.title) isn't downloaded on this server yet: run its download step.", tone: task.installed ? 1 : 2))
                if let voices = task.params?["voice"]?.choices, voices != RemoteNodes.speechVoices {
                    let current: String = { if case .string(let s)? = model.editorLiteral(id, "voice") { return s }; return "" }()
                    rows.append(Row(id: "x.gpu.voice", kind: .choice, label: "Server voice", value: current,
                                    options: voices.map { InspectorOption($0, $0) }, set: { [weak model] v in
                                        model?.setEditorLiteral(.string(v), node: id, input: "voice", undoManager: undo)
                                    }))
                }
            }
            // A server not checked yet is checked once.
            for c in servers where (store.status[c.id] == nil || store.status[c.id] == .unknown)
                && self.checked.insert("server:" + c.id).inserted {
                Task { await store.test(c.id) }
            }
        }
        if let text = Self.remoteNotes[node.type] { rows.append(Row(id: "x.gpu.about", kind: .note, value: text)) }
        return rows
    }

    /// The picked library LoRA: its picture, title, base model and size.
    private func loraCard(_ model: AppModel, _ node: GraphNode) -> [Row] {
        guard case .value(.string(let id))? = node.inputs["lora"], !id.isEmpty, let lib = model.store?.library,
              let item = lib.item(id) else { return [] }
        var detail: [String] = [item.family].compactMap { $0 }
        if let b = item.bytes { detail.append(ByteCountFormatter.string(fromByteCount: b, countStyle: .file)) }
        let image = lib.thumbnail(item).flatMap { self.thumbnail($0.path) }
        var rows = [
            Row(id: "x.lora", kind: .header, label: "LoRA"),
            Row(id: "x.lora.card", kind: .thumbnail, label: item.title, image: image, detail: detail.joined(separator: " · ")),
        ]
        if let base = item.baseModel, let fam = model.loraFamily(for: node),
           let fits = LoRASources.civitaiBaseModels(for: fam), !fits(base) {
            rows.append(Row(id: "x.lora.base", kind: .note, value: "Made for \(base)", tone: 3))
        }
        if !item.triggerWords.isEmpty {
            let words = item.triggerWords
            // The prompt the trigger words belong in: the cloud node's, or the first Text Encode's.
            let target: (node: String, input: String)? = node.type == "RemoteLoRA"
                ? model.cloudImageNode.map { ($0.id, "prompt") } : model.firstNode(ofType: "TextEncode").map { ($0.id, "prompt") }
            func prompt(_ t: (node: String, input: String)) -> String {
                if case .value(.string(let s))? = model.graph[t.node]?.inputs[t.input] { return s }
                return ""
            }
            var buttons = [InspectorOption("copy", "Copy")]
            if let target {
                let p = prompt(target).lowercased()
                buttons.append(InspectorOption("add", "Add to Prompt", enabled: !words.allSatisfy { p.contains($0.lowercased()) }))
            }
            rows.append(Row(id: "x.lora.words", kind: .note, value: "Trigger words: " + words.joined(separator: ", ")))
            rows.append(Row(id: "x.lora.wordButtons", kind: .buttons, options: buttons, press: { [weak model] b in
                guard let model else { return }
                if b == "copy" {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(words.joined(separator: ", "), forType: .string)
                } else if let target {
                    let current = prompt(target).trimmingCharacters(in: .whitespacesAndNewlines)
                    let missing = words.filter { !current.lowercased().contains($0.lowercased()) }
                    guard !missing.isEmpty else { return }
                    let joined = missing.joined(separator: ", ")
                    model.setLiteral(.string(current.isEmpty ? joined : current + ", " + joined), node: target.node,
                                     input: target.input, undoManager: model.activeUndoManager)
                }
            }))
        }
        // Where it's installed is otherwise checked only while the Models window is open.
        if self.checked.insert("lora:" + item.id).inserted { lib.checkServers(model.connections.gpuServers.map(\.id)) }
        return rows
    }

    // MARK: Helpers

    /// A LoRA node's file path is only for graphs saved before the library: hidden once a library LoRA is picked.
    static func hidesPath(_ node: GraphNode, _ spec: InputSpec) -> Bool {
        guard spec.name == "path", node.type == "LoRA" || node.type == "RemoteLoRA" else { return false }
        if case .value(.string(let id))? = node.inputs["lora"], !id.isEmpty { return true }
        if case .value(.string(let p))? = node.inputs["path"], !p.isEmpty { return false }
        return true
    }

    /// The Prompt Engine node's character is set with the menu in its own section (shown here only when wired).
    static func hidesCharacter(_ node: GraphNode, _ spec: InputSpec) -> Bool {
        guard node.type == "PromptEngine", spec.name == "character" else { return false }
        if case .link? = node.inputs["character"] { return false }
        return true
    }

    static func describe(_ s: NodeRunState) -> String {
        switch s {
        case .pending: return "waiting"
        case .running(let step, let total): return total > 0 ? "running \(step)/\(total)" : "running"
        case .cached: return "cached"
        case .done(let secs, let peak):
            return String(format: "%.2fs", secs) + (peak.map { String(format: ", peak %.1f GB", Double($0) / 1e9) } ?? "")
        case .failed(let m): return "failed: \(m)"
        }
    }

    /// A picture's thumbnail, read once per path.
    private func thumbnail(_ path: String) -> NSImage? {
        if let cached = self.thumbs[path] { return cached }
        guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 192,
              ] as CFDictionary) else { return nil }
        let image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        self.thumbs[path] = image
        return image
    }

    static func pixelSize(_ path: String) -> (width: Int, height: Int)? {
        guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int
        else { return nil }
        return (w, h)
    }

    /// What a Cloud GPU node's section says about it, by type.
    static let remoteNotes: [String: String] = [
        "RemoteWanTextToVideo": wanNote, "RemoteWanImageToVideo": wanNote,
        "RemoteLongCatAvatar": "A talking clip from a picture and speech, 8 steps. Connect audio 2 for a second speaker: audio "
            + "is the left-hand person, audio 2 the right-hand one, on one timeline (pad each with silence "
            + "where the other speaks). Use clean speech, with no music under it.",
        "RemoteWanAnimate": "The picture's character moves as the person in the clip moves, expressions included, in the "
            + "picture's scene (not the clip's). Use a full-body picture for a full-body clip. Start and seconds "
            + "pick the part of the clip to copy; its sound stays on the result.",
        "RemoteTextToSpeech": "Connect a reference clip to clone its voice (a few seconds; its transcript helps). Otherwise it "
            + "speaks with the chosen voice, or with \"designed\", a new voice made from the description. "
            + "With a built-in voice, the description sets the delivery (\"excited, whispering\").",
        "RemoteH3Image": "A picture from the prompt, or from up to four reference pictures named in the prompt as "
            + "<Picture 1>…<Picture 4> (\"the woman in <Picture 1> sits in the café of <Picture 2>\"). It "
            + "follows long, detailed descriptions best. Six fixed steps, no negative prompt. MiniMax H3 "
            + "Image's licence excludes the US, EU, UK and Korea without MiniMax's own licence.",
        "RemoteHunyuan3D": "Hunyuan3D 2.1 turns one picture of an object into a 3D model with PBR textures (GLB for game "
            + "engines, USDZ for viewing). About a minute per textured model on an L40S. Connect a 3D model "
            + "to mesh to redo only its texture. Licence: not for the EU, UK or South Korea.",
        "RemoteMeshOps": "Rotates, resizes, moves the pivot and cuts the faces of a 3D model on the server's CPU (no GPU; a "
            + "fraction of a cent). Size is in metres along the chosen axis; 0 keeps it, and so does 0 faces. "
            + "Every run writes a new GLB and USDZ, so a GLB without a USDZ gets one.",
        "RemoteH3Video": "A clip with its own sound (dialogue, effects, ambience), 5–15 s at 24 fps: from the prompt "
            + "alone, or from a first and/or last frame. " + h3Note,
        "RemoteH3References": "A clip from reference pictures and voice or music clips (2–15 s each); name them in the "
            + "prompt as <Picture 1>, <Audio 1>. " + h3Note,
        "RemoteLTX23": "A clip with synchronized sound, 1\u{2013}10 s: from the prompt alone, or from a start picture "
            + "(connect Load Image to image). Fast runs the official distilled model, 8 steps, for iterating; off (Quality): the full "
            + "model, 30 steps with guidance and a negative prompt, several times the GPU time, for the final render. A fine-tune from the library keeps its own weights.",
        "RemoteBreezeSpeech": "English and Chinese. Connect a reference clip and type its exact transcript to clone its voice; "
            + "add an instruction to direct it (\"slowly, restrained\"). Without a clip, the instruction "
            + "describes a new voice. Vocal events go in the text: (laugh), (sigh), (clears throat). "
            + "Breeze TTS 2 is for research and non-commercial use only, and so is what it makes.",
    ]
    static let wanNote = "The negative prompt works with fast on too: it steers inside the model (Normalized Attention "
        + "Guidance, a few percent slower). With fast off, or guidance above 1, it uses classifier-free "
        + "guidance, which runs each step twice."
    static let h3Note = "Write dialogue as <d>[English] the line</d>. Fast: the Turbo LoRA, 8 steps, for iterating. "
        + "Off (Quality): the full model, 49 steps, about six times the GPU time, for the final render. MiniMax H3's licence excludes the US, EU, UK and Korea without MiniMax's "
        + "own licence, and products made with it must show \"MiniMax H3\"."
}
