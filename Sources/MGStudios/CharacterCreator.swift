import AppKit
import Foundation
import MetalGraphicsLib
import MGChat
import MGSurfaces
import ReactiveUI

/// New Character, step by step from option chips: who they are, their look, personality and habits, then their
/// profile photo (drawn from the look) and their voice. Surprise Me rolls the options; Write Details has the chat
/// model write their story. Photos and voices are made before the character is saved; Cancel removes them again.
@Component
public final class CharacterCreator: SingleChildElement {
    @Bindable let form: CharacterFormModel
    @Bindable let sheets: CharacterSheetsModel
    let store: CharactersStore
    @State var slot: [ModelsRowID] = [ModelsRowID("slot")]
    @State var steps: [ModelsRowID] = CharacterCreator.stepTitles.indices.map { ModelsRowID("step:\($0)") }

    public static let stepTitles = ["Basics", "Look", "Personality", "Habits", "Photo", "Voice"]

    public init(store: CharactersStore = .shared) {
        self.form = store.form
        self.sheets = store.sheets
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    VList(spacing: 0, items: self.slot) { _ in CharacterAvatar(avatar: self.form.avatar, size: 36) }
                    VStack(alignment: .leading, spacing: 1) {
                        Text(self.form.name.isEmpty ? "New Character" : self.form.name).font(Theme.current.typography.title3).lineLimit(1)
                        Text(self.form.stepTitle).font(Theme.current.typography.subheadline).foregroundColor(.secondaryLabel)
                    }
                    Spacer()
                    Button(action: { self.store.request(.surprise) }) {
                        HStack(spacing: 6) {
                            Image(nsImage: ChatIcons.symbol("dice")).renderingMode(.template)
                            Text("Surprise Me")
                        }
                    }
                    .buttonStyle(.bordered)
                    .disabled(self.form.writing)
                    .accessibilityLabel("Surprise Me")
                    .help("Pick a random name, age and options on every step (their text is cleared)")
                    Button(action: { self.store.request(.writeDetails) }) {
                        HStack(spacing: 6) {
                            Image(nsImage: ChatIcons.symbol("sparkles")).renderingMode(.template)
                            Text("Write Details")
                        }
                    }
                    .buttonStyle(.bordered)
                    .disabled(!self.form.canWrite)
                    .accessibilityLabel("Write Details")
                    .help(self.form.writeHelp)
                }
                if self.form.writing {
                    HStack(spacing: 8) {
                        AnimatedIcon(.spinner, trigger: .none, loop: true).foregroundColor(.secondaryLabel).iconSize(12)
                        Text("Writing their details… " + self.form.writingPhase)
                            .font(Theme.current.typography.footnote)
                            .foregroundColor(.secondaryLabel)
                            .lineLimit(1)
                        Spacer()
                        Button("Stop") { self.store.request(.stopWriting) }
                            .buttonStyle(.bordered)
                            .help("Stop writing (nothing is changed)")
                    }
                }
                if !self.form.writing && !self.form.writeNote.isEmpty {
                    Text(self.form.writeNote)
                        .font(Theme.current.typography.footnote)
                        .foregroundColor(self.form.writeFailed ? .destructive : .secondaryLabel)
                        .lineLimit(2)
                }
                HList(spacing: 6, items: self.steps) { step in CreatorStepTab(store: self.store, index: CreatorStepTab.index(step.id)) }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
            Divider()
            ZStack(alignment: .topLeading) {
                if self.form.step == 0 {
                    Form {
                        Section("Who they are", footer: "Every step is optional except the name; tap an option again to drop it.") {
                            TextField("Name", text: $form.name, prompt: "Name")
                            Stepper("Age: \(self.form.age)", value: $form.age, in: 18 ... 99).help("Characters are adults: 18 or older")
                            if self.form.customGender {
                                Picker("Gender", selection: $form.genderChoice) {
                                    Text("Woman").tag("woman")
                                    Text("Man").tag("man")
                                    Text("Non-binary").tag("non-binary")
                                    Text("Other").tag("other")
                                }
                                .pickerStyle(.segmented)
                                .help("Some look options depend on it")
                            } else {
                                Picker("Gender", selection: $form.genderChoice) {
                                    Text("Woman").tag("woman")
                                    Text("Man").tag("man")
                                    Text("Non-binary").tag("non-binary")
                                }
                                .pickerStyle(.segmented)
                                .help("Some look options depend on it")
                            }
                            VList(alignment: .leading, spacing: 0, items: self.slot) { _ in CharacterTraitList.make(self.store, "basics") }
                            VStack(alignment: .leading, spacing: 6) {
                                Text("Backstory").font(Theme.current.typography.body)
                                TextEditor(text: $form.backstory).lineWrapping(.soft).label("Backstory").frame(height: 52)
                            }
                        }
                    }
                }
                if self.form.step == 1 {
                    Form {
                        Section("Look", footer: "Their profile photo and every photo they send are drawn from this.") {
                            VList(alignment: .leading, spacing: 0, items: self.slot) { _ in CharacterTraitList.make(self.store, "look") }
                            VStack(alignment: .leading, spacing: 6) {
                                Text("More details").font(Theme.current.typography.body)
                                TextEditor(text: $form.look).lineWrapping(.soft).label("More details").frame(height: 52)
                            }
                        }
                    }
                }
                if self.form.step == 2 {
                    Form {
                        Section("Personality", footer: "Their first message opens a new chat with them. Leave it empty to start yourself.") {
                            VList(alignment: .leading, spacing: 0, items: self.slot) { _ in CharacterTraitList.make(self.store, "personality") }
                            VStack(alignment: .leading, spacing: 6) {
                                Text("More about them").font(Theme.current.typography.body)
                                TextEditor(text: $form.personality).lineWrapping(.soft).label("More about them").frame(height: 52)
                            }
                            VStack(alignment: .leading, spacing: 6) {
                                Text("Their first message").font(Theme.current.typography.body)
                                TextEditor(text: $form.greeting).lineWrapping(.soft).label("Their first message").frame(height: 52)
                            }
                        }
                    }
                }
                if self.form.step == 3 {
                    Form {
                        Section("Habits and interests") {
                            VList(alignment: .leading, spacing: 0, items: self.slot) { _ in CharacterTraitList.make(self.store, "habits") }
                            VStack(alignment: .leading, spacing: 6) {
                                Text("Things they love").font(Theme.current.typography.body)
                                TextEditor(text: $form.likes).lineWrapping(.soft).label("Things they love").frame(height: 52)
                            }
                        }
                    }
                }
                if self.form.step == 4 {
                    Form {
                        Section("Drawn as") {
                            Picker("Style", selection: $form.style) {
                                Text("Photoreal").tag("photoreal")
                                Text("Anime").tag("anime")
                            }
                            .pickerStyle(.segmented)
                            .help("Photoreal looks like a camera picture; anime like a drawing")
                            Picker("Image model", selection: $form.family) {
                                Text("SDXL").tag("sdxl")
                                Text("Chroma").tag("chroma")
                                Text("MiniMax").tag("minimax")
                            }
                            .pickerStyle(.segmented)
                            .help("SDXL is quick and keeps the face closely; Chroma follows descriptions more closely and costs about 10× more; MiniMax is the most detailed and realistic, on an H200")
                            if !self.form.fullLook.isEmpty {
                                Text("From their look: " + self.form.fullLook)
                                    .font(Theme.current.typography.footnote)
                                    .foregroundColor(.secondaryLabel)
                            }
                        }
                        Section("Profile photo", footer: self.form.photosFooter) {
                            VList(alignment: .leading, spacing: 0, items: self.slot) { _ in CharacterPhotoRows(store: self.store, thumbSize: 132) }
                        }
                    }
                }
                if self.form.step == 5 {
                    Form {
                        Section("Voice", footer: self.form.voiceFooter) {
                            VList(alignment: .leading, spacing: 0, items: self.slot) { _ in CharacterVoiceRows(store: self.store) }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            VStack(alignment: .leading, spacing: 10) {
                if self.form.showProblems && !self.form.problems.isEmpty {
                    Text(self.form.problems).font(Theme.current.typography.footnote).foregroundColor(.destructive)
                }
                HStack(spacing: 8) {
                    Button("Cancel") { self.store.request(.cancelEdit) }
                        .buttonStyle(.bordered)
                        .help("Close without making the character (photos and voices made here are removed)")
                    Spacer()
                    if self.form.step > 0 {
                        Button("Back") { self.store.request(.back) }
                            .buttonStyle(.bordered)
                            .help("The previous step")
                    }
                    if self.form.isLast {
                        Button("Create") { self.store.request(.save(chat: false)) }
                            .buttonStyle(.bordered)
                            .disabled(!self.form.canSave)
                            .help("Save the character")
                        Button("Create & Chat") { self.store.request(.save(chat: true)) }
                            .buttonStyle(.borderedProminent)
                            .disabled(!self.form.canSave)
                            .help("Save the character, then open a chat with them")
                    } else {
                        if self.form.nextProminent {
                            Button(self.form.nextTitle) { self.store.request(.next) }
                                .buttonStyle(.borderedProminent)
                                .disabled(!self.form.canSave)
                                .help(self.form.canSave ? "The next step" : "Give them a name first")
                        } else {
                            Button(self.form.nextTitle) { self.store.request(.next) }
                                .buttonStyle(.bordered)
                                .disabled(!self.form.canSave)
                                .help(self.form.canSave ? "The next step" : "Give them a name first")
                        }
                    }
                }
            }
            .padding(14)
        }
        .frame(width: 640, height: 660)
        .alert(self.sheets.alertTitle, isPresented: $sheets.alertShown) {
            CharacterEditor.alertButtons(self.store)
        } message: {
            Text(self.sheets.alertMessage)
        }
    }
}

/// A step of the creator's bar: its bar (accent up to the step shown) and title; a click goes to it.
@Component
public final class CreatorStepTab: SingleChildElement {
    @Bindable let form: CharacterFormModel
    let store: CharactersStore
    let index: Int

    public init(store: CharactersStore, index: Int) {
        self.form = store.form
        self.store = store
        self.index = index
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        Button(action: self.go) {
            VStack(spacing: 4) {
                EmptyElement()
                    .frame(width: 92, height: 4)
                    .background(self.form.step >= self.index ? .accent : .fill, in: .capsule)
                Text(CreatorStepTab.title(self.index))
                    .font(Theme.current.typography.footnote)
                    .foregroundColor(self.form.step == self.index ? .label : .secondaryLabel)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(CreatorStepTab.title(self.index))
        .help("Go to " + CreatorStepTab.title(self.index))
    }

    static func title(_ index: Int) -> String {
        CharacterCreator.stepTitles.indices.contains(index) ? CharacterCreator.stepTitles[index] : ""
    }

    static func index(_ id: String) -> Int { Int(id.dropFirst(5)) ?? 0 }

    func go() { self.store.request(.step(self.index)) }
}
