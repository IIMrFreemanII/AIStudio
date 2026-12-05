import UniformTypeIdentifiers
import LLMClient
import MGDesign
import SwiftUI
import ChatKit
import NodesRemote

/// Asks for the Add a Model sheet (optionally on a given server).
package struct LLMAddRequest: Identifiable {
    package let id = UUID()
    var serverID: String?
}

/// Asks for an installed model's settings sheet.
package struct LLMSettingsRequest: Identifiable {
    package let id = UUID()
    var key: LLMKey
    /// Snapshots: the plan to show instead of asking the server.
    var preview: LLMPlan? = nil
    package init(key: LLMKey, preview: LLMPlan? = nil) { self.key = key; self.preview = preview }
}

/// The user’s logins for model links, read only when they’re saved.
@MainActor
enum LinkLogins {
    static var hf: String? { HFToken.isSaved ? HFToken.read() : nil }
    static var civitai: String? { SavedToken.civitai.isSaved ? SavedToken.civitai.read() : nil }
}

/// Servers panel section: the language models on the GPU servers, installs in progress, and Add from Link.
package struct LLMModelsSection: View {
    package init() {}
    @Environment(ChatsModel.self) private var model

    package var body: some View {
        let llm = model.llm
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                MGListHeader(title: "Language Models")
                Button { model.llmAddRequest = LLMAddRequest() } label: { Image(systemName: "plus") }
                    .buttonStyle(.mg(.icon))
                    .disabled(llm.gpuServers.isEmpty)
                    .mgHelp("Add a model from a Hugging Face link").accessibilityLabel("Add a model")
                    .padding(.top, 8)
            }
            ForEach(llm.servers) { s in
                if let error = llm.errors[s.id] {
                    Text("\(s.name): \(error)").font(.mgFootnote).foregroundStyle(MG.destructive)
                        .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 8)
                }
                ForEach((llm.listings[s.id]?.installs ?? [:]).sorted { $0.key < $1.key }, id: \.key) { id, state in
                    InstallRow(id: id, state: state)
                }
                ForEach(llm.listings[s.id]?.models ?? []) { m in
                    let key = LLMKey(serverID: s.id, modelID: m.id)
                    LLMModelRow(model: m, status: llm.status(key), server: llm.servers.count > 1 ? s.name : nil,
                                busy: llm.pending[key] == .removing ? "Removing…" : nil,
                                failure: llm.actionErrors[key], dismissFailure: { llm.actionErrors[key] = nil })
                        .contentShape(Rectangle())
                        .onTapGesture { model.chat(with: key) }
                        .mgHelp("Chat with \(m.name)")
                        .mgContextMenu {
                            MGMenuItem.button("New Chat", icon: "square.and.pencil") { model.newChat(model: key) }
                            let idle = llm.pending[key] == nil
                            if key.isClaude {
                                // Read-only: nothing to start, shut down, configure or remove.
                            } else if let busy = llm.busyLabel(key), llm.pending[key] != .starting {
                                MGMenuItem.button(busy, icon: "power", enabled: false) {}
                            } else if llm.status(key)?.isStopping == true {
                                MGMenuItem.button("Shutting Down…", icon: "power", enabled: false) {}
                            } else if llm.status(key)?.isStarting == true {
                                MGMenuItem.button("Cancel the Start", icon: "xmark.circle") { Task { await llm.stop(key) } }
                            } else if llm.status(key)?.isActive == true {
                                MGMenuItem.button("Shut Down GPU", icon: "power") { Task { await llm.stop(key) } }
                            } else {
                                MGMenuItem.button("Start", icon: "play") { Task { await llm.warm(key) } }
                            }
                            if !key.isClaude {
                                MGMenuItem.button(LocalMacSource.isLocal(key.serverID) ? "Context…" : "GPUs and Context…", icon: "slider.horizontal.3", enabled: idle) {
                                    model.llmSettingsRequest = LLMSettingsRequest(key: key)
                                }
                                if !LocalMacSource.isLocal(key.serverID), LocalServer.shared.available {
                                    MGMenuItem.button("Make Mac Copy…", icon: "laptopcomputer.and.arrow.down",
                                                      enabled: !llm.macCopies.hasJob(key)) {
                                        Task {
                                            if let offer = await llm.macCopies.offer(key) {
                                                (llm.presentMacCopyOffer ?? { $0.run() })(offer)
                                            }
                                        }
                                    }
                                }
                                MGMenuItem.divider
                                MGMenuItem.button("Remove…", enabled: idle, destructive: true) { confirmRemove(key, m) }
                            }
                        }
                }
                if LocalMacSource.isLocal(s.id) {
                    // The Mac copies in progress: always visible when the command that starts them is (This Mac is a
                    // source whenever the local server can run).
                    ForEach(llm.macCopies.sortedJobs) { job in
                        MacCopyRow(job: job, serverName: llm.servers.first { $0.id == job.id.serverID }?.name,
                                   cancel: { llm.macCopies.cancel(job.id) },
                                   retry: { llm.macCopies.start(job.id) })
                    }
                }
            }
            if !llm.servers.isEmpty && llm.models.isEmpty && llm.listings.values.allSatisfy({ $0.installs.isEmpty }) {
                Text("Add any model by its Hugging Face link (safetensors: full, FP8, AWQ or GPTQ). The server downloads it and picks the cheapest GPUs it fits on.")
                    .font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
                    .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 8)
            }
        }
        .task { await llm.refreshAll(); llm.start() }
        .alert("Make Mac Copy", isPresented: Binding(get: { llm.macCopies.lastError != nil },
                                                     set: { if !$0 { llm.macCopies.lastError = nil } })) {
            Button("OK") { llm.macCopies.lastError = nil }
        } message: { Text(llm.macCopies.lastError ?? "") }
    }

    func confirmRemove(_ key: LLMKey, _ m: LLMModel) {
        model.host.presenter.alert("Remove \(m.name) from the server?",
                              message: "Its weights are deleted from the GPU server's volume; adding it again downloads them again.",
                              actions: [.destructive("Remove") { Task { await model.llm.remove(key) } }, .cancel()])
    }
}

struct LLMModelRow: View {
    let model: LLMModel
    let status: LLMStatus?
    var server: String?
    /// An action with no engine state of its own (Removing…), shown instead of the chip.
    var busy: String? = nil
    /// The last action that failed, with × to dismiss it.
    var failure: String? = nil
    var dismissFailure: () -> Void = {}

    /// A Claude model: on the subscription, no GPU, nothing to start.
    private var subscription: Bool { model.engine == "claude" }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "text.bubble").foregroundStyle(MG.secondaryLabel)
            VStack(alignment: .leading, spacing: 3) {
                Text(model.name).font(.mgCallout.weight(.medium)).lineLimit(1)
                Text([server, subscription ? "Subscription" : model.gpuLabel, "\(contextLabel(model.context)) context", model.engine == "llamacpp" ? "GGUF" : model.engine == "edge0" ? "Edge0 engine" : nil,
                      model.source == "civitai" ? "Civitai" : nil, model.vision == true ? "vision" : nil]
                        .compactMap { $0 }.joined(separator: " · "))
                    .font(.mgFootnote).foregroundStyle(MG.secondaryLabel).lineLimit(1)
                if let busy {
                    HStack(spacing: 5) {
                        MGStateDot(kind: .busy)
                        Text(busy).font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
                    }
                } else if !subscription {
                    EngineChip(status: status, model: model)
                }
                if let failure {
                    HStack(alignment: .top, spacing: 4) {
                        Text(failure).font(.mgFootnote).foregroundStyle(MG.destructive)
                            .fixedSize(horizontal: false, vertical: true)
                        Button(action: dismissFailure) { Image(systemName: "xmark").font(.system(size: 8, weight: .bold)) }
                            .buttonStyle(.plain).foregroundStyle(MG.tertiaryLabel)
                            .accessibilityLabel("Dismiss").mgHelp("Dismiss")
                    }
                    .mgTestAnchor("llm-action-error")
                }
            }
            Spacer(minLength: 0)
        }
        .padding(8)
    }
}

struct InstallRow: View {
    let id: String
    let state: LLMInstallState

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(state.name ?? id).font(.mgCallout.weight(.medium)).lineLimit(1)
                Spacer()
                Text(label).font(.mgFootnote).foregroundStyle(state.state == "failed" ? MG.destructive : MG.secondaryLabel)
            }
            if ["downloading", "starting", "unpacking"].contains(state.state) {
                MGProgress(value: state.total.map { t in Double(state.bytes ?? 0) / Double(max(t, 1)) }).frame(height: 4)
            }
            if let e = state.error {
                Text(e).font(.mgFootnote).foregroundStyle(MG.destructive).lineLimit(3)
            }
        }
        .padding(8)
    }

    var label: String {
        switch state.state {
        case "downloading":
            guard let t = state.total, t > 0 else { return "Downloading" }
            return String(format: "%.0f of %.0f GB", Double(state.bytes ?? 0) / 1e9, Double(t) / 1e9)
        case "starting": return "Starting"
        case "unpacking": return "Unpacking"
        case "failed": return "Failed"
        case "cancelled": return "Cancelled"
        default: return state.state.capitalized
        }
    }
}

/// A Mac copy in progress: converting on the server, downloading, installing.
struct MacCopyRow: View {
    let job: MacCopies.Job
    var serverName: String?
    let cancel: () -> Void
    let retry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(job.name).font(.mgCallout.weight(.medium)).lineLimit(1)
                Spacer()
                Text(label).font(.mgFootnote).foregroundStyle(failed ? MG.destructive : MG.secondaryLabel).lineLimit(1)
                if failed {
                    Button("Retry", action: retry).buttonStyle(.mg(.bordered))
                }
                if finished == false {
                    Button(action: cancel) { Image(systemName: "xmark").font(.system(size: 9, weight: .bold)) }
                        .buttonStyle(.plain).foregroundStyle(MG.tertiaryLabel)
                        .accessibilityLabel("Cancel").mgHelp("Cancel the Mac copy")
                }
            }
            switch job.phase {
            case .converting(let s): MGProgress(value: s.progress).frame(height: 4)
            case .downloading(let d, let t): MGProgress(value: Double(d) / Double(max(t, 1))).frame(height: 4)
            default: EmptyView()
            }
            if case .failed(let e) = job.phase {
                Text(e).font(.mgFootnote).foregroundStyle(MG.destructive).lineLimit(3)
                Button("Dismiss", action: cancel).buttonStyle(.plain).font(.mgFootnote).foregroundStyle(MG.tertiaryLabel)
            }
        }
        .padding(8)
        .mgTestAnchor("mac-copy-row")
    }

    private var failed: Bool { if case .failed = job.phase { return true } else { return false } }
    private var finished: Bool { if case .done = job.phase { return true } else { return false } }

    var label: String {
        switch job.phase {
        case .converting(let s):
            let server = serverName ?? "the server"
            let phase = s.phase ?? "Starting"
            return "Converting on \(server): \(phase)" + (s.progress.map { String(format: " %.0f%%", $0 * 100) } ?? "")
        case .downloading(let d, let t):
            return String(format: "Downloading %.1f of %.1f GB", Double(d) / 1e9, Double(t) / 1e9)
        case .installing: return "Installing"
        case .done: return "On This Mac"
        case .failed: return "Failed"
        }
    }
}

/// Add a model from a link: look it up on the server (size, context, which GPUs it fits), pick the GPUs and context,
/// install.
package struct LLMAddSheet: View {
    @Environment(ChatsModel.self) private var model
    @Environment(\.mgDismiss) private var dismiss
    let request: LLMAddRequest
    @State private var serverID = ""
    @State private var link = ""
    @State private var busy = false
    @State private var error: String?
    @State private var found: LLMInspection?
    @State private var option: GPUOption?
    @State private var context = 0
    @State private var name = ""
    @State private var modelID = ""
    @State private var quant: String?
    /// This Mac: the .gguf the user picked, and the vision projector that goes with it.
    @State private var pickedModel: URL?
    @State private var projector: URL?
    @State private var choosing: Chooser?
    enum Chooser: Identifiable { case model, projector; var id: Self { self } }
    package init(request: LLMAddRequest) { self.request = request }

    package var body: some View {
        let servers = model.llm.gpuServers
        VStack(alignment: .leading, spacing: 14) {
            Text("Add a Model from a Link").font(.mgHeadline)
            Text("A Hugging Face model (owner/name or its URL) in safetensors (full precision, FP8, AWQ, GPTQ) or GGUF, or a Civitai model with a GGUF file or a zipped model folder. It downloads to the GPU server; nothing comes to this Mac.")
                .font(.mgSubheadline).foregroundStyle(MG.secondaryLabel).fixedSize(horizontal: false, vertical: true)
            MGSection {
                if servers.count > 1 {
                    MGFormRow("Server") {
                        MGPicker(selection: $serverID, options: servers.map { ($0.id, $0.name) })
                    }
                }
                MGFormRow("Link") {
                    HStack {
                        TextField("Link", text: $link, prompt: Text(local ? "A Hugging Face GGUF link, or choose a .gguf file on this Mac"
                                                                    : "Qwen/Qwen3.8-Flash-Next-FP8 or a Civitai link"))
                            .frame(width: 300)
                            .onSubmit { Task { await lookUp() } }
                            .onChange(of: link) { _, _ in quant = nil }
                        Button("Look Up") { Task { await lookUp() } }
                            .disabled(link.trimmingCharacters(in: .whitespaces).isEmpty || busy)
                    }
                }
                if local { localFileRows }
            }
            if let f = found {
                details(f)
                MGSection {
                    if let opts = f.facts.ggufOptions, opts.count > 1 {
                        MGFormRow("Quantization") {
                            MGPicker(selection: Binding(get: { quant ?? f.facts.quant?["choice"]?.string ?? f.facts.quant?["type"]?.string ?? opts[0].quant },
                                                        set: { q in quant = q; Task { await lookUp() } }),
                                     options: opts.map { ($0.quant, String(format: "%@ · %.0f GB", $0.quant, Double($0.bytes) / 1e9)) })
                                .disabled(busy)
                        }
                    }
                    MGFormRow("GPUs") {
                        MGPicker(selection: Binding(get: { option ?? f.plan.recommended ?? f.plan.options[0] },
                                                    set: { option = $0; clampContext() }),
                                 options: f.plan.options.filter(\.fits).map { ($0, optionTitle($0, recommended: f.plan.recommended, options: f.plan.options)) })
                    }
                    MGFormRow("Context") {
                        MGPicker(selection: $context, options: contextChoices(f).map { ($0, "\(contextLabel($0)) tokens") })
                    }
                    MGFormRow("Name") { TextField("Name", text: $name).frame(width: 300) }
                    MGFormRow("ID") { TextField("ID", text: $modelID).frame(width: 300) }
                }
            }
            if let error {
                Label(error, systemImage: "xmark.octagon").font(.mgSubheadline).foregroundStyle(MG.destructive)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if busy { MGSpinner().controlSize(.small) }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Install") { Task { await install() } }
                    .buttonStyle(.mg(.prominent))
                    .keyboardShortcut(.defaultAction)
                    .disabled(found == nil || busy || found?.plan.recommended == nil)
            }
        }
        .padding(20)
        .frame(width: 560)
        .onAppear { serverID = request.serverID ?? servers.first?.id ?? "" }
        .fileImporter(isPresented: Binding(get: { choosing != nil }, set: { if !$0 { choosing = nil } }),
                      allowedContentTypes: [UTType(filenameExtension: "gguf") ?? .data]) { result in
            let which = choosing
            choosing = nil
            guard case .success(let url) = result else { return }
            if which == .model {
                pickedModel = url
                projector = GGUFLink.siblingProjector(of: url)
            } else {
                projector = url
            }
            relink()
        }
    }

    var local: Bool { LocalMacSource.isLocal(serverID) }

    @ViewBuilder var localFileRows: some View {
        MGFormRow("File") {
            HStack {
                Button("Choose GGUF File…") { choosing = .model }.disabled(busy)
                if let pickedModel { Text(pickedModel.lastPathComponent).font(.mgFootnote).foregroundStyle(MG.secondaryLabel).lineLimit(1) }
            }
        }
        if pickedModel != nil {
            MGFormRow("Vision projector") {
                HStack {
                    Text(projector?.lastPathComponent ?? "none").font(.mgFootnote).foregroundStyle(MG.secondaryLabel).lineLimit(1)
                    Button(projector == nil ? "Choose Projector…" : "Choose Another…") { choosing = .projector }.disabled(busy)
                    if projector != nil { Button("Remove") { projector = nil; relink() }.disabled(busy) }
                }
            }
        }
    }

    /// The link for the picked file and projector, looked up like a pasted one.
    func relink() {
        guard let pickedModel else { return }
        link = GGUFLink.make(model: pickedModel, mmproj: projector)
        Task { await lookUp() }
    }

    @ViewBuilder
    func details(_ f: LLMInspection) -> some View {
        let gb = Double(f.facts.weightBytes) / 1e9
        let quant = f.facts.engine == "llamacpp" ? "GGUF \(f.facts.quant?["type"]?.string ?? "")"
            : f.facts.engine == "edge0" ? "Edge0 \(f.facts.quant?["type"]?.string ?? "")"
            : f.facts.quant?["method"]?.string.map { $0.uppercased() } ?? "full precision"
        VStack(alignment: .leading, spacing: 4) {
            Text(f.facts.repo).font(.mgCallout.weight(.semibold))
            Text("\(f.facts.modelType) · \(String(format: "%.0f GB", gb)) · \(quant) · \(contextLabel(f.facts.nativeContext)) context"
                 + (f.facts.vision ? " · vision" : "") + ((f.facts.experts ?? 0) > 0 ? " · MoE" : ""))
                .font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
            Text("Tool calls: \(f.profile.toolParser ?? "none") · thinking: \(f.profile.reasoningParser ?? "none")")
                .font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
            ForEach(f.facts.notes ?? [], id: \.self) { n in
                Text(n).font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
            }
            if f.plan.recommended == nil {
                Text(local ? (f.plan.options.first?.note ?? "It doesn't fit on this Mac.")
                     : "It doesn't fit on 8 GPUs of any kind. Try a quantized version (FP8, AWQ).")
                    .font(.mgFootnote).foregroundStyle(MG.destructive)
            }
        }
    }

    /// "H100 · $3.95/h · up to 128k (recommended)": "cheapest" only when the server's pick is the cheapest that fits
    /// (it may prefer another, as for Edge0 models: all experts in VRAM).
    func optionTitle(_ o: GPUOption, recommended: GPUOption?, options: [GPUOption]) -> String {
        var tag = ""
        if o == recommended {
            let cheapest = options.filter(\.fits).map(\.usdPerHour).min() ?? o.usdPerHour
            tag = o.usdPerHour <= cheapest ? " (cheapest)" : " (recommended)"
        }
        let price = o.usdPerHour > 0 ? String(format: " · $%.2f/h", o.usdPerHour) : ""  // local models are free
        return String(format: "%@%@ · up to %dk", o.label, price, o.maxContext / 1024)
            + tag + ((o.note ?? "").isEmpty ? "" : " · \(o.note!)")
    }

    func contextChoices(_ f: LLMInspection) -> [Int] {
        let top = min((option ?? f.plan.recommended)?.maxContext ?? f.plan.context, f.facts.nativeContext)
        var out = [8192, 16384, 32768, 65536, 131072, 262144, 524288, 1_048_576].filter { $0 < top }
        out.append(top)
        return out
    }

    func clampContext() {
        guard let f = found else { return }
        let choices = contextChoices(f)
        if !choices.contains(context) { context = choices.last { $0 <= max(context, choices[0]) } ?? choices[0] }
    }

    func lookUp() async {
        guard !busy else { return }  // Return in the field and the quant picker also start one
        guard let client = model.llm.client(serverID) else { error = "Choose a GPU server"; return }
        busy = true
        error = nil
        defer { busy = false }
        do {
            let f = try await client.inspect(url: link.trimmingCharacters(in: .whitespaces), hfToken: LinkLogins.hf,
                                             civitaiToken: LinkLogins.civitai, quant: quant)
            found = f
            option = f.plan.recommended
            context = min(f.plan.context, f.plan.recommended?.maxContext ?? f.plan.context)
            name = f.name
            modelID = f.suggestedId
            clampContext()
        } catch {
            found = nil
            self.error = error.localizedDescription
        }
    }

    func install() async {
        guard !busy, let client = model.llm.client(serverID), let o = option ?? found?.plan.recommended else { return }
        busy = true
        error = nil
        defer { busy = false }
        do {
            _ = try await client.install(LLMInstallRequest(
                url: link.trimmingCharacters(in: .whitespaces), id: modelID.isEmpty ? nil : modelID,
                name: name.isEmpty ? nil : name, gpu: o.gpu, count: o.count, context: context,
                // The choice as named in the picker ("Q4_K_M MTP"): the bare type would pick that type's plain file.
                quant: found?.facts.engine == "llamacpp"
                    ? (found?.facts.quant?["choice"]?.string ?? found?.facts.quant?["type"]?.string) : nil,
                hfToken: LinkLogins.hf, civitaiToken: LinkLogins.civitai))
            await model.llm.refresh(serverID)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// An installed model's GPUs and context: the options it fits, from the facts the server kept. Takes effect the next
/// time it starts (a running one can restart now).
package struct LLMSettingsSheet: View {
    @Environment(ChatsModel.self) private var model
    @Environment(\.mgDismiss) private var dismiss
    let request: LLMSettingsRequest
    var preview: LLMPlan? { request.preview }
    @State private var plan: LLMPlan?
    @State private var option: GPUOption?
    @State private var context = 0
    /// How the engine reads the weights: "auto", "runai" or "processed" (fast start).
    @State private var loadFormat = "auto"
    @State private var snapshot = false
    /// Faster replies with the model's MTP layers (shown only for models that have them).
    @State private var mtp = true
    @State private var error: String?
    @State private var busy = false
    /// A re-plan for a new context is on its way (and the task that fetches it, to cancel on the next change).
    @State private var replanning = false
    @State private var replanTask: Task<Void, Never>?
    /// The context the model had saved when the sheet opened: always a choice, even if it isn't a standard step.
    @State private var savedContext = 0
    /// GPU presets to try, in order, when the chosen GPU doesn't come within 2 min (kept by the app, not the server).
    @State private var fallbackList: [GPUPreset] = []
    package init(request: LLMSettingsRequest) { self.request = request }

    /// Fast start needs one GPU: on several it shows (and saves) Standard.
    var fastStartAllowed: Bool { (option?.count ?? model.llm.model(request.key)?.count ?? 1) == 1 }
    var loadFormatShown: String { loadFormat == "processed" && !fastStartAllowed ? "auto" : loadFormat }

    var loadFormatHelp: String {
        switch loadFormatShown {
        case "processed":
            return "Fast start: the first start loads the model as usual, then saves a copy of its weights in the GPU's own layout "
                + "(about as big as the model, on the server's volume) and takes about 2 minutes longer. Later starts load that "
                + "copy: Qwen3.8-Flash-Next went from 111 s to 60 s of loading. A new copy is made by itself after a change of GPU "
                + "or engine; switching back to Standard deletes it. One GPU only."
        case "runai":
            return "Reads the weights with Run:ai's streamer (many reads at once). Made for object storage: on Modal's volume it "
                + "was slower than the default, so try it only on other servers."
        default:
            return fastStartAllowed ? "vLLM's own loader. Fast start loads big mixture-of-experts models about twice as fast."
                : "vLLM's own loader. (Fast start works on one GPU.)"
        }
    }

    /// Snapshots need vLLM on one GPU (Modal's GPU snapshots don't handle several).
    var snapshotAllowed: Bool {
        model.llm.model(request.key)?.isVLLM != false && (option?.count ?? 1) == 1
    }

    package var body: some View {
        let m = model.llm.model(request.key)
        let st = model.llm.status(request.key)
        let running = st?.isActive == true
        let gguf = m?.isVLLM == false  // GGUF or Edge0: the weights are read by their own engine
        VStack(alignment: .leading, spacing: 14) {
            Text("\(m?.name ?? request.key.modelID): GPUs, Context and Start-up").font(.mgHeadline)
            if let plan {
                MGSection {
                    MGFormRow("Context") {
                        MGPicker(selection: Binding(get: { context }, set: { setContext($0) }),
                                 options: choices.map { ($0, "\(contextLabel($0)) tokens") })
                    }
                    MGFormRow("GPUs") {
                        HStack(spacing: 8) {
                            MGPicker(selection: Binding(get: { option ?? plan.options[0] }, set: { option = $0 }),
                                     options: gpuChoices(plan).map { ($0, gpuTitle($0)) })
                            if replanning { MGSpinner().controlSize(.small) }
                        }
                    }
                }
                if !LocalMacSource.isLocal(request.key.serverID) { fallbackSection(plan) }
                if hiddenSmaller(plan) {
                    Text("Smaller GPUs can't hold \(contextLabel(context)) of context.")
                        .font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
                }
                if let note = option?.note, !note.isEmpty, option?.maxContext ?? 0 >= context {
                    Text(note.prefix(1).uppercased() + note.dropFirst() + ".").font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
                }
                if let agents = agentsLine {
                    Text(agents).font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
                }
                MGSection("Start-up") {
                    MGFormRow("Weight loading") {
                        MGPicker(selection: Binding(get: { gguf ? "auto" : loadFormatShown }, set: { loadFormat = $0 }),
                                 options: [("auto", "Standard"), ("processed", "Fast start"), ("runai", "Run:ai streamer")])
                            .disabled(gguf)
                    }
                    .mgHelp(m?.engine == "edge0" ? "Edge0 models are read by Edge0's own engine."
                            : gguf ? "GGUF files are read by llama.cpp." : loadFormatHelp)
                    MGFormRow("GPU snapshot (experimental)") {
                        Toggle("", isOn: Binding(get: { snapshot && snapshotAllowed }, set: { snapshot = $0 }))
                            .labelsHidden().disabled(!snapshotAllowed)
                    }
                    .mgHelp(snapshotAllowed
                            ? "The first start saves the warmed-up engine as a GPU memory snapshot; later starts restore it instead of loading and compiling. Experimental: turn it off if the model fails to start."
                            : "Only for vLLM models on one GPU: GPU snapshots don't work across several GPUs.")
                }
                if m?.hasMTP == true {
                    MGSection("Replies") {
                        MGFormRow("Faster replies (MTP)") {
                            Toggle("", isOn: $mtp).labelsHidden()
                        }
                        .mgHelp(m?.engine == "llamacpp"
                                ? "The model's own multi-token-prediction layer guesses the next 2 tokens and llama.cpp checks "
                                  + "them in one step: the same replies, faster when most guesses are right (temperature 1 or "
                                  + "less helps)."
                                : "The model's own multi-token-prediction layer guesses the next 2 tokens and the model checks "
                                + "them in one step: the same replies, faster. Qwen3.8-Flash-Next on a B200 went from 191 to "
                                + "298 tokens/s. Each start takes about 40 s longer, and the KV cache is about a quarter smaller.")
                    }
                }
                if let cs = st?.coldStart {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Starts take about \(ColdStartRecord.duration(cs.typicalSeconds))"
                             + (cs.count > 1 ? " (typical of the last \(min(cs.count, 5)))" : "") + ".")
                        Text("Last start: \(ColdStartRecord.duration(cs.last.seconds))\(cs.last.how == "snapshot" ? " from a snapshot" : ""). \(cs.last.breakdown)")
                            .foregroundStyle(MG.secondaryLabel)
                    }
                    .font(.mgSubheadline)
                    .fixedSize(horizontal: false, vertical: true)
                }
                if running {
                    Text("The model is running: the change applies after it restarts.")
                        .font(.mgSubheadline).foregroundStyle(MG.secondaryLabel)
                }
            } else if error == nil {
                MGSpinner().controlSize(.small)
            }
            if let error {
                Label(error, systemImage: "xmark.octagon").font(.mgSubheadline).foregroundStyle(MG.destructive)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if busy { MGSpinner().controlSize(.small) }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                if running {
                    Button("Save and Restart") { Task { await save(restart: true) } }.disabled(plan == nil || busy)
                }
                Button("Save") { Task { await save(restart: false) } }
                    .buttonStyle(.mg(.prominent)).keyboardShortcut(.defaultAction).disabled(plan == nil || busy)
            }
        }
        .padding(20)
        .frame(width: 520)
        .task(id: request.id) { await load() }
    }

    static let contextSteps = [8192, 16384, 32768, 65536, 131072, 262144, 524288, 1_048_576]

    /// The model's window: what the server says, else the model's own, else the biggest context any option holds (all
    /// capped at the server's 1M limit).
    var nativeWindow: Int {
        let native = plan?.nativeContext ?? model.llm.model(request.key)?.nativeContext
            ?? plan?.options.map(\.maxContext).max() ?? 0
        return min(native, 1_048_576)
    }

    /// "If the GPU doesn't come within 2 min": other presets to try in order, for that start only.
    @ViewBuilder func fallbackSection(_ plan: LLMPlan) -> some View {
        let current = option.map(GPUPreset.init)
        let addable = gpuChoices(plan).filter { $0.maxContext >= context && GPUPreset($0) != current && !fallbackList.contains(GPUPreset($0)) }
        MGSection("If the GPU doesn't come within \(LLMCatalog.gpuWaitText)") {
            VStack(alignment: .leading, spacing: 6) {
                if fallbackList.isEmpty {
                    Text("Keep waiting for \(current?.label ?? "it").").font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
                }
                ForEach(Array(fallbackList.enumerated()), id: \.element) { i, p in
                    HStack(spacing: 6) {
                        Text("\(i + 1). Try \(p.label)").font(.mgCallout)
                        if let o = plan.options.first(where: { GPUPreset($0) == p }) {
                            if o.usdPerHour > 0 {
                                Text(String(format: "$%.2f/h", o.usdPerHour)).font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
                            }
                            if o.maxContext < context {
                                Text("too small for \(contextLabel(context))").font(.mgFootnote).foregroundStyle(MG.warning)
                            }
                        }
                        if p.count > 1, loadFormatShown == "processed" || snapshot {
                            Text("no fast start or snapshot there").font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
                        }
                        Spacer()
                        Button { fallbackList.swapAt(i, i - 1) } label: { Image(systemName: "arrow.up") }
                            .buttonStyle(.mg(.icon)).controlSize(.small).disabled(i == 0)
                            .mgHelp("Try it earlier")
                        Button { fallbackList.remove(at: i) } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.mg(.icon)).controlSize(.small)
                            .mgHelp("Don't try this GPU")
                    }
                }
                MGMenuButton(kind: .bordered) {
                    for o in addable {
                        MGMenuItem.button(gpuTitle(o)) { fallbackList.append(GPUPreset(o)) }
                    }
                    if addable.isEmpty { MGMenuItem.header("No other GPU fits this model and context") }
                } label: {
                    Label("Add a GPU to Try", systemImage: "plus").font(.mgFootnote)
                }
                .fixedSize()
                .mgHelp("When a start has waited \(LLMCatalog.gpuWaitText) for its GPU, it's cancelled (nothing was billed) and the next GPU here is tried. The model goes back to its own GPU for the start after.")
            }
        }
    }

    /// Every context up to the window (not tied to a GPU: the GPU follows the context), plus the saved one.
    var choices: [Int] {
        let native = nativeWindow
        var out = Self.contextSteps.filter { $0 <= native }
        if native > 0, !out.contains(native) { out.append(native) }
        if savedContext > 0, !out.contains(savedContext) { out.append(savedContext) }
        return out.sorted()
    }

    /// The GPU options that fit the model and hold the context (the selected one too, if it doesn't, so the picker isn't blank).
    func gpuChoices(_ plan: LLMPlan) -> [GPUOption] {
        plan.options.filter { $0.fits && ($0.maxContext >= context || $0 == option) }
    }

    func gpuTitle(_ o: GPUOption) -> String {
        guard o.maxContext >= context else { return "\(o.label) · too small for \(contextLabel(context))" }
        // A menu item is one short line: a note's verdict ("slower" of "experts stream from host memory: slower"),
        // the whole note under the picker.
        let note = (o.note ?? "").split(separator: ":").last.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        return (o.usdPerHour > 0 ? String(format: "%@ · $%.2f/h", o.label, o.usdPerHour) : o.label) + (note.isEmpty ? "" : " · \(note)")
    }

    /// Options that fit the model but can't hold the context (left out of the picker, which can't disable items).
    func hiddenSmaller(_ plan: LLMPlan) -> Bool {
        plan.options.contains { $0.fits && $0.maxContext < context && $0 != option }
    }

    var agentsLine: String? {
        guard let kv = option?.kvTokens else { return nil }
        let k = max(1, kv / max(context, 24_000))
        return k == 1 ? "≈ 1 agent at once at this context" : "≈ \(k) agents at once at this context"
    }

    /// A new context: ask the server for the cheapest GPUs that fit it and select its recommendation. A change while a
    /// fetch is in flight cancels that fetch.
    func setContext(_ value: Int) {
        context = value
        replanTask?.cancel()
        if let preview {  // snapshots: no server, pick the cheapest fitting option here
            option = preview.options.filter { $0.fits && $0.maxContext >= value }.min { $0.usdPerHour < $1.usdPerHour } ?? option
            return
        }
        guard let client = model.llm.client(request.key.serverID) else { return }
        replanning = true
        replanTask = Task {
            do {
                let p = try await client.plan(request.key.modelID, context: value)
                guard !Task.isCancelled else { return }
                plan = p
                if let r = p.recommended { option = r }
                replanning = false
            } catch {
                guard !Task.isCancelled else { return }
                replanning = false
                self.error = error.localizedDescription
            }
        }
    }

    func load() async {
        let client = model.llm.client(request.key.serverID)
        guard client != nil || preview != nil else { return }
        do {
            let p: LLMPlan
            if let preview { p = preview } else { p = try await client!.plan(request.key.modelID) }
            plan = p
            option = p.options.first { $0.gpu == p.current.gpu && $0.count == p.current.count && $0.fits } ?? p.recommended
            context = p.current.context
            savedContext = p.current.context
            loadFormat = model.llm.model(request.key)?.loadFormat ?? "auto"
            snapshot = model.llm.model(request.key)?.snapshot == true
            mtp = model.llm.model(request.key)?.mtp != false
            fallbackList = model.llm.fallbacks(request.key)
        } catch {
            self.error = error.localizedDescription
        }
    }

    func save(restart: Bool) async {
        guard let client = model.llm.client(request.key.serverID), let o = option else { return }
        busy = true
        defer { busy = false }
        do {
            var changes: [String: JSONValue] = ["gpu": .string(o.gpu), "count": .number(Double(o.count)),
                                                 "context": .number(Double(context)), "snapshot": .bool(snapshot && snapshotAllowed)]
            if model.llm.model(request.key)?.isVLLM != false { changes["loadFormat"] = .string(loadFormatShown) }
            if model.llm.model(request.key)?.hasMTP == true { changes["mtp"] = .bool(mtp) }
            _ = try await client.update(request.key.modelID, changes)
            model.llm.setFallbacks(fallbackList.filter { $0 != GPUPreset(o) }, for: request.key)
            if restart { await model.llm.stop(request.key) }
            await model.llm.refresh(request.key.serverID)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// "128k", "1M", "1.5M": a context size in tokens, as the pickers show it.
func contextLabel(_ tokens: Int) -> String {
    if tokens >= 1_048_576 {
        let m = Double(tokens) / 1_048_576
        return m == m.rounded() ? "\(Int(m))M" : String(format: "%.1fM", m)
    }
    return "\(tokens / 1024)k"
}
