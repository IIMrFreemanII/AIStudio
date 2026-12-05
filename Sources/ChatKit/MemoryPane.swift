import Agent
import AppKit
import MGDesign
import SwiftUI

/// What the agent remembers across chats: the entries of a memory folder, each editable or deletable.
package struct MemoryPane: View {
    let store: MemoryStore
    let scope: String
    @Environment(\.dismiss) private var dismiss
    @State private var entries: [MemoryEntry] = []
    @State private var selected: String?
    @State private var description = ""
    @State private var text = ""
    @State private var confirmDelete = false

    package init(store: MemoryStore, scope: String) {
        self.store = store
        self.scope = scope
    }

    var current: MemoryEntry? { entries.first { $0.name == selected } }
    var dirty: Bool { current.map { $0.description != description || $0.body != text.trimmingCharacters(in: .whitespacesAndNewlines) } ?? false }

    package var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Memory").font(.mgHeadline)
                    Text(scope.prefix(1).uppercased() + scope.dropFirst() + ".").font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
                }
                Spacer()
                Button("Show in Finder") { ChatsModel.showMemoryFolder(store) }.buttonStyle(.mg(.bordered))
                Button("Done") { dismiss() }.buttonStyle(.mg(.bordered)).keyboardShortcut(.cancelAction)
            }
            if entries.isEmpty {
                Spacer()
                Text("Nothing remembered yet.").foregroundStyle(MG.secondaryLabel).frame(maxWidth: .infinity)
                Spacer()
            } else {
                HStack(alignment: .top, spacing: 12) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(entries, id: \.name) { e in
                                Button { select(e.name) } label: {
                                    VStack(alignment: .leading, spacing: 1) {
                                        HStack(spacing: 6) {
                                            Text(e.name).font(.mgCallout).lineLimit(1)
                                            Text(e.type.rawValue).font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
                                        }
                                        Text(e.description).font(.mgFootnote).foregroundStyle(MG.secondaryLabel).lineLimit(2)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 8).padding(.vertical, 5)
                                    .background(RoundedRectangle(cornerRadius: 6).fill(selected == e.name ? MG.controlButton : Color.clear))
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .frame(width: 230)
                    Divider()
                    if let e = current {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("\(e.name) · \(e.type.rawValue)").font(.mgCallout)
                            Text("Description").font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
                            TextField("One line", text: $description)
                            Text("Memory").font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
                            TextEditor(text: $text)
                                .font(.system(size: 12))
                                .overlay(RoundedRectangle(cornerRadius: 4).stroke(MG.separator))
                            HStack {
                                Button("Delete…", role: .destructive) { confirmDelete = true }.buttonStyle(.mg(.bordered))
                                Spacer()
                                Button("Save") { save(e) }.buttonStyle(.mg(.prominent)).disabled(!dirty)
                            }
                        }
                        .frame(maxWidth: .infinity)
                    } else {
                        Text("Select a memory.").foregroundStyle(MG.secondaryLabel).frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
        }
        .padding(16)
        .frame(width: 720, height: 460)
        .onAppear(perform: reload)
        .confirmationDialog("Delete this memory?", isPresented: $confirmDelete) {
            Button("Delete", role: .destructive) {
                if let n = selected { try? store.delete(n) }
                selected = nil
                reload()
            }
        } message: {
            Text("The agent forgets it. Its old text stays in the memory folder's .history.")
        }
    }

    func reload() {
        entries = store.list()
        if selected == nil || current == nil { selected = entries.first?.name }
        load()
    }

    func select(_ name: String) {
        selected = name
        load()
    }

    func load() {
        description = current?.description ?? ""
        text = current?.body ?? ""
    }

    func save(_ e: MemoryEntry) {
        do {
            try store.write(name: e.name, description: description, type: e.type, body: text)
        } catch {
            NSSound.beep()
        }
        reload()
    }
}
