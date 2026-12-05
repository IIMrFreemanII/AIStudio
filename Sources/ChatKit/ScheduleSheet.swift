import Agent
import MGDesign
import SwiftUI

/// A schedule's repeat and next run as one line: "Every 30 min · next 09:30" or "chat deleted".
private func nextText(_ s: ChatSchedule) -> String {
    let f = DateFormatter()
    f.doesRelativeDateFormatting = true
    f.dateStyle = Calendar.current.isDateInToday(s.nextRun) ? .none : .short
    f.timeStyle = .short
    return "next \(f.string(from: s.nextRun))"
}

/// The Scheduled Prompts sheet of a chat (`/schedule`): prompts sent into the chat on a timer.
package struct ScheduleSheet: View {
    let doc: ChatDocument
    @Environment(ChatsModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var prompt = ""
    @State private var daily = false
    @State private var minutes = 30
    @State private var time = Calendar.current.date(bySettingHour: 9, minute: 0, second: 0, of: Date()) ?? Date()

    package init(doc: ChatDocument) { self.doc = doc }

    private var mine: [ChatSchedule] { model.schedules.filter { $0.chatID == doc.id } }

    package var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Scheduled Prompts").font(.mgHeadline)
                    Text(doc.transcript.title.isEmpty ? "New Chat" : doc.transcript.title)
                        .font(.mgFootnote).foregroundStyle(MG.secondaryLabel).lineLimit(1)
                }
                Spacer()
                Button("Done") { dismiss() }.buttonStyle(.mg(.bordered)).keyboardShortcut(.cancelAction)
            }
            if mine.isEmpty {
                Text("No scheduled prompts in this chat yet.").font(.mgCallout).foregroundStyle(MG.secondaryLabel)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(mine) { s in ScheduleRow(schedule: s, chatTitle: nil) }
                    }
                }
                .frame(maxHeight: 140)
            }
            Divider()
            Text("Add").font(.mgCallout)
            TextEditor(text: $prompt)
                .font(.mgCallout)
                .frame(height: 56)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(MG.secondaryLabel.opacity(0.3)))
            HStack(spacing: 10) {
                MGPicker(selection: $daily, options: [(false, "Every"), (true, "Daily")], maxWidth: 100)
                if daily {
                    DatePicker("", selection: $time, displayedComponents: .hourAndMinute).labelsHidden()
                } else {
                    Text("\(minutes) min").monospacedDigit().foregroundStyle(MG.secondaryLabel)
                    MGStepper(value: $minutes, in: 5...1440, step: 5)
                }
                Spacer()
                Button("Add") { add() }
                    .buttonStyle(.mg(.prominent))
                    .disabled(prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            Text("Runs send this prompt into the chat while AIStudio is open. They use the chat's model: cloud GPU models cost money while they run.")
                .font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
        }
        .padding(16)
        .frame(width: 560, height: 420)
    }

    private func add() {
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let repeats: ChatSchedule.Repeat
        if daily {
            let c = Calendar.current.dateComponents([.hour, .minute], from: time)
            repeats = .daily(hour: c.hour ?? 9, minute: c.minute ?? 0)
        } else {
            repeats = .every(minutes: max(5, minutes))
        }
        model.addSchedule(ChatSchedule(chatID: doc.id, prompt: text, repeats: repeats,
                                       nextRun: ChatSchedule.next(after: Date(), repeats)))
        prompt = ""
    }
}

/// One schedule: prompt, repeat, next run, a switch and a delete button. `chatTitle` is shown in Settings.
private struct ScheduleRow: View {
    let schedule: ChatSchedule
    /// nil: no chat column (inside the chat's own sheet); "" never; else the title or "chat deleted".
    let chatTitle: String?
    @Environment(ChatsModel.self) private var model

    var body: some View {
        let deleted = model.scheduleChatTitle(schedule.chatID) == nil
        HStack(spacing: 8) {
            Toggle("", isOn: Binding(get: { schedule.enabled }, set: { on in
                var s = schedule
                s.enabled = on
                if on, s.nextRun < Date() { s.nextRun = ChatSchedule.next(after: Date(), s.repeats) }
                model.updateSchedule(s)
            }))
            .labelsHidden()
            .disabled(deleted)
            VStack(alignment: .leading, spacing: 1) {
                Text(schedule.prompt.replacingOccurrences(of: "\n", with: " ")).font(.mgCallout).lineLimit(1)
                let head = chatTitle.map { ($0.isEmpty ? "" : $0 + " · ") } ?? ""
                Text(head + schedule.repeatText + (deleted ? " · chat deleted" : schedule.enabled ? " · " + nextText(schedule) : " · off"))
                    .font(.mgFootnote).foregroundStyle(deleted ? MG.warning : MG.secondaryLabel).lineLimit(1)
            }
            Spacer(minLength: 0)
            Button { model.removeSchedule(schedule.id) } label: { Image(systemName: "trash") }
                .buttonStyle(.plain)
                .mgHelp("Delete this schedule")
        }
    }
}

/// Settings: every scheduled prompt, in any chat.
struct ScheduleSettingsList: View {
    @Environment(ChatsModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Scheduled Prompts").font(.mgCallout)
            let all = model.schedules
            if all.isEmpty {
                Text("None yet. Type /schedule in a coding chat or the Studio agent.")
                    .font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
            }
            ForEach(all) { s in
                ScheduleRow(schedule: s, chatTitle: model.scheduleChatTitle(s.chatID) ?? "")
            }
        }
    }
}
