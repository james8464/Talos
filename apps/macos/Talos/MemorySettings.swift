import SwiftUI

struct MemorySettingsView: View {
    @EnvironmentObject private var model: AppModel
    @State private var editing: MemoryItem?

    var body: some View {
        Form {
            if let issue = model.memories.storageError {
                Section {
                    Text(issue).foregroundStyle(.red)
                    Button("Reload") { model.memories.reload() }
                }
            }
            Section("Memories") {
                HStack {
                    Text(String(localized: "\(model.memories.memories.count) saved · injected into every task"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Add Memory…") {
                        editing = MemoryItem(kind: .memory, text: "")
                    }
                }

                if model.memories.memories.isEmpty {
                    Text("Save durable preferences and facts the model should remember across tasks.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                ForEach(model.memories.memories) { item in
                    row(item)
                }
            }

            Section("Goals") {
                HStack {
                    Text(String(localized: "\(model.memories.activeGoals.count) active · \(model.memories.goals.count - model.memories.activeGoals.count) completed"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Add Goal…") {
                        editing = MemoryItem(kind: .goal, text: "", goalStatus: .active)
                    }
                }

                if model.memories.goals.isEmpty {
                    Text("Goals are durable objectives that stay visible to the model until completed.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                ForEach(model.memories.goals) { item in
                    row(item)
                }

                if model.memories.goals.contains(where: { $0.goalStatus == .completed }) {
                    Button("Clear Completed Goals") {
                        model.memories.clearCompletedGoals()
                    }
                }
            }

            Section {
                Text("Enabled memories and active goals are added to the system prompt for every model. Disabled and completed items stay visible here but are not sent.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .padding()
        .sheet(item: $editing) { item in
            MemoryEditor(item: item, isNew: !model.memories.items.contains(where: { $0.id == item.id })) { saved in
                model.memories.saveDraft(saved)
            }
            .environmentObject(model)
        }
    }

    @ViewBuilder
    private func row(_ item: MemoryItem) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: item.kind.symbol)
                .foregroundStyle(item.enabled ? Color.accentColor : .secondary)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.text)
                    .font(.callout)
                    .foregroundStyle(item.enabled ? .primary : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Text(item.kind.title)
                    if item.kind == .goal {
                        Text(item.goalStatus?.title ?? String(localized: "Active"))
                    }
                    if !item.enabled {
                        Text("off")
                    }
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
            Spacer()
            if item.kind == .goal {
                Menu(item.goalStatus?.title ?? String(localized: "Active")) {
                    ForEach(GoalStatus.allCases) { status in
                        Button(status.title) {
                            model.memories.setGoalStatus(item, status)
                        }
                    }
                }
                .font(.caption)
                .fixedSize()
            }
            Toggle("Enabled", isOn: Binding(
                get: { item.enabled },
                set: { model.memories.setEnabled(item, $0) }
            ))
            .labelsHidden()
            .help(item.enabled ? String(localized: "Included in prompts") : String(localized: "Not included in prompts"))
            Button("Edit") {
                editing = item
            }
            Button(role: .destructive) {
                model.memories.remove(item)
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
        }
        .padding(.vertical, 3)
    }
}

private struct MemoryEditor: View {
    @Environment(\.dismiss) private var dismiss
    let isNew: Bool
    let onSave: (MemoryItem) -> Bool
    @EnvironmentObject private var model: AppModel
    @State private var draft: MemoryItem
    @State private var status: GoalStatus

    init(item: MemoryItem, isNew: Bool, onSave: @escaping (MemoryItem) -> Bool) {
        self.isNew = isNew
        self.onSave = onSave
        _draft = State(initialValue: item)
        _status = State(initialValue: item.goalStatus ?? .active)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(LocalizedStringKey(isNew ? "New \(draft.kind.title)" : "Edit \(draft.kind.title)"))
                .font(.title3.weight(.semibold))

            Form {
                Section {
                    Picker("Kind", selection: $draft.kind) {
                        ForEach(MemoryKind.allCases) { kind in
                            Text(kind.title).tag(kind)
                        }
                    }
                    .pickerStyle(.segmented)
                    if draft.kind == .goal {
                        Picker("Status", selection: $status) {
                            ForEach(GoalStatus.allCases) { value in
                                Text(value.title).tag(value)
                            }
                        }
                    }
                }

                Section("Text") {
                    TextEditor(text: $draft.text)
                        .font(.body)
                        .frame(minHeight: 100)
                    Text("Be concise and specific. This text is sent to the model on every task.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section {
                    Toggle("Enabled", isOn: $draft.enabled)
                }
            }
            .formStyle(.grouped)

            if let issue = model.memories.storageError {
                Text(issue).foregroundStyle(.red).font(.caption)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save") {
                    var value = draft
                    value.goalStatus = value.kind == .goal ? status : nil
                    if onSave(value) { dismiss() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 560, height: 460)
    }
}
