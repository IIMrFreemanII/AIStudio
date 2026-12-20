import AppKit
import Foundation
import MetalGraphicsLib
import MGChat
import MGSurfaces
import ReactiveUI

/// Builds a prompt from choices: the model to write for, the subject (a person with the character creator's look
/// options, or anything), what happens and where, then chips for medium, shot, camera, light, time, mood, colour,
/// composition and (video) camera moves and sound. The right side shows the prompt and negative as that model reads
/// best, live, and a preview draws it. In the Prompt Builder window it ends in Refine in Chat; as the sheet for one
/// node, in Use in Node, with Engine Chat… and Cancel above.
@Component
public final class PromptBuilderPanel: SingleChildElement {
    @Bindable let form: PromptBuilderFormModel
    let store: PromptBuilderStore
    @State var slot: [ModelsRowID] = [ModelsRowID("slot")]

    /// The output column's width, as the SwiftUI builder had it.
    public static let outputWidth: Float = 400

    public init(store: PromptBuilderStore) {
        self.form = store.form
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 0) {
            if self.form.inSheet {
                HStack(spacing: 8) {
                    Text("Prompt Builder").font(Theme.current.typography.headline)
                    Spacer()
                    Button(action: self.engineChat) {
                        HStack(spacing: 6) {
                            Image(nsImage: ChatIcons.symbol("wand.and.stars")).renderingMode(.template).foregroundColor(.label)
                            Text("Engine Chat…")
                        }
                    }
                    .buttonStyle(.bordered)
                    .accessibilityLabel("Engine Chat…")
                    .help("A prompt chat beside the graph: an agent writes, drafts and checks the prompt for this node")
                    .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) },
                                      action: self.engineChatPlaced)
                    Button("Cancel") { self.store.request(.close) }
                        .buttonStyle(.bordered)
                        .help("Close without writing into the node")
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                Divider()
            }
            HStack(alignment: .top, spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        // Model and subject
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Model and subject").font(Theme.current.typography.headline)
                            LabeledContent("Start from") {
                                Menu(self.form.characterTitle, items: self.characterItems)
                                    .help("Fills the look from a saved character; the preview then uses their face. Changes here don't change the character.")
                            }
                            if self.form.lockedModel {
                                Text("Writing for \(self.form.modelTitle)").font(Theme.current.typography.callout).foregroundColor(.secondaryLabel)
                            } else {
                                LabeledContent("Write for") {
                                    Menu(self.form.modelTitle, items: self.modelItems)
                                        .help("The model the prompt is written for: each reads prompts its own way")
                                }
                            }
                            Toggle("A person", isOn: $form.isPerson)
                            if self.form.isPerson {
                                HStack(spacing: 12) {
                                    Picker("", selection: $form.gender) {
                                        Text("Woman").tag("woman")
                                        Text("Man").tag("man")
                                        Text("Person").tag("person")
                                    }
                                    .pickerStyle(.segmented)
                                    .frame(width: 200)
                                    Stepper("\(self.form.age) years old", value: $form.age, in: 18 ... 90)
                                        .help("Adults only: \(self.form.minimumAge) or older")
                                }
                            }
                            TextField("", text: $form.subject, prompt: self.form.subjectPrompt)
                            if self.form.isPerson && self.form.takesFaceReference {
                                Toggle("The reference picture (<Picture 1>) is their face", isOn: $form.faceReference)
                            }
                        }
                        if self.form.lorasShown {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("LoRAs").font(Theme.current.typography.headline)
                                VList(alignment: .leading, spacing: 0, items: self.slot) { _ in
                                    CharacterRows(store: self.store.lists, list: "loras") { id in PromptBuilderPanel.loraRow(self.store, id) }
                                }
                                HStack(spacing: 10) {
                                    Button("Add LoRA") { self.store.request(.addLoRA) }
                                        .buttonStyle(.bordered)
                                        .disabled(!self.form.canAddLoRA)
                                        .help(self.form.addLoRAHelp)
                                        .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) },
                                                          action: self.addLoRAPlaced)
                                    Text(self.form.noLoRAsNote).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
                                    Spacer()
                                }
                            }
                        }
                        if self.form.isPerson {
                            VStack(alignment: .leading, spacing: 6) {
                                Button(action: self.toggleLook) {
                                    HStack(spacing: 6) {
                                        if self.form.lookOpen {
                                            Image(icon: .chevronDown).foregroundColor(.secondaryLabel).frame(width: 10, height: 10)
                                        } else {
                                            Image(icon: .chevronRight).foregroundColor(.secondaryLabel).frame(width: 10, height: 10)
                                        }
                                        Text("Look").font(Theme.current.typography.headline)
                                        Text(self.form.lookPicked).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
                                    }
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Look")
                                .help(self.form.lookOpen ? "Fold the look options" : "Show the character creator's look options")
                                if self.form.lookOpen {
                                    VList(alignment: .leading, spacing: 0, items: self.slot) { _ in
                                        CharacterTraitList.make(self.store.lists, "look")
                                    }
                                }
                            }
                        }
                        // What happens and where
                        VStack(alignment: .leading, spacing: 10) {
                            Text("What happens and where").font(Theme.current.typography.headline)
                            TextField("", text: $form.action, prompt: self.form.actionPrompt)
                            TextField("", text: $form.place, prompt: "Place (or pick one below)")
                            VList(alignment: .leading, spacing: 0, items: self.slot) { _ in
                                CharacterRows(store: self.store.lists, list: "places") { id in PromptBuilderPanel.group(self.store, id) }
                            }
                        }
                        VList(alignment: .leading, spacing: 0, items: self.slot) { _ in
                            CharacterRows(store: self.store.lists, list: "groups") { id in PromptBuilderPanel.group(self.store, id) }
                        }
                        // Extras
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Extras").font(Theme.current.typography.headline)
                            if self.form.drawsText {
                                TextField("", text: $form.text, prompt: "Exact text in the picture (a sign, a title)")
                            }
                            if self.form.takesTriggerWords {
                                TextField("", text: $form.triggerWords, prompt: self.form.triggerPrompt)
                            }
                            TextField("", text: $form.avoid, prompt: self.form.avoidPrompt)
                            Button("Clear All") { self.store.request(.clearAll) }
                                .buttonStyle(.bordered)
                                .help("Start over: every choice, field and LoRA goes (the model stays)")
                        }
                    }
                    .padding(20)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onGeometryChange(for: Float.self, of: { $0.size.x }, action: self.columnPlaced)
                EmptyElement()
                    .frame(width: 0.5)
                    .frame(maxHeight: .infinity)
                    .background(.separator)
                ScrollView {
                    VList(alignment: .leading, spacing: 0, items: self.slot) { _ in PromptBuilderOutput(store: self.store) }
                }
                .frame(width: PromptBuilderPanel.outputWidth)
                .frame(maxHeight: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.windowBackground)
    }

    func engineChat() { self.store.request(.engineChat) }
    func toggleLook() { self.store.request(.toggleLook) }
    func engineChatPlaced(_ frame: SIMD4<Float>) { if frame != self.form.engineChatFrame { self.form.engineChatFrame = frame } }
    func addLoRAPlaced(_ frame: SIMD4<Float>) { if frame != self.form.addLoRAFrame { self.form.addLoRAFrame = frame } }
    func columnPlaced(_ width: Float) { if width != self.form.columnWidth { self.form.columnWidth = width } }

    /// "No character", the saved characters, and a deleted one still linked.
    func characterItems() -> [UIElement] {
        let store = self.store
        return self.form.characterChoices.map { c in MenuItem(c.title, checked: c.checked) { store.request(.setCharacter(c.id)) } }
    }

    func modelItems() -> [UIElement] {
        let store = self.store
        return self.form.modelChoices.map { c in MenuItem(c.title, checked: c.checked) { store.request(.setModel(c.id)) } }
    }

    static func loraRow(_ store: PromptBuilderStore, _ id: String) -> UIElement {
        guard let item: BuilderLoRAItem = store.lists.item(id) else { return EmptyElement() }
        return BuilderLoRARow(store: store, item: item)
    }

    static func group(_ store: PromptBuilderStore, _ id: String) -> UIElement {
        guard let item: TraitEntryItem = store.lists.item(id) else { return EmptyElement() }
        return ChoiceGroupView(store: store, item: item)
    }
}

/// One catalog group: its title (and "up to 2"), its chips row by row. The place group has no title: its chips fill
/// the Place field.
@Component
public final class ChoiceGroupView: SingleChildElement {
    @Bindable let item: TraitEntryItem
    let store: PromptBuilderStore
    @State var rows: [ModelsRowID]

    public init(store: PromptBuilderStore, item: TraitEntryItem) {
        self.item = item
        self.store = store
        self.rows = item.chipRows.map { ModelsRowID("chips:" + $0.joined(separator: "|")) }
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 6) {
            if !self.item.title.isEmpty {
                HStack(spacing: 6) {
                    Text(self.item.title).font(Theme.current.typography.body)
                    Text(self.item.detail).font(Theme.current.typography.footnote).foregroundColor(.tertiaryLabel)
                }
            }
            VList(alignment: .leading, spacing: 6, items: self.rows) { row in
                CharacterCellRow(cells: CharacterCellRow.cells(of: row.id), spacing: 6) { id in ChoiceGroupView.chip(self.store, id) }
            }
        }
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    static func chip(_ store: PromptBuilderStore, _ id: String) -> UIElement {
        guard let item: TraitChipItem = store.lists.item(id) else { return EmptyElement() }
        return BuilderChoiceChip(store: store, item: item)
    }
}

/// A choice: tap to pick, tap again to drop. Picked, it is on the accent; its tooltip is the words it adds.
@Component
public final class BuilderChoiceChip: SingleChildElement {
    @Bindable let item: TraitChipItem
    let store: PromptBuilderStore

    public init(store: PromptBuilderStore, item: TraitChipItem) {
        self.item = item
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        Button(action: self.toggle) {
            Text(self.item.label)
                .font(Theme.current.typography.subheadline)
                .foregroundColor(self.item.picked ? .accentForeground : .label)
                .lineLimit(1)
                .padding(.horizontal, 10)
                .frame(height: TraitChip.chipHeight)
                .background(self.item.picked ? .accent : .fill, in: .capsule)
                .border(self.item.picked ? .accent : .border, width: 0.5, in: .capsule)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(self.item.label)
        .help(self.item.help)
    }

    /// The place group's chips fill the Place field; the others pick.
    func toggle() {
        if self.item.category == "place" {
            self.store.request(.pickPlace(self.item.option))
        } else {
            self.store.request(.toggleChoice(self.item.category + "/" + self.item.option))
        }
    }
}

/// One of the draft's LoRAs: which (a menu of the family's), how strongly, Remove, and the trigger words it adds.
@Component
public final class BuilderLoRARow: SingleChildElement {
    @Bindable let item: BuilderLoRAItem
    @Bindable let form: PromptBuilderFormModel
    let store: PromptBuilderStore

    public init(store: PromptBuilderStore, item: BuilderLoRAItem) {
        self.item = item
        self.form = store.form
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                Menu(self.item.title, items: self.choices).help(self.item.help)
                Slider("", value: $item.strength, in: -1 ... 2, step: 0.05)
                    .accessibilityLabel("Strength")
                    .frame(width: 110)
                    .help("How strongly it shapes the picture, −1 to 2. Around 0.6–0.8 keeps the prompt in charge")
                Text(self.item.strengthText).foregroundColor(.secondaryLabel).lineLimit(1).frame(width: 48, alignment: .trailing)
                Spacer()
                Button(action: self.remove) { Image(nsImage: ChatIcons.symbol("trash")).renderingMode(.template) }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Remove LoRA")
                    .help("Remove this LoRA")
            }
            if !self.item.adds.isEmpty {
                Text(self.item.adds).font(Theme.current.typography.footnote).foregroundColor(.tertiaryLabel).lineLimit(2)
            }
        }
        .padding(.bottom, 6)
    }

    func choices() -> [UIElement] {
        let store = self.store, index = self.item.index, current = self.item.id
        return self.form.loraChoices.map { c in
            MenuItem(c.title, checked: c.id == current) { store.request(.setLoRA(index, c.id)) }
        }
    }

    func remove() { self.store.request(.removeLoRA(self.item.index)) }
}

/// The right column: the model and how it reads a prompt, the prompt and negative written for it, Copy, Use in Node
/// (the sheet) or Refine in Chat (the window), then the preview.
@Component
public final class PromptBuilderOutput: SingleChildElement {
    @Bindable let form: PromptBuilderFormModel
    let store: PromptBuilderStore
    @State var slot: [ModelsRowID] = [ModelsRowID("slot")]

    public init(store: PromptBuilderStore) {
        self.form = store.form
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 12) {
            Text(self.form.modelTitle).font(Theme.current.typography.headline)
            Text(self.form.howItReads).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
            if !self.form.problem.isEmpty {
                Text(self.form.problem).font(Theme.current.typography.callout).foregroundColor(.destructive)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Prompt").font(Theme.current.typography.callout).foregroundColor(.secondaryLabel)
                TextEditor(text: $form.prompt).editable(false).lineWrapping(.soft).label("Prompt").frame(height: 200)
            }
            if self.form.takesNegative {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Negative").font(Theme.current.typography.callout).foregroundColor(.secondaryLabel)
                    TextEditor(text: $form.negative).editable(false).lineWrapping(.soft).label("Negative").frame(height: 80)
                }
            }
            if !self.form.tokensLine.isEmpty {
                Text(self.form.tokensLine).font(Theme.current.typography.footnote).foregroundColor(self.form.tokensOver ? .warning : .tertiaryLabel)
            }
            HStack(spacing: 8) {
                Button(self.form.copied == "prompt" ? "Copied" : "Copy Prompt") { self.store.request(.copyPrompt) }
                    .buttonStyle(.bordered)
                    .disabled(!self.form.canUse)
                    .accessibilityLabel("Copy Prompt")
                    .help("Copy the prompt")
                if self.form.takesNegative {
                    Button(self.form.copied == "negative" ? "Copied" : "Copy Negative") { self.store.request(.copyNegative) }
                        .buttonStyle(.bordered)
                        .disabled(self.form.negative.isEmpty)
                        .accessibilityLabel("Copy Negative")
                        .help("Copy the negative prompt")
                }
                Spacer()
            }
            HStack(spacing: 8) {
                Spacer()
                if self.form.inSheet {
                    Button(self.form.useTitle) { self.store.request(.use) }
                        .buttonStyle(.borderedProminent)
                        .disabled(!self.form.canUse)
                        .help("Write the prompt (and the negative, and the LoRAs) into the node, as one undo step")
                } else {
                    Button(action: self.refine) {
                        HStack(spacing: 6) {
                            Image(nsImage: ChatIcons.symbol("wand.and.stars")).renderingMode(.template).foregroundColor(.label)
                            Text("Refine in Chat")
                        }
                    }
                    .buttonStyle(.bordered)
                    .disabled(!self.form.canUse)
                    .accessibilityLabel("Refine in Chat")
                    .help("A prompt chat with this prompt, model, character and shape: tell the engine what to change, and it drafts, checks and fixes it (a cost card before each draft)")
                    .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) },
                                      action: self.refinePlaced)
                }
            }
            Divider()
            VList(alignment: .leading, spacing: 0, items: self.slot) { _ in PromptPreviewSection(store: self.store) }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    func refine() { self.store.request(.refine) }
    func refinePlaced(_ frame: SIMD4<Float>) { if frame != self.form.refineFrame { self.form.refineFrame = frame } }
}

/// The preview: draws the written prompt on the first GPU server and keeps the newest pictures, each with the choices
/// that made it, to compare two side by side.
@Component
public final class PromptPreviewSection: SingleChildElement {
    @Bindable let form: PromptBuilderFormModel
    let store: PromptBuilderStore
    @State var slot: [ModelsRowID] = [ModelsRowID("slot")]

    public static let thumbSize: Float = 52

    public init(store: PromptBuilderStore) {
        self.form = store.form
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 10) {
            Text("Preview").font(Theme.current.typography.headline)
            if self.form.canDraw {
                if !self.form.previewNote.isEmpty {
                    Text(self.form.previewNote).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
                }
                HStack(spacing: 8) {
                    Picker("", selection: $form.aspect) {
                        Text("Portrait").tag("portrait")
                        Text("Square").tag("square")
                        Text("Landscape").tag("landscape")
                    }
                    .pickerStyle(.segmented)
                    Button(action: self.newSeed) { Image(nsImage: ChatIcons.symbol("dice")).renderingMode(.template).foregroundColor(.label) }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("New Seed")
                        .help(self.form.seedHelp)
                    Spacer()
                }
                HStack(spacing: 12) {
                    Toggle("Keep seed", isOn: $form.keepSeed)
                        .help("The same seed every time, so a changed option shows only its own effect")
                    if self.form.fastShown {
                        Toggle("Fast", isOn: $form.fast)
                            .help("The model's fast mode (Chroma Flash, SD 3.5 Turbo, Qwen-Image Lightning) even with a negative: much cheaper, but the negative is ignored. Off: in full when there is a negative")
                            .onGeometryChange(for: SIMD4<Float>.self, of: { SIMD4($0.origin.x, $0.origin.y, $0.size.x, $0.size.y) },
                                              action: self.fastPlaced)
                    }
                    Spacer()
                }
                if self.form.fineTuneShown {
                    LabeledContent("Fine-tune") {
                        Menu(self.form.fineTuneTitle, items: self.fineTuneItems)
                            .help("A fine-tune of the model from the Models library, or its base")
                    }
                }
                HStack(spacing: 8) {
                    if self.form.running {
                        Button("Stop") { self.store.request(.stopPreview) }
                            .buttonStyle(.bordered)
                            .help("Stop the preview")
                        AnimatedIcon(.spinner, trigger: .none, loop: true).foregroundColor(.secondaryLabel).iconSize(12)
                    } else {
                        Button("Preview") { self.store.request(.preview) }
                            .buttonStyle(.borderedProminent)
                            .disabled(!self.form.canPreview)
                            .help("Draw the prompt on the first GPU server")
                    }
                    Text(self.form.statusLine).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel).lineLimit(1)
                    Spacer()
                }
            } else {
                Text("Preview draws stills: pick an image model.").font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
            }
            if !self.form.previewError.isEmpty {
                Text(self.form.previewError).font(Theme.current.typography.callout).foregroundColor(.destructive)
            }
            if self.form.comparing {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .top, spacing: 6) {
                        VStack(spacing: 2) {
                            Image(nsImage: self.form.beforeImage).resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight: 280)
                            Text("Before").font(Theme.current.typography.footnote).foregroundColor(.tertiaryLabel)
                        }
                        VStack(spacing: 2) {
                            Image(nsImage: self.form.afterImage).resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight: 280)
                            Text("After").font(Theme.current.typography.footnote).foregroundColor(.tertiaryLabel)
                        }
                    }
                    Text(self.form.changesLine).font(Theme.current.typography.footnote).foregroundColor(.secondaryLabel)
                    HStack(spacing: 8) {
                        Spacer()
                        Button("Done") { self.store.request(.endCompare) }
                            .buttonStyle(.bordered)
                            .help("Back to one picture")
                    }
                }
            } else {
                if self.form.hasShot {
                    VStack(alignment: .leading, spacing: 6) {
                        Image(nsImage: self.form.shotImage)
                            .resizable()
                            .scaledToFit()
                            .frame(maxWidth: .infinity, maxHeight: 420)
                            .clipShape(.rect(cornerRadius: Theme.current.radii.md))
                            .onTapGesture(count: 2, perform: self.openShown)
                            .help(self.form.shotPrompt)
                            .contextMenu(self.shownMenu)
                        Text(self.form.shotCaption).font(Theme.current.typography.footnote).foregroundColor(.tertiaryLabel).lineLimit(1)
                        HStack(spacing: 8) {
                            Spacer()
                            if self.form.canCompare {
                                Button("Compare") { self.store.request(.compare) }
                                    .buttonStyle(.bordered)
                                    .help("This picture beside the one before it, with what changed")
                            }
                            Button("Use These Choices") { self.store.request(.useShot("")) }
                                .buttonStyle(.bordered)
                                .help("Sets the builder back to the choices this picture was made with")
                        }
                    }
                }
            }
            if self.form.hasShots {
                ScrollView(.horizontal) {
                    VList(alignment: .leading, spacing: 0, items: self.slot) { _ in
                        CharacterRowsAcross(store: self.store.lists, list: "shots", spacing: 6) { id in PromptPreviewSection.thumb(self.store, id) }
                    }
                    .padding(.vertical, 2)
                }
                .frame(maxWidth: .infinity, minHeight: PromptPreviewSection.thumbSize + 6, maxHeight: PromptPreviewSection.thumbSize + 6)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    func newSeed() { self.store.request(.newSeed) }
    func openShown() { self.store.request(.openShot("")) }
    func fastPlaced(_ frame: SIMD4<Float>) { if frame != self.form.fastFrame { self.form.fastFrame = frame } }

    func fineTuneItems() -> [UIElement] {
        let store = self.store
        return self.form.fineTuneChoices.map { c in MenuItem(c.title, checked: c.checked) { store.request(.setFineTune(c.id)) } }
    }

    /// The picture shown: "" names it.
    func shownMenu() -> [UIElement] { PromptPreviewSection.menu(self.store, "") }

    /// A preview's menu: by its id, or "" for the one shown.
    static func menu(_ store: PromptBuilderStore, _ id: String) -> [UIElement] {
        [
            MenuItem("Open") { store.request(.openShot(id)) },
            MenuItem("Reveal in Finder") { store.request(.revealShot(id)) },
            MenuItem("Copy Image") { store.request(.copyShotImage(id)) },
            MenuItem("Copy Prompt") { store.request(.copyShotPrompt(id)) },
            MenuItem("Use These Choices") { store.request(.useShot(id)) },
            MenuSeparator(),
            MenuItem("Delete") { store.request(.deleteShot(id)) },
        ]
    }

    static func thumb(_ store: PromptBuilderStore, _ id: String) -> UIElement {
        guard let item: PreviewShotItem = store.lists.item(id) else { return EmptyElement() }
        return PreviewShotThumb(store: store, item: item)
    }
}

/// A preview in the strip: a click shows it, its menu opens, copies, restores or deletes it.
@Component
public final class PreviewShotThumb: SingleChildElement {
    @Bindable let item: PreviewShotItem
    let store: PromptBuilderStore

    public init(store: PromptBuilderStore, item: PreviewShotItem) {
        self.item = item
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        Button(action: self.show) {
            ZStack {
                if self.item.hasImage {
                    Image(nsImage: self.item.image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: PromptPreviewSection.thumbSize, height: PromptPreviewSection.thumbSize)
                }
            }
            .frame(width: PromptPreviewSection.thumbSize, height: PromptPreviewSection.thumbSize)
            .background(.fill)
            .clipShape(.rect(cornerRadius: Theme.current.radii.sm))
            .border(self.item.selected ? .accent : .border, width: self.item.selected ? 2 : 0.5, in: .rect(cornerRadius: Theme.current.radii.sm))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Preview " + self.item.id)
        .help(self.item.prompt)
        .contextMenu(self.menuItems)
    }

    func show() { self.store.request(.showShot(self.item.id)) }
    func menuItems() -> [UIElement] { PromptPreviewSection.menu(self.store, self.item.id) }
}

/// The main window's Prompt Builder sheet, presented by its tree (`MainWindowStore.addSheetHost`).
@Component
public final class PromptBuilderSheetHost: SingleChildElement {
    @Bindable let form: PromptBuilderFormModel
    let store: PromptBuilderStore

    /// The sheet's size, as the SwiftUI one had it.
    public static let size = SIMD2<Float>(960, 760)

    public init(store: PromptBuilderStore = .sheet) {
        self.form = store.form
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        EmptyElement()
            .frame(width: 1, height: 1)
            .sheet(isPresented: $form.sheetShown) { PromptBuilderSheet(store: self.store) }
    }
}

/// The sheet for one node: the builder at the SwiftUI sheet's size.
@Component
public final class PromptBuilderSheet: SingleChildElement {
    let store: PromptBuilderStore
    @State var slot: [ModelsRowID] = [ModelsRowID("slot")]

    public init(store: PromptBuilderStore = .sheet) {
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VList(spacing: 0, items: self.slot) { _ in PromptBuilderPanel(store: self.store) }
            .frame(width: PromptBuilderSheetHost.size.x, height: PromptBuilderSheetHost.size.y)
    }
}
