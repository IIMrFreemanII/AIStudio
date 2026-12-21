import AIStudioLibrary
import AppKit
import CharacterCore
import ChatKit
import Foundation
import LLMClient
import MetalGraphicsLib
import MGChat
import MGStudios
import MGSurfaces
import MovieCore
import PromptStudio

// This file imports MetalGraphics, so it names nothing SwiftUI shares; it imports no SwiftUI.

/// The app's parts of a chat surface (docs/metalgraphics-migration-plan.md, phase 5.4): a prompt chat's run bar
/// (MGStudios' `PromptChatBar` over `PromptEngineRunView`, filled from the chat's record), its cost gate as a card
/// (MGSurfaces' `CostGatePanel`), and the live widgets (`show_widget`, SwiftUI's `WidgetCard` in a native view each).
final class ChatParts: @unchecked Sendable {
    let engine = PromptEngineStore()
    let bar = PromptChatBarModel()
    let gate = SheetsStore()

    private static let lock = NSLock()
    nonisolated(unsafe) private static var parts: [String: ChatParts] = [:]

    static func of(_ chat: String) -> ChatParts {
        self.lock.withLock {
            if let p = self.parts[chat] { return p }
            let p = ChatParts()
            self.parts[chat] = p
            return p
        }
    }

    static func existing(_ chat: String) -> ChatParts? { self.lock.withLock { self.parts[chat] } }
    static func drop(_ chat: String) { self.lock.withLock { self.parts[chat] = nil } }

    /// Registers the parts the surfaces draw for a chat by id.
    static func register(_ store: ChatSurfaceStore) {
        store.setPart("bar") { chat in
            let p = ChatParts.of(chat)
            return PromptChatBar(bar: p.bar, engine: p.engine)
        }
        store.setPart("gate") { chat in
            let p = ChatParts.of(chat)
            let shape = UIShape.rect(cornerRadius: Theme.current.radii.md)
            return CostGatePanel(store: p.gate)
                .padding(16)
                .frame(maxWidth: 620, alignment: .leading)
                .background(.card, in: shape)
                .border(.accent, width: 1, in: shape)
                .padding(Inset(vertical: 6, horizontal: 14))
                .frame(maxWidth: .infinity)
        }
    }

    /// Makes a widget's card: SwiftUI, in `MainWindowSwiftUI`; it reports its height to the host.
    @MainActor static var makeWidget: ((AppModel, ChatDocument, String, NativeViewHost) -> NSView)?
}

extension ChatMirror {
    // MARK: The parts

    func fillParts(_ chats: ChatsModel) {
        let doc = self.doc
        if doc.isPrompt { self.fillPromptBar(chats) }
        self.fillGate()
        self.attachWidgets()
    }

    /// The prompt chat's bar: its tries newest first, each with its verdict and buttons, the checklist, the spend.
    private func fillPromptBar(_ chats: ChatsModel) {
        let doc = self.doc
        let p = ChatParts.of(self.chat.id)
        let s = doc.promptShown
        let status = doc.isStreaming ? doc.promptRecord?.status ?? "" : ""
        put(p.bar, \.shown, !s.tries.isEmpty || !status.isEmpty)
        put(p.bar, \.title, s.tries.isEmpty ? "No tries yet" : "\(s.tries.count) \(s.tries.count == 1 ? "try" : "tries")")
        put(p.bar, \.status, status)
        put(p.bar, \.spent, "Drafts \(CostEstimate.format(s.gpuUSD))")
        let run = p.engine.run
        put(run, \.running, doc.isStreaming && !status.isEmpty)
        put(run, \.status, status.isEmpty ? (s.tries.isEmpty ? "Waiting" : "Done") : status)
        put(run, \.spent, "Spent \(CostEstimate.format(s.gpuUSD + s.llmUSD))")
        put(run, \.spentHelp, "Drafts \(CostEstimate.format(s.gpuUSD)) on the GPU, \(CostEstimate.format(s.llmUSD)) for the language model")
        put(run, \.hasChecklist, !s.checklist.isEmpty)
        p.engine.setChecklist(s.checklist, width: 600)
        var items: [(String, AnyObject)] = []
        var ids: [String] = []
        for t in s.tries.reversed() {
            let id = "try:\(t.n)"
            let item: EngineTryItem = p.engine.lists.item(id) ?? EngineTryItem(id: id)
            put(item, \.title, "Try \(t.n)")
            let v = s.verdict(t.n)
            put(item, \.verdict, v.map { $0.pass ? "pass" : "needsWork" } ?? "")
            put(item, \.detail, "\(t.model.title) · seed \(t.seed)" + (t.loras.isEmpty ? "" : " · \(t.loras.count) LoRA\(t.loras.count == 1 ? "" : "s")")
                + (t.costUSD.map { " · \(CostEstimate.format($0))" } ?? ""))
            put(item, \.issues, v?.issues ?? [])
            put(item, \.next, (v?.change ?? "").isEmpty ? "" : "Next: \(v!.change)")
            put(item, \.prompt, t.prompt)
            put(item, \.negative, t.negative)
            put(item, \.isVideo, t.model.isVideo)
            item.setShape(t.aspect.rawValue)
            if !item.hasImage {
                let url = URL(fileURLWithPath: t.file)
                let picture = t.model.isVideo ? ChatsModel.posterURL(url) : url
                if let image = NSImage(contentsOf: picture) {
                    item.image = image
                    item.hasImage = true
                }
            }
            var actions: [EngineTryButton] = []
            if let target = doc.promptTarget, chats.host.canUseEngineTry(in: doc), t.model == target.model {
                actions.append(EngineTryButton(title: "Use in Node"))
            }
            actions += [EngineTryButton(title: "Copy Prompt"), EngineTryButton(title: "Open as Workflow")]
            if !t.model.isVideo { actions.append(EngineTryButton(title: "Animate", disabled: doc.isStreaming)) }
            put(item, \.actions, actions)
            ids.append(id)
            items.append((id, item))
        }
        p.engine.lists.setList("tries", ids, items: items)
        p.engine.setActions(perform: { [weak self] action in self?.promptAction(action) })
    }

    private func promptAction(_ action: PromptEngineAction) {
        guard let chats = self.app?.chatsModel else { return }
        let doc = self.doc
        let tries = doc.promptShown.tries
        func attempt(_ id: String) -> EngineTry? { tries.first { "try:\($0.n)" == id } }
        switch action {
        case .openTry(let id):
            guard let t = attempt(id) else { return }
            self.bridge?.openViewer([URL(fileURLWithPath: t.file)], index: 0, titles: ["Try \(t.n)"])
        case .tryAction(let id, let title):
            guard let t = attempt(id) else { return }
            switch title {
            case "Use in Node":
                if let target = doc.promptTarget { chats.host.useEngineTry(t, in: target) }
            case "Copy Prompt":
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(t.prompt, forType: .string)
            case "Open as Workflow": chats.host.promptsModel.openEngineTry(t)
            case "Animate": chats.sendText(doc, "Animate try \(t.n)")
            default: break
            }
        case .copyPrompt, .openAsWorkflow, .use:
            break
        }
        self.scheduleMirror()
    }

    /// A prompt chat's cost card above the composer: Run starts the draft, Cancel declines it.
    private func fillGate() {
        let doc = self.doc
        guard let gate = doc.costGate else {
            if let p = ChatParts.existing(self.chat.id) { put(p.gate.gate, \.shown, false) }
            return
        }
        let p = ChatParts.of(self.chat.id)
        if p.gate.gate.title != gate.estimate.title || !p.gate.gate.shown {
            SheetsBridge.fill(p.gate.gate, with: gate)
        } else {
            SheetsBridge.readLines(p.gate.gate, of: gate)
        }
        p.gate.setActions(perform: { [weak doc] action in
            guard let doc, let gate = doc.costGate else { return }
            switch action {
            case .runGate:
                let plan = gate.estimate.plans.isEmpty ? nil : p.gate.gate.chosen
                if let plan { gate.choose(plan) }
                gate.run()
                doc.costGate = nil
            case .cancelGate:
                doc.costGate = nil
            default: break
            }
        })
    }

    /// One host per widget (`show_widget`), kept with the chat as it switches.
    private func attachWidgets() {
        guard let app = self.app, let make = ChatParts.makeWidget else { return }
        let doc = self.doc
        for t in doc.transcript.turns where t.role == .assistant {
            for call in t.toolCalls where call.name == "show_widget" {
                let name = "widget:" + call.id
                guard self.chat.host(name) == nil else { continue }
                let callID = call.id
                final class Box: @unchecked Sendable { weak var host: NativeViewHost? }
                let box = Box()
                nonisolated(unsafe) let docRef = doc
                nonisolated(unsafe) let appRef = app
                let host = NativeViewHost(label: "Widget", scrolling: .automatic, idealSize: CGSize(width: 600, height: 160)) {
                    MainActor.assumeIsolated {
                        guard let host = box.host else { return NSView() }
                        return make(appRef, docRef, callID, host)
                    }
                }
                box.host = host
                self.chat.setHost(name, host)
            }
        }
    }

    /// The macOS permission the `ui_*` tools lack, as a card above the composer.
    func uiAccessCard() -> ChatCardSpec? {
        guard let kind = self.doc.uiAccessNeeded else { return nil }
        let doc = self.doc
        let spec = ChatFacts.uiAccessCard(doc, kind)
        return ChatCardSpec(title: spec.title, lines: spec.lines, buttons: spec.buttons.enumerated().map { i, b in
            ChatButtonSpec(b.title, action: self.act("uiAccess:\(i)", b.action), style: b.prominent ? .prominent : .bordered, anchor: b.anchor)
        }, anchor: "ui-access-card")
    }
}
