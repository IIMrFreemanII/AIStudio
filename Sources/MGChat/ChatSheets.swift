import AppKit
import Foundation
import MetalGraphicsLib
import MGSurfaces
import ReactiveUI

/// A memory the agent keeps: its name, type and one-line description.
public struct ChatMemoryEntry: Equatable, Sendable {
    public var name: String = ""
    public var type: String = ""
    public var description: String = ""
    public init(name: String, type: String, description: String) {
        self.name = name
        self.type = type
        self.description = description
    }
}

/// A scheduled prompt: what it sends, its repeat and next run, and whether it is on.
public struct ChatScheduleRow: Equatable, Sendable {
    public var id: String = ""
    public var prompt: String = ""
    public var line: String = ""
    public var enabled: Bool = true
    /// Its chat is gone: it can only be deleted.
    public var orphaned: Bool = false
    public init() {}
}

/// The chat's sheets over the main window (docs/metalgraphics-migration-plan.md, phase 5.5): a coding chat's Create
/// Pull Request, and an agent chat's Memory (`/memory`) and Scheduled Prompts (`/schedule`). For the chat named
/// `chat`; the app's bridge fills it and does what the sheets ask (`ChatAction.invoke` "sheet/…", `.field`).
@Model
public final class ChatSheetsModel {
    public static let shared = ChatSheetsModel()

    /// The chat the sheets are for.
    public var chat: String = ""

    // Create Pull Request
    public var prShown: Bool = false
    public var prTitle: SideText = SideText()
    public var prBody: SideText = SideText()
    public var prBase: SideText = SideText()
    public var prDraft: Bool = false
    /// "Drafting with <model>…" while the model writes the title and description; "" otherwise.
    public var prDrafting: String = ""
    public var prError: String = ""
    public var prCanCreate: Bool = false

    // Memory
    public var memoryShown: Bool = false
    public var memoryScope: String = ""
    public var memoryEntries: [ChatMemoryEntry] = []
    public var memorySelected: String = ""
    public var memoryDescription: SideText = SideText()
    public var memoryBody: SideText = SideText()
    public var memoryDirty: Bool = false
    public var memoryConfirm: Bool = false

    // Scheduled prompts
    public var scheduleShown: Bool = false
    public var scheduleTitle: String = ""
    public var schedules: [ChatScheduleRow] = []
    public var schedulePrompt: SideText = SideText()
    public var scheduleDaily: Bool = false
    public var scheduleMinutes: Int = 30
    public var scheduleTime: Date = Calendar.current.date(bySettingHour: 9, minute: 0, second: 0, of: Date()) ?? Date()

    public init() {}
}

/// Presents the chat's sheets from a corner of the main window (`MainWindowStore.addSheetHost`).
@Component
public final class ChatSheets: SingleChildElement {
    @Bindable let sheets: ChatSheetsModel
    let store: ChatSurfaceStore

    public init(store: ChatSurfaceStore = .shared, sheets: ChatSheetsModel = .shared) {
        self.sheets = sheets
        self.store = store
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        EmptyElement()
            .frame(width: 1, height: 1)
            .sheet(isPresented: $sheets.prShown) { ChatPRSheet(sheets: self.sheets, store: self.store) }
            .sheet(isPresented: $sheets.memoryShown) { ChatMemorySheet(sheets: self.sheets, store: self.store) }
            .sheet(isPresented: $sheets.scheduleShown) { ChatScheduleSheet(sheets: self.sheets, store: self.store) }
    }
}

/// A sheet's content, made again in parts as the model changes.
class ChatSheetView: SingleChildElement {
    let sheets: ChatSheetsModel
    let store: ChatSurfaceStore
    weak var context: UIContext?

    init(sheets: ChatSheetsModel, store: ChatSurfaceStore) {
        self.sheets = sheets
        self.store = store
        super.init()
    }

    override func mount(_ context: UIContext) {
        self.context = context
        self.sheets.__observers(named: "*").add(self, token: 0)
    }

    override func onMount(_ context: UIContext) { self.refresh(context) }

    override func unmount(_ context: UIContext) {
        self.sheets.__observers(named: "*").remove(self)
        self.context = nil
    }

    override func __modelDidChange(_ token: Int, _ animated: Bool) {
        guard let context = self.context else { return }
        self.refresh(context)
    }

    func refresh(_ context: UIContext) {}

    func ask(_ action: String) { self.store.request(.invoke(self.sheets.chat, action)) }
    func report(_ field: String, _ text: String) { self.store.request(.field(self.sheets.chat, field, text)) }

    static func label(_ text: String) -> UIElement {
        Text(text).font(ChatUI.footnote).foregroundColor(.secondaryLabel)
    }
}

/// Create Pull Request: the title and description (drafted by the chat's model), the base branch, draft or not;
/// Push and Create pushes the branch and opens the pull request.
final class ChatPRSheet: ChatSheetView {
    private let title: SideField
    private let base: SideField
    private let text: SideTextArea
    private let status = ChatSlot()
    private let draft = ChatSlot()
    private let error = ChatSlot()
    private let buttons = ChatSlot()
    private var shown: (String, String, Bool, Bool)?

    override init(sheets: ChatSheetsModel, store: ChatSurfaceStore) {
        var report: ((String, String) -> Void)?
        self.title = SideField("Title", prompt: "Title") { report?("pr.title", $0) }
        self.base = SideField("Base", prompt: "Base") { report?("pr.base", $0) }
        self.text = SideTextArea(label: "Description", prompt: "Description", height: 220, mono: true) { report?("pr.body", $0) }
        super.init(sheets: sheets, store: store)
        report = { [weak self] field, text in self?.report(field, text) }
        self.child = VStack(alignment: .leading, spacing: 12) {
            Text("Create Pull Request").font(Theme.current.typography.headline)
            self.status
            VStack(alignment: .leading, spacing: 4) {
                Self.label("Title")
                self.title.field.frame(maxWidth: .infinity)
            }
            VStack(alignment: .leading, spacing: 4) {
                Self.label("Description")
                self.text
            }
            VStack(alignment: .leading, spacing: 4) {
                Self.label("Base branch")
                self.base.field.frame(maxWidth: .infinity)
            }
            self.draft
            self.error
            self.buttons
        }
        .padding(20)
        .frame(width: 560)
    }

    override func refresh(_ context: UIContext) {
        let s = self.sheets
        self.title.take(s.prTitle, context)
        self.base.take(s.prBase, context)
        self.text.take(s.prBody, context)
        let now = (s.prDrafting, s.prError, s.prDraft, s.prCanCreate)
        if let o = self.shown, o == now { return }
        self.shown = now
        self.status.set(s.prDrafting.isEmpty ? [] : [HStack(spacing: 6) {
            SideUI.spinner()
            Text(s.prDrafting).font(ChatUI.callout).foregroundColor(.secondaryLabel)
        }], context)
        self.draft.set([Toggle("Create as a draft", isOn: s.prDraft, onIsOnChange: { [weak self] on in
            self?.report("pr.draft", on ? "1" : "0")
        })], context)
        self.error.set(s.prError.isEmpty ? [] : [Text(s.prError).font(ChatUI.footnote).foregroundColor(.destructive).lineLimit(5).textSelection(.enabled)], context)
        let chat = s.chat
        self.buttons.set([HStack(spacing: 8) {
            Spacer()
            Button("Cancel") { [weak self] in self?.sheets.prShown = false; self?.ask("sheet/pr:cancel") }
                .buttonStyle(.bordered)
            Button("Push and Create") { [weak self] in self?.ask("sheet/pr:create") }
                .buttonStyle(.borderedProminent)
                .disabled(!s.prCanCreate || !s.prDrafting.isEmpty)
                .accessibilityLabel("Push and Create")
                .help("Push the branch to origin and open the pull request")
        }], context)
        _ = chat
    }
}

/// Memory: what the agent remembers across chats, each entry editable or deletable.
final class ChatMemorySheet: ChatSheetView {
    private let description: SideField
    private let body: SideTextArea
    private let header = ChatSlot()
    private let list = ChatSlot()
    private let detail = ChatSlot()
    private let footer = ChatSlot()
    private var shownList: ([ChatMemoryEntry], String)?
    private var shownFooter: (Bool, String, Bool)?
    private lazy var editor: UIElement = VStack(alignment: .leading, spacing: 8) {
        self.detailTitle
        Self.label("Description")
        self.description.field.frame(maxWidth: .infinity)
        Self.label("Memory")
        self.body
        self.footer
    }
    .frame(maxWidth: .infinity)
    private let detailTitle = ChatSlot()

    override init(sheets: ChatSheetsModel, store: ChatSurfaceStore) {
        var report: ((String, String) -> Void)?
        self.description = SideField("Description", prompt: "One line") { report?("memory.description", $0) }
        self.body = SideTextArea(label: "Memory", prompt: "", height: 250) { report?("memory.body", $0) }
        super.init(sheets: sheets, store: store)
        report = { [weak self] field, text in self?.report(field, text) }
        self.child = VStack(alignment: .leading, spacing: 10) {
            self.header
            HStack(alignment: .top, spacing: 12) {
                self.list.frame(width: 230)
                Divider()
                self.detail.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxHeight: .infinity)
        }
        .padding(16)
        .frame(width: 720, height: 460)
    }

    override func refresh(_ context: UIContext) {
        let s = self.sheets
        if self.shownList == nil {
            self.header.set([HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Memory").font(Theme.current.typography.headline)
                    Text(s.memoryScope).font(ChatUI.footnote).foregroundColor(.secondaryLabel)
                }
                Spacer()
                Button("Show in Finder") { [weak self] in self?.ask("sheet/memory:finder") }.buttonStyle(.bordered)
                Button("Done") { [weak self] in self?.sheets.memoryShown = false; self?.ask("sheet/memory:done") }.buttonStyle(.bordered)
            }], context)
        }
        self.description.take(s.memoryDescription, context)
        self.body.take(s.memoryBody, context)
        let list = (s.memoryEntries, s.memorySelected)
        if self.shownList.map({ $0.0 != list.0 || $0.1 != list.1 }) ?? true {
            self.shownList = list
            if list.0.isEmpty {
                self.list.set([], context)
                self.detail.set([Text("Nothing remembered yet.").foregroundColor(.secondaryLabel).frame(maxWidth: .infinity, maxHeight: .infinity)], context)
            } else {
                self.list.set([ScrollView {
                    VStack(alignment: .leading, spacing: 2) { () -> [UIElement] in
                        list.0.map { e in
                            let name = e.name
                            return ListRow(selected: e.name == list.1, height: 40, spacing: 6, action: { [weak self] in
                                self?.ask("sheet/memory:select:" + name)
                            }) {
                                VStack(alignment: .leading, spacing: 1) {
                                    HStack(spacing: 6) {
                                        Text(e.name).font(ChatUI.callout).lineLimit(1)
                                        Text(e.type).font(ChatUI.footnote).foregroundColor(.secondaryLabel)
                                    }
                                    Text(e.description).font(ChatUI.footnote).foregroundColor(.secondaryLabel).lineLimit(2)
                                }
                            }
                        }
                    }
                }], context)
                if let e = list.0.first(where: { $0.name == list.1 }) {
                    self.detailTitle.set([Text("\(e.name) · \(e.type)").font(ChatUI.callout)], context)
                    self.detail.set([self.editor], context)
                } else {
                    self.detail.set([Text("Select a memory.").foregroundColor(.secondaryLabel).frame(maxWidth: .infinity, maxHeight: .infinity)], context)
                }
            }
        }
        let footer = (s.memoryDirty, s.memorySelected, s.memoryConfirm)
        if self.shownFooter.map({ $0 != footer }) ?? true {
            self.shownFooter = footer
            if footer.2 {
                self.footer.set([HStack(spacing: 8) {
                    Text("Delete this memory? The agent forgets it; its old text stays in the memory folder's .history.")
                        .font(ChatUI.footnote).foregroundColor(.secondaryLabel).lineLimit(2)
                    Spacer()
                    Button("Cancel") { [weak self] in self?.ask("sheet/memory:deleteCancel") }.buttonStyle(.bordered)
                    Button("Delete", role: .destructive) { [weak self] in self?.ask("sheet/memory:deleteConfirm") }
                        .buttonStyle(.borderedProminent)
                        .accessibilityLabel("Delete Memory Now")
                }], context)
            } else {
                self.footer.set([HStack {
                    Button("Delete…", role: .destructive) { [weak self] in self?.ask("sheet/memory:delete") }
                        .buttonStyle(.bordered)
                        .accessibilityLabel("Delete Memory")
                        .help("The agent forgets it. Its old text stays in the memory folder's .history.")
                    Spacer()
                    Button("Save") { [weak self] in self?.ask("sheet/memory:save") }
                        .buttonStyle(.borderedProminent)
                        .disabled(!s.memoryDirty)
                }], context)
            }
        }
    }
}

/// Scheduled Prompts: prompts sent into the chat on a timer while AIStudio is open.
final class ChatScheduleSheet: ChatSheetView {
    private let prompt: SideTextArea
    private let header = ChatSlot()
    private let rows = ChatSlot()
    private let repeats = ChatSlot()
    private var shown: (String, [ChatScheduleRow])?
    private var shownRepeat: (Bool, Int, Date, Bool)?

    override init(sheets: ChatSheetsModel, store: ChatSurfaceStore) {
        var report: ((String, String) -> Void)?
        self.prompt = SideTextArea(label: "Prompt", prompt: "What to send", height: 56) { report?("schedule.prompt", $0) }
        super.init(sheets: sheets, store: store)
        report = { [weak self] field, text in self?.report(field, text) }
        self.child = VStack(alignment: .leading, spacing: 10) {
            self.header
            self.rows
            Divider()
            Text("Add").font(ChatUI.callout)
            self.prompt
            self.repeats
            Text("Runs send this prompt into the chat while AIStudio is open. They use the chat's model: cloud GPU models cost money while they run.")
                .font(ChatUI.footnote).foregroundColor(.secondaryLabel).lineLimit(nil)
        }
        .padding(16)
        .frame(width: 560)
    }

    override func refresh(_ context: UIContext) {
        let s = self.sheets
        self.prompt.take(s.schedulePrompt, context)
        let now = (s.scheduleTitle, s.schedules)
        if self.shown.map({ $0.0 != now.0 || $0.1 != now.1 }) ?? true {
            self.shown = now
            self.header.set([HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Scheduled Prompts").font(Theme.current.typography.headline)
                    Text(now.0).font(ChatUI.footnote).foregroundColor(.secondaryLabel).lineLimit(1)
                }
                Spacer()
                Button("Done") { [weak self] in self?.sheets.scheduleShown = false; self?.ask("sheet/schedule:done") }.buttonStyle(.bordered)
            }], context)
            if now.1.isEmpty {
                self.rows.set([Text("No scheduled prompts in this chat yet.").font(ChatUI.callout).foregroundColor(.secondaryLabel)], context)
            } else {
                self.rows.set([ScrollView {
                    VStack(alignment: .leading, spacing: 6) { () -> [UIElement] in
                        now.1.map { r in
                            let id = r.id
                            return HStack(spacing: 8) {
                                Toggle("", isOn: r.enabled, onIsOnChange: { [weak self] on in
                                    self?.ask("sheet/schedule:" + (on ? "on:" : "off:") + id)
                                })
                                .disabled(r.orphaned)
                                .accessibilityLabel("Run “\(r.prompt.prefix(30))”")
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(r.prompt).font(ChatUI.callout).lineLimit(1)
                                    Text(r.line).font(ChatUI.footnote).foregroundColor(r.orphaned ? .warning : .secondaryLabel).lineLimit(1)
                                }
                                Spacer(minLength: 0)
                                Button(action: { [weak self] in self?.ask("sheet/schedule:delete:" + id) }) { ChatUI.symbol("trash", size: 11) }
                                    .buttonStyle(.borderless)
                                    .accessibilityLabel("Delete Schedule")
                                    .help("Delete this schedule")
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 140)], context)
            }
        }
        let canAdd = !s.schedulePrompt.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let rep = (s.scheduleDaily, s.scheduleMinutes, s.scheduleTime, canAdd)
        if self.shownRepeat.map({ $0 != rep }) ?? true {
            self.shownRepeat = rep
            let picker = Picker("", selection: rep.0 ? "daily" : "every", onSelectionChange: { [weak self] tag in
                self?.ask((tag.base as? String) == "daily" ? "sheet/schedule:daily" : "sheet/schedule:every")
            }) {
                Text("Every").tag("every")
                Text("Daily").tag("daily")
            }
            .pickerStyle(.segmented)
            .accessibilityLabel("Repeat")
            let when: UIElement = rep.0
                ? DatePicker("", selection: rep.2, displayedComponents: [.hourAndMinute], onSelectionChange: { [weak self] date in
                    self?.report("schedule.time", String(date.timeIntervalSince1970))
                })
                : HStack(spacing: 6) {
                    Text("\(rep.1) min").foregroundColor(.secondaryLabel).monospacedDigit()
                    Stepper("", value: rep.1, in: 5...1440, step: 5, onValueChange: { [weak self] v in
                        self?.report("schedule.minutes", String(Int(v)))
                    })
                }
            self.repeats.set([HStack(spacing: 10) {
                picker.fixedSize()
                when
                Spacer()
                Button("Add") { [weak self] in self?.ask("sheet/schedule:add") }
                    .buttonStyle(.borderedProminent)
                    .disabled(!rep.3)
                    .accessibilityLabel("Add Schedule")
            }], context)
        }
    }
}
