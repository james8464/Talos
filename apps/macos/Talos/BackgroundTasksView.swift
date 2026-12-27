import SwiftUI

struct BackgroundTasksView: View {
    @Environment(\.dismiss) private var dismiss
    let workspace: String
    @State private var jobs: [BackgroundCommandRecord] = []
    @State private var selectedID: UUID?
    private var selected: BackgroundCommandRecord? { jobs.first { $0.id == selectedID } }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Background Tasks").font(.title2.weight(.semibold))
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding(20)
            Divider()
            if jobs.isEmpty {
                ContentUnavailableView("No background tasks", systemImage: "terminal",
                                       description: Text("Ask the model to run a command in the background."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HSplitView {
                    List(selection: $selectedID) {
                        ForEach(jobs) { job in
                            VStack(alignment: .leading, spacing: 5) {
                                Text(job.command).lineLimit(2).font(.callout)
                                Text(status(job.status)).font(.caption).foregroundStyle(.secondary)
                            }.padding(.vertical, 4).tag(job.id)
                        }
                    }.frame(minWidth: 200, idealWidth: 260)
                    VStack(alignment: .leading, spacing: 12) {
                        if let selected {
                            HStack {
                                Text(status(selected.status)).font(.callout.weight(.medium))
                                Spacer()
                                if selected.status == .running {
                                    Button("Stop") { Task { _ = await BackgroundCommands.shared.stop(selected.id, workspace: workspace); await refresh() } }
                                }
                            }
                            ScrollView([.horizontal, .vertical]) {
                                Text(selected.output.isEmpty ? String(localized: "Waiting for output…") : String(selected.output.suffix(30_000)))
                                    .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .topLeading)
                            }
                        } else { Text("Select a task to inspect its output.").foregroundStyle(.secondary) }
                    }.padding(16).frame(minWidth: 300, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
            }
            Divider()
            Text("Commands stop when Talos quits. History is kept on this Mac.")
                .font(.caption).foregroundStyle(.secondary).padding(12)
        }
        .frame(minWidth: 700, idealWidth: 780, minHeight: 440, idealHeight: 520)
        .task(id: workspace) {
            while !Task.isCancelled {
                await refresh()
                do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
            }
        }
    }
    private func refresh() async {
        jobs = await BackgroundCommands.shared.list(workspace: workspace)
        if selectedID == nil { selectedID = jobs.first?.id }
    }
    private func status(_ value: BackgroundCommandRecord.Status) -> LocalizedStringKey {
        switch value {
        case .running: return "Running"
        case .succeeded: return "Succeeded"
        case .failed: return "Failed"
        case .stopped: return "Stopped"
        case .timedOut: return "Timed out"
        case .interrupted: return "Interrupted"
        }
    }
}
