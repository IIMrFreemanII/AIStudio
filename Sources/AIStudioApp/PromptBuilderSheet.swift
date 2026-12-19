import AIStudioLibrary
import AppKit
import CharacterCore
import Characters
import MGDesign
import MovieCore
import NodesStandard
import PromptStudio
import SwiftUI

/// The Prompt Builder window (Generate ▸ Prompt Builder…): pick the model, copy the result. The draft is kept between
/// launches.
struct PromptBuilderWindow: View {
    @Environment(AppModel.self) private var model
    @AppStorage(PromptBuilderDraft.storageKey, store: AppDefaults.shared) private var stored = ""
    @State private var draft = PromptBuilderDraft()
    @State private var loaded = false

    var body: some View {
        PromptBuilderView(draft: $draft, onRefine: { w in model.refineInChat(draft, written: w) })
            .padding(.top, 28)
            .background(MG.windowBackground)
            .frame(minWidth: 880, minHeight: 600)
            .onAppear {
                guard !loaded else { return }
                loaded = true
                if let d = try? JSONDecoder().decode(PromptBuilderDraft.self, from: Data(stored.utf8)) { draft = d }
            }
            .onChange(of: draft) { _, d in
                if let data = try? JSONEncoder().encode(d) { stored = String(decoding: data, as: UTF8.self) }
            }
    }
}

/// The builder as a sheet for one node: the model comes from the node, and Use in Node writes the prompt (and the
/// negative, when the node has one) as one undo step. Engine Chat… opens a prompt chat docked beside the graph for
/// the same node instead.
struct PromptBuilderSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.mgDismiss) private var dismiss
    @AppStorage(PromptBuilderDraft.storageKey, store: AppDefaults.shared) private var stored = ""
    let target: PromptBuilderTarget
    @State private var draft = PromptBuilderDraft()

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Prompt Builder").font(.mgHeadline)
                Spacer()
                Button {
                    let (t, wf) = (target, model.active)
                    dismiss()
                    model.openPromptDock(t, in: wf)
                } label: {
                    Label("Engine Chat…", systemImage: "wand.and.stars")
                }
                .mgHelp("A prompt chat beside the graph: an agent writes, drafts and checks the prompt for this node")
                .mgTestAnchor("prompt-builder-engine-chat")
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 20).padding(.vertical, 12)
            Divider()
            PromptBuilderView(draft: $draft, lockedModel: true, nodeLoRAFamily: target.loraFamily, onUse: { w in
                model.mutate("Prompt Builder", undoManager: model.activeUndoManager) { g in
                    try? g.setValue(.string(w.prompt), node: target.id, input: "prompt")
                    if target.takesNegative { try? g.setValue(.string(w.negative), node: target.id, input: "negative") }
                    // The picked LoRAs, wired into the node (ahead of any it already has).
                    if target.loraFamily != nil { PromptBuilderDraft.wireLoRAs(draft.loras, into: target.id, graph: &g) }
                }
                dismiss()
            })
        }
        .frame(width: 960, height: 760)
        .onAppear {
            if let d = try? JSONDecoder().decode(PromptBuilderDraft.self, from: Data(stored.utf8)) { draft = d }
            draft.model = target.model
        }
        .onChange(of: draft) { _, d in
            if let data = try? JSONEncoder().encode(d) { stored = String(decoding: data, as: UTF8.self) }
        }
    }
}

