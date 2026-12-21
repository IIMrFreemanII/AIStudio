import AppKit
import Foundation
import MetalGraphicsLib
import MGChat
import MGSurfaces
import ReactiveUI

/// What a prompt chat's bar shows folded: how many tries, what the engine does now, and what the drafts cost.
@Model
public final class PromptChatBarModel {
    /// Something to show: tries, or a run's status.
    public var shown: Bool = false
    public var open: Bool = false
    /// "3 tries", "No tries yet".
    public var title: String = ""
    public var status: String = ""
    /// "Drafts $0.07".
    public var spent: String = ""

    public init() {}
}

/// A prompt chat's record at the top of the chat (docs/metalgraphics-migration-plan.md, phase 5.4): folded, what is
/// happening, the tries and the drafts' spend; open, the checklist and every try with its verdict and buttons
/// (`PromptEngineRunView`). The app's bridge fills both models from the chat's record.
@Component
public final class PromptChatBar: SingleChildElement {
    @Bindable let bar: PromptChatBarModel
    let engine: PromptEngineStore
    @State var slot: [ModelsRowID] = [ModelsRowID("slot")]

    public init(bar: PromptChatBarModel, engine: PromptEngineStore) {
        self.bar = bar
        self.engine = engine
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 0) {
            if self.bar.shown {
                Button(action: self.toggle) {
                    HStack(spacing: 8) {
                        if self.bar.open {
                            Image(icon: .chevronDown).foregroundColor(.secondaryLabel)
                        } else {
                            Image(icon: .chevronRight).foregroundColor(.secondaryLabel)
                        }
                        Image(nsImage: ChatIcons.symbol("wand.and.stars")).renderingMode(.template).foregroundColor(.accent)
                        Text(self.bar.title).font(Theme.current.typography.callout)
                        Text(self.bar.status).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel).lineLimit(1)
                        Spacer()
                        Text(self.bar.spent).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
                    }
                    .padding(.horizontal, 14)
                    .frame(maxWidth: .infinity, minHeight: 32, maxHeight: 32)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Prompt Chat Record")
                .help("The tries and what they cost (the language model's cost is in the header)")
                if self.bar.open {
                    ScrollView {
                        VList(alignment: .leading, spacing: 0, items: self.slot) { _ in PromptEngineRunView(store: self.engine) }
                            .padding(.horizontal, 14)
                            .padding(.bottom, 10)
                    }
                    .frame(maxWidth: .infinity, maxHeight: 380)
                }
                Divider()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    func toggle() { self.bar.open.toggle() }
}
