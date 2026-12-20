import AppKit
import Foundation
import MetalGraphicsLib
import MGSurfaces
import ReactiveUI

/// Add a Model from a Link (docs/metalgraphics-migration-plan.md, phase 5.3), a sheet on the main window: the link
/// (or, on This Mac, a .gguf file and its vision projector), Look Up (size, context, which GPUs it fits), then the
/// quantization, GPUs, context, name and id, and Install. The app's bridge looks it up and installs it.
@Component
public final class LLMAddPanel: SingleChildElement {
    @Bindable let model: LanguageModelsModel
    let store: LanguageModelsStore

    public init(store: LanguageModelsStore = .shared) {
        self.model = store.model
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 14) {
            Text("Add a Model from a Link").font(Theme.current.typography.headline)
            Text("A Hugging Face model (owner/name or its URL) in safetensors (full precision, FP8, AWQ, GPTQ) or GGUF, or a Civitai model with a GGUF file or a zipped model folder. It downloads to the GPU server; nothing comes to this Mac.")
                .font(Theme.current.typography.subheadline)
                .foregroundColor(.secondaryLabel)
            Form {
                Section {
                    if self.model.addServers.count > 1 {
                        LabeledContent("Server") {
                            Menu(self.model.addServerTitle, items: self.serverEntries).help("The server it downloads to")
                        }
                    }
                    LabeledContent("Link") {
                        HStack(spacing: 8) {
                            TextField("", text: $model.addLink,
                                      prompt: self.model.addLocal ? "A Hugging Face GGUF link, or choose a .gguf file on this Mac"
                                          : "Qwen/Qwen3.8-Flash-Next-FP8 or a Civitai link")
                                .onSubmit(self.lookUp)
                                .frame(width: 300)
                            Button("Look Up") { self.lookUp() }
                                .buttonStyle(.bordered)
                                .disabled(self.model.addLink.trimmingCharacters(in: .whitespaces).isEmpty || self.model.addBusy)
                        }
                    }
                    if self.model.addLocal {
                        LabeledContent("File") {
                            HStack(spacing: 8) {
                                if !self.model.addFile.isEmpty {
                                    Text(self.model.addFile).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel).lineLimit(1)
                                }
                                Button("Choose GGUF File…") { self.store.request(.chooseFile) }
                                    .buttonStyle(.bordered)
                                    .disabled(self.model.addBusy)
                            }
                        }
                        if !self.model.addFile.isEmpty {
                            LabeledContent("Vision projector") {
                                HStack(spacing: 8) {
                                    Text(self.model.addProjector.isEmpty ? "none" : self.model.addProjector)
                                        .font(Theme.current.typography.footnote)
                                        .foregroundColor(.secondaryLabel)
                                        .lineLimit(1)
                                    Button(self.model.addProjector.isEmpty ? "Choose Projector…" : "Choose Another…") { self.store.request(.chooseProjector) }
                                        .buttonStyle(.bordered)
                                        .disabled(self.model.addBusy)
                                    if !self.model.addProjector.isEmpty {
                                        Button("Remove") { self.store.request(.removeProjector) }
                                            .buttonStyle(.bordered)
                                            .disabled(self.model.addBusy)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            if self.model.addFound {
                VStack(alignment: .leading, spacing: 4) {
                    Text(self.model.addRepo).font(Theme.current.typography.callout).fontWeight(.semibold)
                    Text(self.model.addFacts).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
                    Text(self.model.addParsers).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
                    if !self.model.addNotes.isEmpty {
                        Text(self.model.addNotes).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
                    }
                    if !self.model.addNoFit.isEmpty {
                        Text(self.model.addNoFit).font(Theme.current.typography.footnote).foregroundColor(.destructive)
                    }
                }
                Form {
                    Section {
                        if self.model.addQuants.count > 1 {
                            LabeledContent("Quantization") {
                                Menu(self.model.addQuantTitle, items: self.quantEntries).help("The GGUF file it downloads")
                            }
                        }
                        LabeledContent("GPUs") {
                            Menu(self.model.addGPUTitle, items: self.gpuEntries).help("The GPUs it runs on")
                        }
                        LabeledContent("Context") {
                            Menu(self.model.addContextTitle, items: self.contextEntries).help("How many tokens of context")
                        }
                        TextField("Name", text: $model.addName, prompt: "Name")
                        TextField("ID", text: $model.addID, prompt: "ID")
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            if !self.model.addError.isEmpty {
                HStack(alignment: .top, spacing: 6) {
                    Image(nsImage: ChatIcons.symbol("xmark.octagon")).renderingMode(.template).foregroundColor(.destructive)
                    Text(self.model.addError).font(Theme.current.typography.subheadline).foregroundColor(.destructive).lineLimit(6)
                }
            }
            HStack(spacing: 8) {
                if self.model.addBusy {
                    AnimatedIcon(.spinner, trigger: .none, loop: true).foregroundColor(.secondaryLabel).iconSize(12)
                }
                Spacer()
                Button("Cancel") { self.store.request(.close) }.buttonStyle(.bordered)
                Button("Install") { self.store.request(.install) }
                    .buttonStyle(.borderedProminent)
                    .disabled(!self.model.addCanInstall)
            }
        }
        .padding(20)
        .frame(width: 560, alignment: .leading)
    }

    func lookUp() {
        guard !self.model.addLink.trimmingCharacters(in: .whitespaces).isEmpty, !self.model.addBusy else { return }
        self.store.request(.lookUp)
    }

    func serverEntries() -> [UIElement] {
        let store = self.store
        return self.model.addServers.map { s in MenuItem(s.title, checked: s.checked) { store.request(.addServer(s.id)) } }
    }

    func quantEntries() -> [UIElement] {
        let store = self.store
        return self.model.addQuants.map { q in MenuItem(q.title, checked: q.checked) { store.request(.quant(q.id)) } }
    }

    func gpuEntries() -> [UIElement] {
        let store = self.store
        return self.model.addGPUs.enumerated().map { i, o in MenuItem(o.title, checked: o.checked) { store.request(.gpu(i)) } }
    }

    func contextEntries() -> [UIElement] {
        let store = self.store
        return self.model.addContexts.map { c in
            MenuItem(c.title, checked: c.checked) { store.request(.context(Int(c.id) ?? 0)) }
        }
    }
}

/// An installed model's GPUs, context and start-up (docs/metalgraphics-migration-plan.md, phase 5.3), a sheet on the
/// main window: the options it fits, from the facts the server kept, the GPUs to try when its own doesn't come, how
/// the weights load, a GPU snapshot, MTP, and how long its starts take. It takes effect the next time it starts (a
/// running one can restart now).
@Component
public final class LLMSettingsPanel: SingleChildElement {
    @Bindable let model: LanguageModelsModel
    let store: LanguageModelsStore
    @State var slot: [ModelsRowID] = [ModelsRowID("fallbacks")]

    public init(store: LanguageModelsStore = .shared) {
        self.model = store.model
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 14) {
            Text(self.model.setTitle).font(Theme.current.typography.headline)
            if self.model.setLoaded {
                Form {
                    Section {
                        LabeledContent("Context") {
                            Menu(self.model.setContextTitle, items: self.contextEntries).help("How many tokens of context")
                        }
                        LabeledContent("GPUs") {
                            HStack(spacing: 8) {
                                if self.model.setReplanning {
                                    AnimatedIcon(.spinner, trigger: .none, loop: true).foregroundColor(.secondaryLabel).iconSize(12)
                                }
                                Menu(self.model.setGPUTitle, items: self.gpuEntries).help("The GPUs it starts on")
                            }
                        }
                    }
                    if self.model.setFallbacks {
                        Section(self.model.setFallbackTitle) {
                            if self.model.setFallbackEmpty.isEmpty {
                                VList(alignment: .leading, spacing: 4, items: self.slot) { _ in LLMFallbackRows(store: self.store) }
                            } else {
                                Text(self.model.setFallbackEmpty).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
                            }
                            Menu("Add a GPU to Try", items: self.fallbackEntries).help(self.model.setFallbackHelp)
                        }
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                if !self.model.setSmaller.isEmpty {
                    Text(self.model.setSmaller).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
                }
                if !self.model.setNote.isEmpty {
                    Text(self.model.setNote).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
                }
                if !self.model.setAgents.isEmpty {
                    Text(self.model.setAgents).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
                }
                Form {
                    Section("Start-up") {
                        LabeledContent("Weight loading") {
                            Menu(self.model.setLoadFormatTitle, items: self.loadFormatEntries).help(self.model.setLoadFormatHelp)
                        }
                        Toggle("GPU snapshot (experimental)", isOn: $model.setSnapshot)
                            .disabled(!self.model.setSnapshotEnabled)
                            .help(self.model.setSnapshotHelp)
                    }
                    if self.model.setHasMTP {
                        Section("Replies") {
                            Toggle("Faster replies (MTP)", isOn: $model.setMTP).help(self.model.setMTPHelp)
                        }
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                if !self.model.setColdStart.isEmpty {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(self.model.setColdStart).font(Theme.current.typography.subheadline)
                        Text(self.model.setLastStart).font(Theme.current.typography.subheadline).foregroundColor(.secondaryLabel)
                    }
                }
                if self.model.setRunning {
                    Text("The model is running: the change applies after it restarts.")
                        .font(Theme.current.typography.subheadline)
                        .foregroundColor(.secondaryLabel)
                }
            } else if self.model.setError.isEmpty {
                AnimatedIcon(.spinner, trigger: .none, loop: true).foregroundColor(.secondaryLabel).iconSize(12)
            }
            if !self.model.setError.isEmpty {
                HStack(alignment: .top, spacing: 6) {
                    Image(nsImage: ChatIcons.symbol("xmark.octagon")).renderingMode(.template).foregroundColor(.destructive)
                    Text(self.model.setError).font(Theme.current.typography.subheadline).foregroundColor(.destructive).lineLimit(6)
                }
            }
            HStack(spacing: 8) {
                if self.model.setBusy {
                    AnimatedIcon(.spinner, trigger: .none, loop: true).foregroundColor(.secondaryLabel).iconSize(12)
                }
                Spacer()
                Button("Cancel") { self.store.request(.close) }.buttonStyle(.bordered)
                if self.model.setRunning {
                    Button("Save and Restart") { self.store.request(.save(restart: true)) }
                        .buttonStyle(.bordered)
                        .disabled(!self.model.setLoaded || self.model.setBusy)
                }
                Button("Save") { self.store.request(.save(restart: false)) }
                    .buttonStyle(.borderedProminent)
                    .disabled(!self.model.setLoaded || self.model.setBusy)
            }
        }
        .padding(20)
        .frame(width: 520, alignment: .leading)
    }

    func contextEntries() -> [UIElement] {
        let store = self.store
        return self.model.setContexts.map { c in
            MenuItem(c.title, checked: c.checked) { store.request(.setContext(Int(c.id) ?? 0)) }
        }
    }

    func gpuEntries() -> [UIElement] {
        let store = self.store
        return self.model.setGPUs.enumerated().map { i, o in MenuItem(o.title, checked: o.checked) { store.request(.setGPU(i)) } }
    }

    func loadFormatEntries() -> [UIElement] {
        let store = self.store
        return self.model.setLoadFormats.map { f in
            MenuItem(f.title, checked: f.checked, disabled: !self.model.setLoadFormatEnabled) { store.request(.loadFormat(f.id)) }
        }
    }

    /// The GPUs the list can take, or why there are none.
    func fallbackEntries() -> [UIElement] {
        let store = self.store
        let choices = self.model.setFallbackChoices
        guard !choices.isEmpty else { return [MenuSectionHeader("No other GPU fits this model and context")] }
        return choices.enumerated().map { i, o in MenuItem(o.title) { store.request(.addFallback(i)) } }
    }
}

/// The fallback list's rows, refreshed from the store by hand.
@Component
public final class LLMFallbackRows: SingleChildElement {
    let store: LanguageModelsStore
    @State var rows: [ModelsRowID] = []

    public init(store: LanguageModelsStore) {
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VList(alignment: .leading, spacing: 4, items: self.rows) { row in
            LLMFallbackRow(store: self.store, item: self.store.fallback(row.id) ?? LLMFallbackItem(id: row.id))
        }
    }

    public override func onMount(_ context: UIContext) {
        self.store.fallbackChanges.add(self, token: 0)
        self.refresh()
    }

    public override func onUnmount(_ context: UIContext) {
        self.store.fallbackChanges.remove(self)
    }

    public override func __modelDidChange(_ token: Int, _ animated: Bool) { self.refresh() }

    private func refresh() {
        let rows = self.store.fallbackRows
        if rows != self.rows { self.rows = rows }
    }
}

/// One GPU to try: "2. Try H200", its price, whether it is too small for the context, and buttons to try it earlier
/// or not at all.
@Component
public final class LLMFallbackRow: SingleChildElement {
    @Bindable let item: LLMFallbackItem
    let store: LanguageModelsStore

    public init(store: LanguageModelsStore, item: LLMFallbackItem) {
        self.item = item
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        HStack(spacing: 6) {
            Text(self.item.title).font(Theme.current.typography.callout)
            if !self.item.price.isEmpty {
                Text(self.item.price).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
            }
            if !self.item.warning.isEmpty {
                Text(self.item.warning).font(Theme.current.typography.footnote).foregroundColor(.warning)
            }
            if !self.item.note.isEmpty {
                Text(self.item.note).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
            }
            Spacer()
            Button(action: self.earlier) { Image(nsImage: ChatIcons.symbol("arrow.up")).renderingMode(.template) }
                .buttonStyle(.borderless)
                .disabled(self.item.index == 0)
                .accessibilityLabel("Try it earlier")
                .help("Try it earlier")
            Button(action: self.remove) { Image(nsImage: ChatIcons.symbol("minus.circle")).renderingMode(.template) }
                .buttonStyle(.borderless)
                .accessibilityLabel("Don't try this GPU")
                .help("Don't try this GPU")
        }
    }

    func earlier() { self.store.request(.fallbackUp(self.item.index)) }
    func remove() { self.store.request(.removeFallback(self.item.index)) }
}
