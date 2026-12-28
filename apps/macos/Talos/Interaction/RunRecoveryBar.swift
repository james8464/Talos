import SwiftUI

struct RunRecoveryBar: View {
    @EnvironmentObject private var model: AppModel
    let session: Session
    @State private var revision: GoalRevision?

    private struct GoalRevision: Identifiable {
        let id: UUID
        var text: String
    }

    private func objective(_ checkpoint: RunCheckpoint) -> String {
        guard let id = checkpoint.goalRequestID,
              let message = session.messages.first(where: { $0.id == id && $0.role == .user }) else { return "" }
        return message.text.components(separatedBy: "\n\nHook context:\n")[0]
    }

    var body: some View {
        if let checkpoint = session.runCheckpoint, checkpoint.goalModel != nil, checkpoint.status.isActive {
            HStack {
                Label("Goal", systemImage: "target")
                Text(verbatim: objective(checkpoint)).lineLimit(1)
                Spacer(minLength: 8)
                if let used = checkpoint.goalRounds, let limit = checkpoint.goalLimit {
                    Text(verbatim: "\(used) / \(limit)").monospacedDigit().foregroundStyle(.secondary)
                }
                Button("Pause goal") { model.pauseGoal(checkpoint.id) }
            }
            .font(.callout)
            .padding(.horizontal, 20).padding(.vertical, 8)
            .background(.quaternary.opacity(0.3))
        } else if let checkpoint = session.runCheckpoint, checkpoint.status.canContinue {
            HStack(spacing: 12) {
                Image(systemName: checkpoint.status == .paused ? "pause.circle" : "arrow.clockwise.circle")
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title(checkpoint.status)).font(.callout.weight(.medium))
                    recoveryDetail(checkpoint)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 12)
                if checkpoint.pauseReason == .missingFileAction && model.choice.provider == .local {
                    Button("Change model") { model.showModelPicker = true }
                }
                if checkpoint.goalModel != nil && checkpoint.pendingTool == nil {
                    Menu("Goal") {
                        Button("Edit goal…") {
                            revision = GoalRevision(id: checkpoint.id, text: objective(checkpoint))
                        }
                        Button("Clear goal") { model.clearGoal(checkpoint.id) }
                    }
                    .fixedSize()
                    .disabled(model.busy(session.id))
                }
                Button("Continue") { model.continueRun(session.id) }
                    .disabled(model.busy(session.id))
            }
            .padding(.horizontal, 20).padding(.vertical, 12)
            .background(.quaternary.opacity(0.3))
            .sheet(item: $revision) { initial in
                VStack(alignment: .leading, spacing: 12) {
                    Text("Edit goal").font(.headline)
                    Text("This starts a new goal in the same chat. Previous messages and file changes are kept.")
                        .font(.callout).foregroundStyle(.secondary)
                    TextEditor(text: Binding(get: { revision?.text ?? "" }, set: { revision?.text = $0 }))
                        .font(.body)
                        .frame(height: 135)
                        .accessibilityLabel("Goal")
                    HStack {
                        Spacer()
                        Button("Cancel") { revision = nil }.keyboardShortcut(.cancelAction)
                        Button("Start revised goal") {
                            guard let text = revision?.text, model.selectedID == session.id,
                                  model.selected?.runCheckpoint?.id == initial.id else { return }
                            Task {
                                if await model.submitWithHooks(text, sessionID: session.id, goalMode: true) {
                                    revision = nil
                                }
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.busy(session.id) || revision?.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false)
                    }
                }
                .padding(18).frame(width: 460)
            }
        }
    }

    private func recoveryDetail(_ checkpoint: RunCheckpoint) -> Text {
        if checkpoint.pendingTool != nil {
            return Text("A tool’s outcome is uncertain. Talos will inspect current state before continuing.")
        }
        if let detail = checkpoint.recoveryDetail {
            return Text(verbatim: detail)
        }
        return Text("Your conversation and plan are saved. Continue when you’re ready.")
    }

    private func title(_ status: RunCheckpoint.Status) -> LocalizedStringKey {
        switch status {
        case .paused: return "Run paused"
        case .interrupted: return "Run interrupted"
        case .failed: return "Run failed"
        default: return "Run stopped"
        }
    }
}
