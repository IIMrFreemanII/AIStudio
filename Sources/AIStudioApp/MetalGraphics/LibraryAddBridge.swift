import AIStudioLibrary
import AppKit
import Foundation
import MetalGraphicsLib
import MGSurfaces
import MLXDiffusionCore
import NodesRemote
import NodesStandard
import Observation

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// Add from Link and Add LoRA File (`LibraryAddStore`), on main (docs/metalgraphics-migration-plan.md, phase 4.7b):
/// shows the sheet on the window that asked (the main window's `libraryRequest`, from the inspector's LoRA and cloud
/// model rows; the Models window's `ModelsBridge.addRequest`), looks a link up, checks where it can be downloaded,
/// and adds it to the library, as the SwiftUI sheet did.
@MainActor
package final class LibraryAddBridge {
    package static var current: LibraryAddBridge?

    private enum Window { case main, models }

    private weak var model: AppModel?
    private let store: LibraryAddStore
    private var sheet: LibraryAddModel { self.store.model }
    private var mirrorPending = false
    private var mirroring = false
    private var watcher: ModelWatcher?
    /// The request shown, and where.
    private(set) var request: LibraryAddRequest?
    private var window: Window = .main
    /// What the link points at, once looked up; and where it can be downloaded from.
    private var found: LoRARemote?
    private var macAvailability: LoRAAvailability?
    private var serverAvailability: [String: LoRAAvailability] = [:]
    /// Each lookup's number: a later one's results win.
    private var generation = 0
    private var lastLink = ""
    /// The requests the sheet opened for.
    private var opened: Set<UUID> = []

    package init(model: AppModel, store: LibraryAddStore = .shared) {
        self.model = model
        self.store = store
        store.setActions(perform: { [weak self] action in self?.perform(action) })
        let watcher = ModelWatcher { [weak self] in self?.treeChanged() }
        store.model.__observers(named: "*").add(watcher, token: 0)
        self.watcher = watcher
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

    /// A new request opens the sheet on its window.
    package func mirror() {
        guard let model else { return }
        let asked = withObservationTracking { () -> (LibraryAddRequest?, LibraryAddRequest?) in
            (model.libraryRequest, ModelsBridge.current?.addRequest)
        } onChange: { [weak self] in
            Task { @MainActor in self?.scheduleMirror() }
        }
        // Each request opens the sheet once, on the window that asked; the newest wins.
        if let r = asked.0, !self.opened.contains(r.id) {
            self.opened.insert(r.id)
            self.open(r, on: .main)
        } else if let r = asked.1, !self.opened.contains(r.id) {
            self.opened.insert(r.id)
            self.open(r, on: .models)
        } else if let request = self.request {
            // Asked away from outside (the Models window's dismissAll, a command).
            let still = self.window == .main ? asked.0?.id == request.id : asked.1?.id == request.id
            if !still { self.close(clearing: false) }
        }
    }

    private func open(_ r: LibraryAddRequest, on window: Window) {
        guard let model else { return }
        // One sheet: one asked for on the other window goes away, its request with it.
        if self.request != nil {
            let was = self.window
            self.close(clearing: false)
            if was != window {
                if was == .main { model.libraryRequest = nil } else { ModelsBridge.current?.addRequest = nil }
            }
        }
        self.request = r
        self.window = window
        self.found = nil
        self.macAvailability = nil
        self.serverAvailability = [:]
        self.generation += 1
        let s = self.sheet
        self.write {
            var file: URL?
            if case .file(let u) = r.source { file = u }
            s.isFile = file != nil
            s.title = file == nil ? "Add from Link" : "Add LoRA File"
            s.fileName = file?.lastPathComponent ?? ""
            s.fileSize = file.map {
                ByteCountFormatter.string(fromByteCount: Int64((try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0), countStyle: .file)
            } ?? ""
            s.link = ""
            self.lastLink = ""
            s.lookup = "idle"
            s.failure = ""
            s.existingNote = ""
            s.hasCardPicture = false
            s.name = file?.deletingPathExtension().lastPathComponent ?? ""
            s.families = [LibraryFamily(id: "", title: LoRASources.familyName(nil))]
                + LoRASources.families.map { LibraryFamily(id: $0, title: LoRASources.familyName($0)) }
            self.setFamily(nil)
            // This Mac, then each GPU server: a link goes to the first server too, a file to this Mac alone.
            let mac = LibraryTarget(id: "mac")
            mac.name = "This Mac"
            mac.on = true
            let servers = model.connections.gpuServers.enumerated().map { i, server -> LibraryTarget in
                let t = LibraryTarget(id: server.id)
                t.name = server.name
                t.on = file == nil && i == 0
                return t
            }
            for t in [mac] + servers { t.__observers(named: "*").add(self.watcher!, token: 0) }
            self.store.setTargets([mac] + servers)
            self.refresh()
            if window == .main { s.mainShown = true } else { s.modelsShown = true }
        }
    }

    /// Closes the sheet; `clearing` also clears the request that asked for it.
    private func close(clearing: Bool = true) {
        let window = self.window
        self.request = nil
        self.generation += 1
        self.write {
            self.sheet.mainShown = false
            self.sheet.modelsShown = false
        }
        guard clearing else { return }
        if window == .main { self.model?.libraryRequest = nil } else { ModelsBridge.current?.addRequest = nil }
    }

    private func write(_ body: () -> Void) {
        let was = self.mirroring
        self.mirroring = true
        body()
        self.mirroring = was
    }

    /// The tree wrote: the link typed, a switch flipped, or the sheet closed itself (Escape).
    private func treeChanged() {
        guard !self.mirroring, self.request != nil else { return }
        let s = self.sheet
        if !(self.window == .main ? s.mainShown : s.modelsShown) {
            self.close()
            return
        }
        if s.link != self.lastLink {
            self.lastLink = s.link
            if s.lookup != "looking", s.lookup != "idle" {
                self.found = nil
                self.write {
                    s.lookup = "idle"
                    s.existingNote = ""
                }
            }
        }
        self.write { self.refresh() }
    }

    // MARK: What the sheet shows

    private var fileURL: URL? {
        if case .file(let u)? = self.request?.source { return u }
        return nil
    }
    private var family: String? { self.sheet.family.isEmpty ? nil : self.sheet.family }
    private var isModel: Bool { self.found?.kind == .model }
    private var macRefusal: String? { self.isModel ? LinkLibrary.macModelRefusal(self.family) : nil }
    private var serverRefusal: String? { self.isModel ? LinkLibrary.serverModelRefusal(self.family) : nil }
    private var existing: LibraryEntry? {
        guard let r = self.found, let library = self.model?.store?.library else { return nil }
        return Library.duplicate(of: r, in: library.items)
    }

    private func setFamily(_ id: String?) {
        put(self.sheet, \.family, id ?? "")
        put(self.sheet, \.familyTitle, LoRASources.familyName(id))
    }

    /// The targets' notes and switches, the warnings, and whether Add can go: again on every change.
    private func refresh() {
        let s = self.sheet
        let file = self.fileURL
        let rows = self.store.targetRows.compactMap { self.store.target($0.id) }
        for t in rows {
            let mac = t.id == "mac"
            let refusal = mac ? self.macRefusal : self.serverRefusal
            if let refusal {
                put(t, \.on, false)
                put(t, \.enabled, false)
                put(t, \.note, refusal)
                put(t, \.tone, "plain")
            } else if mac && file != nil {
                put(t, \.on, true)
                put(t, \.enabled, false)
                put(t, \.note, "already downloaded")
                put(t, \.tone, "ok")
            } else if file != nil {
                put(t, \.enabled, true)
                put(t, \.note, "uploaded from this Mac")
                put(t, \.tone, "plain")
            } else {
                put(t, \.enabled, true)
                let (note, tone) = self.availability(mac ? self.macAvailability : self.serverAvailability[t.id], mac: mac)
                put(t, \.note, note)
                put(t, \.tone, tone)
            }
        }
        let macOn = rows.first { $0.id == "mac" }?.on ?? false
        var warnings: [String] = []
        if self.isModel, macOn, self.macRefusal == nil, self.found != nil,
           !ModelStore.isComplete(ModelPaths.directory.appendingPathComponent(LinkLibrary.macModelBases[self.family ?? ""] ?? "-")) {
            warnings.append("This Mac needs \(LoRASources.familyName(self.family)) installed first (Available Models): fine-tunes reuse its text encoders and VAE.")
        }
        if self.isModel, self.family?.hasPrefix("wan-2.2") == true, let r = self.found, r.expert == nil,
           LinkLibrary.huggingFaceRepo(r) == nil {
            warnings.append("This file doesn't say which Wan 2.2 expert it is (high or low noise), so it can't be installed. Link a version whose file name says HIGH or LOW.")
        }
        if self.isModel && self.family == nil {
            warnings.append("Pick the family: FLUX.1, Qwen-Image (cloud), Qwen-Image 2.1 (this Mac), SDXL (cloud), SD 3.5 Large (cloud), Chroma (cloud), Wan 2.2 or MiniMax H3 (cloud).")
        }
        put(s, \.warning, warnings.joined(separator: "\n"))
        put(s, \.showDetails, file != nil || self.found != nil)
        let existing = self.existing
        put(s, \.addTitle, existing == nil ? "Add" : "Use Existing")
        put(s, \.existingNote, existing.map {
            "Already in your library as \u{201C}\($0.title)\u{201D}. Adding it again installs that entry on the targets you pick, without a second copy."
        } ?? "")
        put(s, \.canAdd, self.familyOK && (self.installsOnMac || !self.chosenServers.isEmpty))
    }

    private var familyOK: Bool { !self.isModel || self.macRefusal == nil || self.serverRefusal == nil }
    private var installsOnMac: Bool {
        ((self.store.target("mac")?.on ?? false) || self.fileURL != nil) && self.macRefusal == nil
    }
    private var chosenServers: [String] {
        guard self.serverRefusal == nil else { return [] }
        return self.store.targetRows.map(\.id).filter { $0 != "mac" && self.store.target($0)?.on == true }
    }

    private func availability(_ a: LoRAAvailability?, mac: Bool) -> (String, String) {
        switch a {
        case nil: return ("", self.found != nil ? "checking" : "plain")
        case .stored?: return (mac ? "already downloaded" : "already there", "ok")
        case .available?: return ("can download", "ok")
        case .needsKey(let h)?:
            return (h == .civitai ? (mac ? "needs your Civitai API key (Models window)" : "needs the civitai Modal secret")
                    : "gated: needs your Hugging Face token", "warning")
        case .unavailable(let why)?: return (why, "warning")
        }
    }

    // MARK: Actions

    package func perform(_ action: LibraryAddAction) {
        switch action {
        case .lookUp: self.resolve()
        case .add: self.add()
        case .cancel: self.close()
        case .family(let id):
            self.write {
                self.setFamily(id.isEmpty ? nil : id)
                self.refresh()
            }
        }
    }

    /// Looks the link up: what it is, its family, and where it can be downloaded from.
    package func resolve() {
        guard let model, self.request != nil, self.fileURL == nil else { return }
        let text = self.sheet.link.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        self.generation += 1
        let generation = self.generation
        self.found = nil
        self.macAvailability = nil
        self.serverAvailability = [:]
        self.write {
            self.sheet.lookup = "looking"
            self.sheet.hasCardPicture = false
            self.refresh()
        }
        Task { @MainActor [weak self] in
            do {
                // A Civitai page with several versions: the newest one for a model the app runs.
                let r = try await LoRASources.resolve(text, fits: { LoRASources.family(forBaseModel: $0) != nil })
                guard let self, self.generation == generation else { return }
                self.found = r
                let family = LoRASources.family(for: r)
                if r.baseModel != nil, family == nil {
                    self.found = nil
                    self.write {
                        self.sheet.lookup = "failed"
                        self.sheet.failure = "This \(r.kind == .lora ? "LoRA" : "model") is for \(r.baseModel!), which the app doesn't run (FLUX.1, Qwen-Image, SDXL, SD 3.5, Chroma, Wan 2.2 and MiniMax H3 do)."
                        self.refresh()
                    }
                    return
                }
                self.write {
                    let s = self.sheet
                    s.lookup = "found"
                    s.name = (r.title ?? r.fileName).components(separatedBy: " · ").first ?? r.fileName
                    self.setFamily(family)
                    s.cardTitle = r.title ?? r.fileName
                    s.cardDetail = [r.kind == .lora ? "LoRA" : "Model", r.fileName,
                                    r.companion != nil ? "high + low noise pair" : r.expert.map { "\($0)-noise expert only" },
                                    r.totalBytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) },
                                    r.host == .civitai ? "Civitai" : r.host == .huggingface ? "Hugging Face" : r.downloadURL.host]
                        .compactMap { $0 }.joined(separator: " · ")
                    s.cardBase = r.baseModel.map { "For \($0)" } ?? ""
                    s.cardTrigger = r.triggerWords.isEmpty ? "" : "Trigger: " + r.triggerWords.joined(separator: ", ")
                    var onMac: Bool
                    if r.kind == .model { onMac = LinkLibrary.macModelRefusal(family) == nil }
                    // A LoRA for a model this Mac doesn't run (SDXL, SD 3.5, Chroma, Qwen-Image 20B): off unless asked
                    // for, since a server downloads a linked LoRA itself.
                    else { onMac = family.map { LinkLibrary.macModelBases[$0] != nil } ?? true }
                    if r.fileName.lowercased().hasSuffix(".gguf") { onMac = false }  // the Mac's importer reads safetensors only
                    self.store.target("mac")?.on = onMac
                    self.refresh()
                }
                if let preview = r.previewImage { self.loadPicture(preview, generation: generation) }
                for server in model.connections.gpuServers {
                    let id = server.id
                    Task { @MainActor [weak self] in
                        let a = await checkLinkOnServer(r, serverID: id)
                        guard let self, self.generation == generation else { return }
                        self.serverAvailability[id] = a
                        self.write { self.refresh() }
                    }
                }
                let mac = await LoRADownloads.probe(r, models: ModelPaths.directory)
                guard self.generation == generation else { return }
                self.macAvailability = mac
                self.write { self.refresh() }
            } catch {
                guard let self, self.generation == generation else { return }
                self.write {
                    self.sheet.lookup = "failed"
                    self.sheet.failure = String(describing: error)
                    self.refresh()
                }
            }
        }
    }

    private func loadPicture(_ url: URL, generation: Int) {
        Task { @MainActor [weak self] in
            guard let (data, _) = try? await URLSession.shared.data(from: url), let image = NSImage(data: data) else { return }
            guard let self, self.generation == generation else { return }
            self.write {
                self.sheet.cardPicture = image
                self.sheet.hasCardPicture = true
            }
        }
    }

    /// Adds it to the library; a request from a LoRA or cloud model row points that row at the new entry.
    package func add() {
        guard let model, let request = self.request, let library = model.store?.library else { return }
        self.write { self.refresh() }
        let name = self.sheet.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, self.sheet.canAdd else { return }
        var id: String?
        if let file = self.fileURL {
            let servers = self.store.targetRows.map(\.id).filter { $0 != "mac" && self.store.target($0)?.on == true }
            id = try? library.addFile(file, title: name, family: self.family, servers: servers)
        } else if let r = self.found {
            id = library.add(r, link: self.sheet.link.trimmingCharacters(in: .whitespacesAndNewlines), title: name,
                             family: self.family, mac: self.installsOnMac, servers: self.chosenServers)
        }
        if let id, let node = request.node {
            model.setLiteral(.string(id), node: node, input: request.input, undoManager: model.activeUndoManager)
        }
        self.close()
    }
}
