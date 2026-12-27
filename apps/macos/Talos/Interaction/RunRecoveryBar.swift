import SwiftUI

struct RunRecoveryBar: View {
    @EnvironmentObject private var model: AppModel
    let session: Session

    var body: some View {
        if let checkpoint = session.runCheckpoint, checkpoint.status.canContinue {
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
                Button("Continue") { model.continueRun(session.id) }
                    .disabled(model.isStreaming)
            }
            .padding(.horizontal, 20).padding(.vertical, 12)
            .background(.quaternary.opacity(0.3))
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
