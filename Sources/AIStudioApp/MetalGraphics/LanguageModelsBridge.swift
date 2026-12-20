import AIStudioLibrary
import AppKit
import ChatKit
import Foundation
import LLMClient
import MetalGraphicsLib
import MGChat
import MGSurfaces
import NodesRemote
import Observation
import UniformTypeIdentifiers

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// Keeps the Servers panel's Language Models tab and its two sheets (`LanguageModelsModel`, the rows' items) in step
/// with the chats' `LLMCatalog`, on main, and does what they ask (the pattern `SessionsBridge` follows;
/// docs/metalgraphics-migration-plan.md, phase 5.3). The sheets' work (Look Up, Install, the plan, Save) runs here,
/// as it ran in their SwiftUI views; the views hold only the model.
@MainActor
package final class LanguageModelsBridge {
    /// The bridge of the window's model, made when the window hands its model over.
    package static var current: LanguageModelsBridge?

    package static let addSheet = "llm-add"
    package static let settingsSheet = "llm-settings"

    private weak var app: AppModel?
    private let store: LanguageModelsStore
    private var lm: LanguageModelsModel { self.store.model }
    private var window: MainWindowModel { MainWindowStore.shared.model }
    private var mirrorPending = false
    private var mirroring = false
    private var watcher: ModelWatcher?
    private var cells: [String: LLMRowItem] = [:]
    /// A row's model (or Mac copy), by the row's id.
    private var keys: [String: LLMKey] = [:]
    private var anchorNames: Set<String> = []

    // Add a Model
    private var addServerID = ""
    private var found: LLMInspection?
    private var addOption: GPUOption?
    private var addContext = 0
    private var quant: String?
    private var pickedModel: URL?
    private var projector: URL?
    private var lastLink = ""
    private var addBusy = false
    private var addError = ""

    // The settings sheet
    private var settingsKey: LLMKey?
    private var plan: LLMPlan?
    private var option: GPUOption?
    private var context = 0
    /// How the engine reads the weights: "auto", "runai" or "processed" (fast start).
    private var loadFormat = "auto"
    private var snapshotWanted = false
    /// The context the model had saved when the sheet opened: always a choice, even if it isn't a standard step.
    private var savedContext = 0
    /// GPU presets to try, in order, when the chosen GPU doesn't come within 2 min (kept by the app, not the server).
    private var fallbackList: [GPUPreset] = []
    private var setBusy = false
    private var setError = ""
    private var replanning = false
    private var replanTask: Task<Void, Never>?
    private var loadTask: Task<Void, Never>?
    /// What the menus offer, in their order: an item's index is its option.
    private var gpuMenu: [GPUOption] = []
    private var fallbackMenu: [GPUOption] = []
    private var addGPUMenu: [GPUOption] = []

    package init(model: AppModel, store: LanguageModelsStore = .shared) {
        self.app = model
        self.store = store
        store.setActions(perform: { [weak self] action in _ = self?.perform(action) })
        let watcher = ModelWatcher { [weak self] in self?.treeChanged() }
        store.model.__observers(named: "*").add(watcher, token: 0)
        self.watcher = watcher
        self.mirror()
    }

    private var chats: ChatsModel? { self.app?.chatsModel }
    private var llm: LLMCatalog? { self.app?.chatsModel.llm }

    /// The tab came on screen: every server is asked for its models, and the status timer runs.
    package func appeared() {
        guard let llm else { return }
        Task {
            await llm.refreshAll()
            llm.start()
        }
    }

    // MARK: Into the model

    package func mirror() {
        guard let chats else { return }
        let llm = chats.llm
        withObservationTracking {
            _ = llm.listings
            _ = llm.errors
            _ = llm.statuses
            _ = llm.pending
            _ = llm.actionErrors
            _ = llm.gpuFallbacks
            _ = llm.servers
            _ = llm.macCopies.jobs
            _ = llm.macCopies.lastError
            _ = chats.llmAddRequest
            _ = chats.llmSettingsRequest
        } onChange: { [weak self] in
            Task { @MainActor in self?.scheduleMirror() }
        }
        // The chat header's Add a Model from a Link…, and anything else that asks for a sheet through the model.
        if let r = chats.llmAddRequest {
            chats.llmAddRequest = nil
            _ = self.openAdd(serverID: r.serverID)
        }
        if let r = chats.llmSettingsRequest {
            chats.llmSettingsRequest = nil
            _ = self.openSettings(r.key)
        }
        if let e = llm.macCopies.lastError {
            llm.macCopies.lastError = nil
            chats.host.alerts.alert("Make Mac Copy", message: e, actions: [])
        }
        self.write {
            self.rebuildRows()
            self.renderAdd()
            self.renderSettings()
        }
    }

    /// A model starting reports its phase many times a minute, and a download its bytes: one mirror per main-queue
    /// turn.
    private func scheduleMirror() {
        guard !self.mirrorPending else { return }
        self.mirrorPending = true
        DispatchQueue.main.async {
            self.mirrorPending = false
            self.mirror()
        }
    }

    private func write(_ body: () -> Void) {
        self.mirroring = true
        body()
        self.mirroring = false
    }

    private func cell(_ id: String, _ kind: String) -> LLMRowItem {
        let item = self.cells[id] ?? LLMRowItem(id: id)
        self.cells[id] = item
        put(item, \.kind, kind)
        return item
    }

    /// The rows: per server its error, its installs in progress and its models; This Mac's Mac copies after its own.
    private func rebuildRows() {
        guard let llm else { return }
        var rows: [LLMRowItem] = []
        var keys: [String: LLMKey] = [:]
        let servers = llm.servers
        for s in servers {
            if let error = llm.errors[s.id] {
                let row = self.cell("error:\(s.id)", "error")
                put(row, \.title, "\(s.name): \(error)")
                rows.append(row)
            }
            for (id, state) in (llm.listings[s.id]?.installs ?? [:]).sorted(by: { $0.key < $1.key }) {
                let row = self.cell("install:\(s.id)|\(id)", "install")
                put(row, \.title, state.name ?? id)
                put(row, \.detail, Self.installLabel(state))
                put(row, \.failed, state.state == "failed")
                let moving = ["downloading", "starting", "unpacking"].contains(state.state)
                put(row, \.progress, moving ? state.total.map { Float(Double(state.bytes ?? 0) / Double(max($0, 1))) } ?? -1 : -1)
                put(row, \.error, state.error ?? "")
                rows.append(row)
            }
            for m in llm.listings[s.id]?.models ?? [] {
                let key = LLMKey(serverID: s.id, modelID: m.id)
                let id = "model:\(s.id)|\(m.id)"
                keys[id] = key
                let row = self.cell(id, "model")
                self.fill(row, m, key, server: servers.count > 1 ? s.name : nil, llm)
                rows.append(row)
            }
            if LocalMacSource.isLocal(s.id) {
                // The Mac copies in progress: visible whenever the command that starts them is.
                for job in llm.macCopies.sortedJobs {
                    let id = "macCopy:\(job.id.serverID)|\(job.id.modelID)"
                    keys[id] = job.id
                    let row = self.cell(id, "macCopy")
                    put(row, \.title, job.name)
                    put(row, \.detail, Self.copyLabel(job, server: llm.servers.first { $0.id == job.id.serverID }?.name))
                    var failed = false, error = ""
                    var progress: Float = -1
                    switch job.phase {
                    case .converting(let s): progress = s.progress.map { Float($0) } ?? -1
                    case .downloading(let d, let t): progress = Float(Double(d) / Double(max(t, 1)))
                    case .failed(let e): (failed, error) = (true, e)
                    default: break
                    }
                    put(row, \.failed, failed)
                    put(row, \.error, error)
                    put(row, \.progress, progress)
                    put(row, \.finished, job.phase == .done)
                    rows.append(row)
                }
            }
        }
        put(self.lm, \.canAdd, !llm.gpuServers.isEmpty)
        put(self.lm, \.hint, !servers.isEmpty && llm.models.isEmpty && llm.listings.values.allSatisfy { $0.installs.isEmpty })
        let ids = Set(rows.map(\.id))
        self.cells = self.cells.filter { ids.contains($0.key) }
        self.keys = keys
        self.store.setRows(rows)
        self.updateAnchors(rows)
    }

    private func fill(_ row: LLMRowItem, _ m: LLMModel, _ key: LLMKey, server: String?, _ llm: LLMCatalog) {
        let subscription = m.engine == "claude"
        let facts: [String?] = [
            server, subscription ? "Subscription" : m.gpuLabel, "\(contextLabel(m.context)) context",
            m.engine == "llamacpp" ? "GGUF" : m.engine == "edge0" ? "Edge0 engine" : nil,
            m.source == "civitai" ? "Civitai" : nil, m.vision == true ? "vision" : nil,
        ]
        put(row, \.title, m.name)
        put(row, \.detail, facts.compactMap { $0 }.joined(separator: " · "))
        put(row, \.subscription, subscription)
        put(row, \.busy, llm.pending[key] == .removing ? "Removing…" : "")
        let status = llm.status(key)
        let text = EngineText(status: status, model: m)
        put(row, \.chipState, text.state)
        put(row, \.chipLabel, text.label(text.state))
        put(row, \.chipHelp, text.helpText)
        put(row, \.chipProgress, text.state == "loading" ? status?.progress.map { Float($0) } ?? -1 : -1)
        put(row, \.failure, llm.actionErrors[key] ?? "")
        put(row, \.help, "Chat with \(m.name)")
        // A Claude model's menu is New Chat alone: nothing to start, configure or remove.
        let (title, enabled, _) = key.isClaude ? ("", false, Power.none) : self.power(key, llm)
        put(row, \.powerTitle, title)
        put(row, \.powerEnabled, enabled)
        put(row, \.settingsTitle, LocalMacSource.isLocal(key.serverID) ? "Context…" : "GPUs and Context…")
        put(row, \.idle, llm.pending[key] == nil)
        put(row, \.macCopyShown, !key.isClaude && !LocalMacSource.isLocal(key.serverID) && LocalServer.shared.available)
        put(row, \.macCopyEnabled, !llm.macCopies.hasJob(key))
    }

    private enum Power { case start, stop, none }

    /// The menu's power item: what runs (greyed out), Cancel the Start, Shut Down GPU, or Start.
    private func power(_ key: LLMKey, _ llm: LLMCatalog) -> (String, Bool, Power) {
        let status = llm.status(key)
        if let busy = llm.busyLabel(key), llm.pending[key] != .starting { return (busy, false, .none) }
        if status?.isStopping == true { return ("Shutting Down…", false, .none) }
        if status?.isStarting == true { return ("Cancel the Start", true, .stop) }
        if status?.isActive == true { return ("Shut Down GPU", true, .stop) }
        return ("Start", true, .start)
    }

    static func installLabel(_ state: LLMInstallState) -> String {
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

    static func copyLabel(_ job: MacCopies.Job, server: String?) -> String {
        switch job.phase {
        case .converting(let s):
            let phase = s.phase ?? "Starting"
            return "Converting on \(server ?? "the server"): \(phase)" + (s.progress.map { String(format: " %.0f%%", $0 * 100) } ?? "")
        case .downloading(let d, let t):
            return String(format: "Downloading %.1f of %.1f GB", Double(d) / 1e9, Double(t) / 1e9)
        case .installing: return "Installing"
        case .done: return "On This Mac"
        case .failed: return "Failed"
        }
    }

    // MARK: The Studio agent's anchors

    /// `servers-tabs` (the tab switch, while a GPU server is saved), `llm-action-error` (the first model's failed
    /// action) and `mac-copy-row` (the first Mac copy), as the SwiftUI panel's were: read when asked, from the tree's
    /// frames, while the Servers panel is open.
    private func updateAnchors(_ rows: [LLMRowItem]) {
        var names: Set<String> = ["servers-tabs"]
        self.anchor("servers-tabs", onTab: false) {
            let servers = ServersStore.shared.model
            return servers.hasGPUServers ? servers.tabsFrame : nil
        }
        if let row = rows.first(where: { $0.kind == "model" && !$0.failure.isEmpty }) {
            names.insert("llm-action-error")
            self.anchor("llm-action-error", onTab: true) { [weak row] in row?.failureFrame }
        }
        if let row = rows.first(where: { $0.kind == "macCopy" }) {
            names.insert("mac-copy-row")
            self.anchor("mac-copy-row", onTab: true) { [weak row] in row?.frame }
        }
        for gone in self.anchorNames.subtracting(names) { EditorAnchors.remove(gone) }
        self.anchorNames = names
    }

    private func anchor(_ name: String, onTab: Bool, _ frame: @escaping @MainActor () -> SIMD4<Float>?) {
        EditorAnchors.set(name, frame: {
            MainActor.assumeIsolated {
                let d = AppDefaults.shared
                guard d.string(forKey: "sidebarPanel") == SidebarPanel.servers.rawValue, d.object(forKey: "sidebarOpen") as? Bool != false,
                      !onTab || ServersStore.shared.model.tab == ServersTab.languageModels.rawValue,
                      let f = frame(), f.z > 0, f.w > 0,
                      let view = EditorBridge.canvasView, let window = view.window else { return nil }
                let y = view.isFlipped ? CGFloat(f.y) : view.bounds.height - CGFloat(f.y + f.w)
                return window.convertToScreen(view.convert(CGRect(x: CGFloat(f.x), y: y, width: CGFloat(f.z), height: CGFloat(f.w)), to: nil))
            }
        }, window: { MainActor.assumeIsolated { EditorBridge.canvasView?.window } })
    }

    // MARK: The sheets on the window

    /// Which of the two sheets is up, if one is.
    package var shownSheet: String? {
        let w = self.window
        guard w.appSheetShown, w.appSheet == Self.addSheet || w.appSheet == Self.settingsSheet else { return nil }
        return w.appSheet
    }

    private func present(_ id: String) {
        let w = self.window
        if w.appSheetShown && w.appSheet != id {
            // The other sheet (or another module's) is up: it closes first, then this one comes.
            w.appSheetShown = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                guard let self else { return }
                self.window.appSheet = id
                self.window.appSheetShown = true
            }
            return
        }
        w.appSheet = id
        w.appSheetShown = true
    }

    /// Cancel: the sheet closes; a re-plan on its way is dropped.
    package func close() {
        if self.shownSheet != nil { self.window.appSheetShown = false }
        self.replanTask?.cancel()
        self.loadTask?.cancel()
        self.settingsKey = nil
    }

    /// The tree wrote: the link typed (a new link drops the quantization picked), the name or id, a switch.
    private func treeChanged() {
        guard !self.mirroring else { return }
        if self.lm.addLink != self.lastLink {
            self.lastLink = self.lm.addLink
            self.quant = nil
        }
        if self.snapshotAllowed { self.snapshotWanted = self.lm.setSnapshot }
        self.write {
            self.renderAdd()
            self.renderSettings()
        }
    }

    // MARK: Add a Model from a Link

    /// The sheet, on a server (the first GPU server, else This Mac's). False with no server to add to.
    @discardableResult package func openAdd(serverID: String?) -> Bool {
        guard let llm else { return false }
        let servers = llm.gpuServers
        guard let first = servers.first else { return false }
        self.addServerID = serverID.flatMap { id in servers.contains { $0.id == id } ? id : nil } ?? first.id
        self.found = nil
        self.addOption = nil
        self.addContext = 0
        self.quant = nil
        self.pickedModel = nil
        self.projector = nil
        self.addBusy = false
        self.addError = ""
        self.lastLink = ""
        self.write {
            self.lm.addLink = ""
            self.lm.addName = ""
            self.lm.addID = ""
            self.renderAdd()
        }
        self.present(Self.addSheet)
        return true
    }

    private var addLocal: Bool { LocalMacSource.isLocal(self.addServerID) }

    private func renderAdd() {
        guard let llm else { return }
        let servers = llm.gpuServers
        put(self.lm, \.addServers, servers.map { LLMChoice(id: $0.id, title: $0.name, checked: $0.id == self.addServerID) })
        put(self.lm, \.addServerTitle, servers.first { $0.id == self.addServerID }?.name ?? "Choose a Server")
        put(self.lm, \.addLocal, self.addLocal)
        put(self.lm, \.addFile, self.pickedModel?.lastPathComponent ?? "")
        put(self.lm, \.addProjector, self.projector?.lastPathComponent ?? "")
        put(self.lm, \.addBusy, self.addBusy)
        put(self.lm, \.addError, self.addError)
        put(self.lm, \.addCanInstall, self.found != nil && !self.addBusy && self.found?.plan.recommended != nil)
        guard let f = self.found else {
            put(self.lm, \.addFound, false)
            put(self.lm, \.addQuants, [])
            put(self.lm, \.addGPUs, [])
            put(self.lm, \.addContexts, [])
            self.addGPUMenu = []
            return
        }
        let gb = Double(f.facts.weightBytes) / 1e9
        let kind = f.facts.engine == "llamacpp" ? "GGUF \(f.facts.quant?["type"]?.string ?? "")"
            : f.facts.engine == "edge0" ? "Edge0 \(f.facts.quant?["type"]?.string ?? "")"
            : f.facts.quant?["method"]?.string.map { $0.uppercased() } ?? "full precision"
        put(self.lm, \.addFound, true)
        put(self.lm, \.addRepo, f.facts.repo)
        put(self.lm, \.addFacts, "\(f.facts.modelType) · \(String(format: "%.0f GB", gb)) · \(kind) · \(contextLabel(f.facts.nativeContext)) context"
            + (f.facts.vision ? " · vision" : "") + ((f.facts.experts ?? 0) > 0 ? " · MoE" : ""))
        put(self.lm, \.addParsers, "Tool calls: \(f.profile.toolParser ?? "none") · thinking: \(f.profile.reasoningParser ?? "none")")
        put(self.lm, \.addNotes, (f.facts.notes ?? []).joined(separator: "\n"))
        put(self.lm, \.addNoFit, f.plan.recommended != nil ? ""
            : self.addLocal ? (f.plan.options.first?.note ?? "It doesn't fit on this Mac.")
            : "It doesn't fit on 8 GPUs of any kind. Try a quantized version (FP8, AWQ).")
        let opts = f.facts.ggufOptions ?? []
        let currentQuant = self.quant ?? f.facts.quant?["choice"]?.string ?? f.facts.quant?["type"]?.string ?? opts.first?.quant
        let quants = opts.map { LLMChoice(id: $0.quant, title: String(format: "%@ · %.0f GB", $0.quant, Double($0.bytes) / 1e9),
                                          checked: $0.quant == currentQuant) }
        put(self.lm, \.addQuants, quants)
        put(self.lm, \.addQuantTitle, quants.first(where: \.checked)?.title ?? currentQuant ?? "")
        let fitting = f.plan.options.filter(\.fits)
        let chosen = self.addOption ?? f.plan.recommended ?? f.plan.options.first
        self.addGPUMenu = fitting
        put(self.lm, \.addGPUs, fitting.map {
            LLMChoice(id: GPUPreset($0).label, title: Self.optionTitle($0, recommended: f.plan.recommended, options: f.plan.options),
                      checked: $0 == chosen)
        })
        put(self.lm, \.addGPUTitle, chosen.map { Self.optionTitle($0, recommended: f.plan.recommended, options: f.plan.options) } ?? "None fits")
        let contexts = self.contextChoices(f)
        put(self.lm, \.addContexts, contexts.map { LLMChoice(id: "\($0)", title: "\(contextLabel($0)) tokens", checked: $0 == self.addContext) })
        put(self.lm, \.addContextTitle, "\(contextLabel(self.addContext)) tokens")
    }

    /// "H100 · $3.95/h · up to 128k (recommended)": "cheapest" only when the server's pick is the cheapest that fits
    /// (it may prefer another, as for Edge0 models: all experts in VRAM).
    static func optionTitle(_ o: GPUOption, recommended: GPUOption?, options: [GPUOption]) -> String {
        var tag = ""
        if o == recommended {
            let cheapest = options.filter(\.fits).map(\.usdPerHour).min() ?? o.usdPerHour
            tag = o.usdPerHour <= cheapest ? " (cheapest)" : " (recommended)"
        }
        let price = o.usdPerHour > 0 ? String(format: " · $%.2f/h", o.usdPerHour) : ""  // local models are free
        return String(format: "%@%@ · up to %dk", o.label, price, o.maxContext / 1024)
            + tag + ((o.note ?? "").isEmpty ? "" : " · \(o.note!)")
    }

    private func contextChoices(_ f: LLMInspection) -> [Int] {
        let top = min((self.addOption ?? f.plan.recommended)?.maxContext ?? f.plan.context, f.facts.nativeContext)
        var out = [8192, 16384, 32768, 65536, 131072, 262144, 524288, 1_048_576].filter { $0 < top }
        out.append(top)
        return out
    }

    private func clampContext() {
        guard let f = self.found else { return }
        let choices = self.contextChoices(f)
        if !choices.contains(self.addContext) {
            self.addContext = choices.last { $0 <= max(self.addContext, choices[0]) } ?? choices[0]
        }
    }

    /// Look Up: what the link points at, and how the server would run it. False while one runs, or with no link or
    /// no server.
    @discardableResult private func lookUp() -> Bool {
        guard !self.addBusy, let llm else { return false }
        let link = self.lm.addLink.trimmingCharacters(in: .whitespaces)
        guard !link.isEmpty else { return false }
        guard let client = llm.client(self.addServerID) else {
            self.addError = "Choose a GPU server"
            self.write { self.renderAdd() }
            return false
        }
        self.addBusy = true
        self.addError = ""
        self.write { self.renderAdd() }
        let quant = self.quant
        Task {
            do {
                let f = try await client.inspect(url: link, hfToken: LinkLogins.hf, civitaiToken: LinkLogins.civitai, quant: quant)
                self.found = f
                self.addOption = f.plan.recommended
                self.addContext = min(f.plan.context, f.plan.recommended?.maxContext ?? f.plan.context)
                self.clampContext()
                self.write {
                    self.lm.addName = f.name
                    self.lm.addID = f.suggestedId
                }
            } catch {
                self.found = nil
                self.addError = error.localizedDescription
            }
            self.addBusy = false
            self.write { self.renderAdd() }
        }
        return true
    }

    /// Install: the server downloads the model and readies it on the GPUs chosen. False before a Look Up found one
    /// that fits.
    @discardableResult private func install() -> Bool {
        guard !self.addBusy, let llm, let client = llm.client(self.addServerID), let f = self.found,
              let o = self.addOption ?? f.plan.recommended else { return false }
        self.addBusy = true
        self.addError = ""
        self.write { self.renderAdd() }
        let serverID = self.addServerID
        let request = LLMInstallRequest(
            url: self.lm.addLink.trimmingCharacters(in: .whitespaces), id: self.lm.addID.isEmpty ? nil : self.lm.addID,
            name: self.lm.addName.isEmpty ? nil : self.lm.addName, gpu: o.gpu, count: o.count, context: self.addContext,
            // The choice as named in the picker ("Q4_K_M MTP"): the bare type would pick that type's plain file.
            quant: f.facts.engine == "llamacpp" ? (f.facts.quant?["choice"]?.string ?? f.facts.quant?["type"]?.string) : nil,
            hfToken: LinkLogins.hf, civitaiToken: LinkLogins.civitai)
        Task {
            do {
                _ = try await client.install(request)
                await llm.refresh(serverID)
                self.addBusy = false
                self.close()
            } catch {
                self.addBusy = false
                self.addError = error.localizedDescription
            }
            self.write { self.renderAdd() }
        }
        return true
    }

    /// This Mac: a .gguf (its vision projector beside it is taken too) or a projector, as the open panel returns it;
    /// the link is made from them and looked up like a pasted one.
    @discardableResult package func pick(_ url: URL, projector: Bool) -> Bool {
        guard self.addLocal, !self.addBusy else { return false }
        if projector {
            guard self.pickedModel != nil else { return false }
            self.projector = url
        } else {
            self.pickedModel = url
            self.projector = GGUFLink.siblingProjector(of: url)
        }
        self.relink()
        return true
    }

    private func relink() {
        guard let pickedModel else { return }
        let link = GGUFLink.make(model: pickedModel, mmproj: self.projector)
        self.lastLink = link
        self.quant = nil
        self.write { self.lm.addLink = link }
        self.lookUp()
    }

    /// The open panel, on main: an automated run opens none (`llm.add`'s `file` and `projector` stand for it).
    private func choose(projector: Bool) -> Bool {
        guard self.addLocal, !self.addBusy, !ServerConnection.isAutomatedRun else { return false }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "gguf") ?? .data]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.begin { [weak self] response in
            MainActor.assumeIsolated {
                guard response == .OK, let url = panel.url else { return }
                _ = self?.pick(url, projector: projector)
            }
        }
        return true
    }

    /// The Add sheet's GPU option by its label ("H100", "2× H200"), for automation.
    package func addGPUIndex(_ label: String) -> Int? { self.addGPUMenu.firstIndex { GPUPreset($0).label == label } }
    package var addLookingUp: Bool { self.addBusy }

    // MARK: The settings sheet

    /// The sheet for an installed model; its plan is asked for as it opens. False for an unknown model or Claude's.
    @discardableResult package func openSettings(_ key: LLMKey) -> Bool {
        guard let llm, !key.isClaude, llm.model(key) != nil else { return false }
        self.replanTask?.cancel()
        self.loadTask?.cancel()
        self.settingsKey = key
        self.plan = nil
        self.option = nil
        self.context = 0
        self.savedContext = 0
        self.fallbackList = []
        self.setBusy = false
        self.setError = ""
        self.replanning = false
        self.write { self.renderSettings() }
        self.present(Self.settingsSheet)
        guard let client = llm.client(key.serverID) else {
            self.setError = "That server isn't reachable."
            self.write { self.renderSettings() }
            return true
        }
        self.loadTask = Task {
            do {
                let p = try await client.plan(key.modelID)
                guard !Task.isCancelled, self.settingsKey == key else { return }
                let m = llm.model(key)
                self.plan = p
                self.option = p.options.first { $0.gpu == p.current.gpu && $0.count == p.current.count && $0.fits } ?? p.recommended
                self.context = p.current.context
                self.savedContext = p.current.context
                self.loadFormat = m?.loadFormat ?? "auto"
                self.snapshotWanted = m?.snapshot == true
                self.fallbackList = llm.fallbacks(key)
                self.write { self.lm.setMTP = m?.mtp != false }
            } catch {
                guard !Task.isCancelled, self.settingsKey == key else { return }
                self.setError = error.localizedDescription
            }
            self.write { self.renderSettings() }
        }
        return true
    }

    package var settingsLoaded: Bool { self.plan != nil || !self.setError.isEmpty }
    package var settingsReplanning: Bool { self.replanning }
    package var settingsModel: LLMKey? { self.settingsKey }

    private var fastStartAllowed: Bool {
        guard let key = self.settingsKey else { return true }
        return (self.option?.count ?? self.llm?.model(key)?.count ?? 1) == 1
    }

    private var loadFormatShown: String { self.loadFormat == "processed" && !self.fastStartAllowed ? "auto" : self.loadFormat }

    /// Snapshots need vLLM on one GPU (Modal's GPU snapshots don't handle several).
    private var snapshotAllowed: Bool {
        guard let key = self.settingsKey else { return false }
        return self.llm?.model(key)?.isVLLM != false && (self.option?.count ?? 1) == 1
    }

    private var loadFormatHelp: String {
        switch self.loadFormatShown {
        case "processed":
            return "Fast start: the first start loads the model as usual, then saves a copy of its weights in the GPU's own layout "
                + "(about as big as the model, on the server's volume) and takes about 2 minutes longer. Later starts load that "
                + "copy: Qwen3.8-Flash-Next went from 111 s to 60 s of loading. A new copy is made by itself after a change of GPU "
                + "or engine; switching back to Standard deletes it. One GPU only."
        case "runai":
            return "Reads the weights with Run:ai's streamer (many reads at once). Made for object storage: on Modal's volume it "
                + "was slower than the default, so try it only on other servers."
        default:
            return self.fastStartAllowed ? "vLLM's own loader. Fast start loads big mixture-of-experts models about twice as fast."
                : "vLLM's own loader. (Fast start works on one GPU.)"
        }
    }

    static let contextSteps = [8192, 16384, 32768, 65536, 131072, 262144, 524288, 1_048_576]
    static let loadFormats = [("auto", "Standard"), ("processed", "Fast start"), ("runai", "Run:ai streamer")]

    /// The model's window: what the server says, else the model's own, else the biggest context any option holds (all
    /// capped at the server's 1M limit).
    private var nativeWindow: Int {
        let m = self.settingsKey.flatMap { self.llm?.model($0) }
        let native = self.plan?.nativeContext ?? m?.nativeContext ?? self.plan?.options.map(\.maxContext).max() ?? 0
        return min(native, 1_048_576)
    }

    /// Every context up to the window (not tied to a GPU: the GPU follows the context), plus the saved one.
    private var contextChoices: [Int] {
        let native = self.nativeWindow
        var out = Self.contextSteps.filter { $0 <= native }
        if native > 0, !out.contains(native) { out.append(native) }
        if self.savedContext > 0, !out.contains(self.savedContext) { out.append(self.savedContext) }
        return out.sorted()
    }

    /// The GPU options that fit the model and hold the context (the selected one too, so the menu isn't blank).
    private func gpuChoices(_ plan: LLMPlan) -> [GPUOption] {
        plan.options.filter { $0.fits && ($0.maxContext >= self.context || $0 == self.option) }
    }

    private func gpuTitle(_ o: GPUOption) -> String {
        guard o.maxContext >= self.context else { return "\(o.label) · too small for \(contextLabel(self.context))" }
        // A menu item is one short line: a note's verdict ("slower" of "experts stream from host memory: slower"),
        // the whole note under the menu.
        let note = (o.note ?? "").split(separator: ":").last.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        return (o.usdPerHour > 0 ? String(format: "%@ · $%.2f/h", o.label, o.usdPerHour) : o.label) + (note.isEmpty ? "" : " · \(note)")
    }

    private func renderSettings() {
        guard let key = self.settingsKey, let llm else { return }
        let m = llm.model(key)
        let status = llm.status(key)
        put(self.lm, \.setTitle, "\(m?.name ?? key.modelID): GPUs, Context and Start-up")
        put(self.lm, \.setLoaded, self.plan != nil)
        put(self.lm, \.setError, self.setError)
        put(self.lm, \.setBusy, self.setBusy)
        put(self.lm, \.setReplanning, self.replanning)
        put(self.lm, \.setRunning, status?.isActive == true)
        guard let plan = self.plan else {
            self.store.setFallbacks([])
            return
        }
        put(self.lm, \.setContexts, self.contextChoices.map { LLMChoice(id: "\($0)", title: "\(contextLabel($0)) tokens", checked: $0 == self.context) })
        put(self.lm, \.setContextTitle, "\(contextLabel(self.context)) tokens")
        let chosen = self.option ?? plan.options.first
        self.gpuMenu = self.gpuChoices(plan)
        put(self.lm, \.setGPUs, self.gpuMenu.map { LLMChoice(id: GPUPreset($0).label, title: self.gpuTitle($0), checked: $0 == chosen) })
        put(self.lm, \.setGPUTitle, chosen.map(self.gpuTitle) ?? "None")

        // "If the GPU doesn't come within 2 min": other presets to try in order, for that start only.
        let current = self.option.map(GPUPreset.init)
        put(self.lm, \.setFallbacks, !LocalMacSource.isLocal(key.serverID))
        put(self.lm, \.setFallbackTitle, "If the GPU doesn't come within \(LLMCatalog.gpuWaitText)")
        put(self.lm, \.setFallbackEmpty, self.fallbackList.isEmpty ? "Keep waiting for \(current?.label ?? "it")." : "")
        self.fallbackMenu = self.gpuChoices(plan).filter {
            $0.maxContext >= self.context && GPUPreset($0) != current && !self.fallbackList.contains(GPUPreset($0))
        }
        put(self.lm, \.setFallbackChoices, self.fallbackMenu.map { LLMChoice(id: GPUPreset($0).label, title: self.gpuTitle($0)) })
        put(self.lm, \.setFallbackHelp, "When a start has waited \(LLMCatalog.gpuWaitText) for its GPU, it's cancelled (nothing was billed) and the next GPU here is tried. The model goes back to its own GPU for the start after.")
        let snapshot = self.snapshotWanted && self.snapshotAllowed
        var items: [LLMFallbackItem] = []
        for (i, p) in self.fallbackList.enumerated() {
            let item = self.store.fallback("fallback:" + p.label) ?? LLMFallbackItem(id: "fallback:" + p.label)
            let o = plan.options.first { GPUPreset($0) == p }
            put(item, \.index, i)
            put(item, \.title, "\(i + 1). Try \(p.label)")
            put(item, \.price, o.map { $0.usdPerHour > 0 ? String(format: "$%.2f/h", $0.usdPerHour) : "" } ?? "")
            put(item, \.warning, o.map { $0.maxContext < self.context ? "too small for \(contextLabel(self.context))" : "" } ?? "")
            put(item, \.note, p.count > 1 && (self.loadFormatShown == "processed" || snapshot) ? "no fast start or snapshot there" : "")
            items.append(item)
        }
        self.store.setFallbacks(items)

        put(self.lm, \.setSmaller, plan.options.contains { $0.fits && $0.maxContext < self.context && $0 != self.option }
            ? "Smaller GPUs can't hold \(contextLabel(self.context)) of context." : "")
        if let note = self.option?.note, !note.isEmpty, self.option?.maxContext ?? 0 >= self.context {
            put(self.lm, \.setNote, note.prefix(1).uppercased() + note.dropFirst() + ".")
        } else {
            put(self.lm, \.setNote, "")
        }
        if let kv = self.option?.kvTokens {
            let k = max(1, kv / max(self.context, 24_000))
            put(self.lm, \.setAgents, k == 1 ? "≈ 1 agent at once at this context" : "≈ \(k) agents at once at this context")
        } else {
            put(self.lm, \.setAgents, "")
        }

        let gguf = m?.isVLLM == false  // GGUF or Edge0: the weights are read by their own engine
        let shown = gguf ? "auto" : self.loadFormatShown
        put(self.lm, \.setLoadFormats, Self.loadFormats.map { LLMChoice(id: $0.0, title: $0.1, checked: $0.0 == shown) })
        put(self.lm, \.setLoadFormatTitle, Self.loadFormats.first { $0.0 == shown }?.1 ?? "Standard")
        put(self.lm, \.setLoadFormatEnabled, !gguf)
        put(self.lm, \.setLoadFormatHelp, m?.engine == "edge0" ? "Edge0 models are read by Edge0's own engine."
            : gguf ? "GGUF files are read by llama.cpp." : self.loadFormatHelp)
        put(self.lm, \.setSnapshot, snapshot)
        put(self.lm, \.setSnapshotEnabled, self.snapshotAllowed)
        put(self.lm, \.setSnapshotHelp, self.snapshotAllowed
            ? "The first start saves the warmed-up engine as a GPU memory snapshot; later starts restore it instead of loading and compiling. Experimental: turn it off if the model fails to start."
            : "Only for vLLM models on one GPU: GPU snapshots don't work across several GPUs.")
        put(self.lm, \.setHasMTP, m?.hasMTP == true)
        put(self.lm, \.setMTPHelp, m?.engine == "llamacpp"
            ? "The model's own multi-token-prediction layer guesses the next 2 tokens and llama.cpp checks them in one step: the same replies, faster when most guesses are right (temperature 1 or less helps)."
            : "The model's own multi-token-prediction layer guesses the next 2 tokens and the model checks them in one step: the same replies, faster. Qwen3.8-Flash-Next on a B200 went from 191 to 298 tokens/s. Each start takes about 40 s longer, and the KV cache is about a quarter smaller.")
        if let cs = status?.coldStart {
            put(self.lm, \.setColdStart, "Starts take about \(ColdStartRecord.duration(cs.typicalSeconds))"
                + (cs.count > 1 ? " (typical of the last \(min(cs.count, 5)))" : "") + ".")
            put(self.lm, \.setLastStart, "Last start: \(ColdStartRecord.duration(cs.last.seconds))\(cs.last.how == "snapshot" ? " from a snapshot" : ""). \(cs.last.breakdown)")
        } else {
            put(self.lm, \.setColdStart, "")
            put(self.lm, \.setLastStart, "")
        }
    }

    /// A new context: the server is asked for the cheapest GPUs that fit it, and its recommendation is selected. A
    /// change while a fetch is in flight cancels that fetch.
    private func setContext(_ value: Int) -> Bool {
        guard let key = self.settingsKey, self.plan != nil, let llm, let client = llm.client(key.serverID) else { return false }
        self.context = value
        self.replanTask?.cancel()
        self.replanning = true
        self.write { self.renderSettings() }
        self.replanTask = Task {
            do {
                let p = try await client.plan(key.modelID, context: value)
                guard !Task.isCancelled else { return }
                self.plan = p
                if let r = p.recommended { self.option = r }
                self.replanning = false
            } catch {
                guard !Task.isCancelled else { return }
                self.replanning = false
                self.setError = error.localizedDescription
            }
            self.write { self.renderSettings() }
        }
        return true
    }

    /// Save (and restart): the GPUs, context and start-up go to the server, the fallbacks to the app's settings.
    private func save(restart: Bool) -> Bool {
        guard let key = self.settingsKey, let llm, let client = llm.client(key.serverID), let o = self.option, !self.setBusy else { return false }
        self.setBusy = true
        self.setError = ""
        self.write { self.renderSettings() }
        var changes: [String: JSONValue] = ["gpu": .string(o.gpu), "count": .number(Double(o.count)),
                                             "context": .number(Double(self.context)),
                                             "snapshot": .bool(self.snapshotWanted && self.snapshotAllowed)]
        if llm.model(key)?.isVLLM != false { changes["loadFormat"] = .string(self.loadFormatShown) }
        if llm.model(key)?.hasMTP == true { changes["mtp"] = .bool(self.lm.setMTP) }
        let fallbacks = self.fallbackList.filter { $0 != GPUPreset(o) }
        Task {
            do {
                _ = try await client.update(key.modelID, changes)
                llm.setFallbacks(fallbacks, for: key)
                if restart { await llm.stop(key) }
                await llm.refresh(key.serverID)
                self.setBusy = false
                if self.settingsKey == key { self.close() }
            } catch {
                self.setBusy = false
                self.setError = error.localizedDescription
            }
            self.write { self.renderSettings() }
        }
        return true
    }

    /// The settings sheet's GPU option by its label ("H100", "2× H200"), for automation.
    package func settingsGPUIndex(_ label: String) -> Int? { self.gpuMenu.firstIndex { GPUPreset($0).label == label } }

    /// The fallback list as automation sets it: GPU labels, each one the plan has.
    package func setFallbackList(_ labels: [String]) -> Bool {
        guard let plan = self.plan else { return false }
        var list: [GPUPreset] = []
        for label in labels {
            guard let o = plan.options.first(where: { $0.fits && GPUPreset($0).label == label }) else { return false }
            if !list.contains(GPUPreset(o)) { list.append(GPUPreset(o)) }
        }
        self.fallbackList = list
        self.write { self.renderSettings() }
        return true
    }

    /// The switches, as flipped (automation's path).
    package func setSwitches(snapshot: Bool?, mtp: Bool?) {
        if let snapshot { self.lm.setSnapshot = snapshot }
        if let mtp { self.lm.setMTP = mtp }
        self.treeChanged()
    }

    /// The Add sheet's fields, as typed (automation's path).
    package func setAddFields(link: String?, name: String?, id: String?) {
        if let link { self.lm.addLink = link }
        if let name { self.lm.addName = name }
        if let id { self.lm.addID = id }
        self.treeChanged()
    }

    package func key(_ rowID: String) -> LLMKey? { self.keys[rowID] }

    // MARK: Out of the model: what the tab and the sheets ask

    /// Does what a click, a button or a menu asked. False when it can't now (an unknown model, a Claude model's
    /// Start, a Mac copy with no local server, an install before a Look Up found the model…).
    @discardableResult package func perform(_ action: LanguageModelsAction) -> Bool {
        guard let chats, let llm else { return false }
        switch action {
        case .add:
            return self.openAdd(serverID: nil)
        case .chat(let id):
            guard let key = self.keys[id], llm.model(key) != nil else { return false }
            chats.chat(with: key)
        case .newChat(let id):
            guard let key = self.keys[id], llm.model(key) != nil else { return false }
            _ = chats.newChat(model: key)
        case .power(let id):
            guard let key = self.keys[id], !key.isClaude, llm.model(key) != nil, llm.client(key.serverID) != nil else { return false }
            switch self.power(key, llm).2 {
            case .start: Task { await llm.warm(key) }
            case .stop: Task { await llm.stop(key) }
            case .none: return false
            }
        case .settings(let id):
            guard let key = self.keys[id], llm.pending[key] == nil else { return false }
            return self.openSettings(key)
        case .macCopy(let id):
            guard let key = self.keys[id], !key.isClaude, !LocalMacSource.isLocal(key.serverID), LocalServer.shared.available,
                  !llm.macCopies.hasJob(key), llm.client(key.serverID) != nil else { return false }
            Task {
                if let offer = await llm.macCopies.offer(key) {
                    (llm.presentMacCopyOffer ?? { $0.run() })(offer)
                }
            }
        case .remove(let id):
            guard let key = self.keys[id], !key.isClaude, llm.pending[key] == nil, let m = llm.model(key) else { return false }
            chats.host.alerts.alert("Remove \(m.name) from the server?",
                                    message: "Its weights are deleted from the GPU server's volume; adding it again downloads them again.",
                                    actions: [.destructive("Remove") { Task { await llm.remove(key) } }, .cancel()])
        case .dismissFailure(let id):
            guard let key = self.keys[id], llm.actionErrors[key] != nil else { return false }
            llm.actionErrors[key] = nil
        case .cancelCopy(let id):
            guard let key = self.keys[id], llm.macCopies.hasJob(key) else { return false }
            llm.macCopies.cancel(key)
        case .retryCopy(let id):
            guard let key = self.keys[id], llm.macCopies.hasJob(key) else { return false }
            llm.macCopies.cancel(key)
            llm.macCopies.start(key)

        case .addServer(let id):
            guard self.shownSheet == Self.addSheet, llm.gpuServers.contains(where: { $0.id == id }), !self.addBusy else { return false }
            if id != self.addServerID {
                self.addServerID = id
                self.found = nil
                self.pickedModel = nil
                self.projector = nil
            }
            self.write { self.renderAdd() }
        case .lookUp:
            guard self.shownSheet == Self.addSheet else { return false }
            return self.lookUp()
        case .quant(let q):
            guard self.shownSheet == Self.addSheet, self.found?.facts.ggufOptions?.contains(where: { $0.quant == q }) == true,
                  !self.addBusy else { return false }
            self.quant = q
            return self.lookUp()
        case .gpu(let i):
            guard self.shownSheet == Self.addSheet, self.addGPUMenu.indices.contains(i) else { return false }
            self.addOption = self.addGPUMenu[i]
            self.clampContext()
            self.write { self.renderAdd() }
        case .context(let n):
            guard self.shownSheet == Self.addSheet, let f = self.found, self.contextChoices(f).contains(n) else { return false }
            self.addContext = n
            self.write { self.renderAdd() }
        case .chooseFile:
            return self.choose(projector: false)
        case .chooseProjector:
            guard self.pickedModel != nil else { return false }
            return self.choose(projector: true)
        case .removeProjector:
            guard self.projector != nil, !self.addBusy else { return false }
            self.projector = nil
            self.relink()
        case .install:
            guard self.shownSheet == Self.addSheet else { return false }
            return self.install()

        case .setContext(let n):
            guard self.shownSheet == Self.settingsSheet, self.contextChoices.contains(n) else { return false }
            return self.setContext(n)
        case .setGPU(let i):
            guard self.shownSheet == Self.settingsSheet, self.gpuMenu.indices.contains(i) else { return false }
            self.option = self.gpuMenu[i]
            self.write { self.renderSettings() }
        case .loadFormat(let f):
            guard self.shownSheet == Self.settingsSheet, self.lm.setLoadFormatEnabled,
                  Self.loadFormats.contains(where: { $0.0 == f }) else { return false }
            self.loadFormat = f
            self.write { self.renderSettings() }
        case .addFallback(let i):
            guard self.shownSheet == Self.settingsSheet, self.fallbackMenu.indices.contains(i) else { return false }
            self.fallbackList.append(GPUPreset(self.fallbackMenu[i]))
            self.write { self.renderSettings() }
        case .fallbackUp(let i):
            guard self.fallbackList.indices.contains(i), i > 0 else { return false }
            self.fallbackList.swapAt(i, i - 1)
            self.write { self.renderSettings() }
        case .removeFallback(let i):
            guard self.fallbackList.indices.contains(i) else { return false }
            self.fallbackList.remove(at: i)
            self.write { self.renderSettings() }
        case .save(let restart):
            guard self.shownSheet == Self.settingsSheet else { return false }
            if restart, let key = self.settingsKey, llm.status(key)?.isActive != true { return false }
            return self.save(restart: restart)

        case .close:
            self.close()
        }
        return true
    }
}
