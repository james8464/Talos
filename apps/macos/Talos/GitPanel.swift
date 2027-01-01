import SwiftUI

struct GitPanelView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var settings: SettingsStore
    @Environment(\.dismiss) private var dismiss

    let draftForSession: (UUID) -> Binding<String>

    @State private var showGitHub = false
    @State private var showDiagnostics = false
    @State private var selected: GitReviewFile?
    @State private var refreshID = UUID()
    @State private var commitMessage = ""
    @State private var pendingID: UUID?
    private var busy: Bool { pendingID != nil }
    @State private var notice: String?
    @State private var comment: GitDraftComment?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("Changes", systemImage: "arrow.triangle.branch").font(.headline)
                Spacer()
                Button("Diagnostics") { showDiagnostics = true }
                Button("Pull Request…") { showGitHub = true }.disabled(!model.gitStatus.isRepository)
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding(16)
            Divider()
            HSplitView {
                changes.frame(minWidth: 300, idealWidth: 350)
                comparison.frame(minWidth: 460)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .sheet(isPresented: $showDiagnostics) {
            DiagnosticsPanel()
                .environmentObject(model)
        }
        .sheet(isPresented: $showGitHub) {
            GitHubPanel(initialPath: model.gitStatus.repositoryPath(for: selected))
                .environmentObject(model)
                .environmentObject(settings)
        }
        .sheet(item: $comment) { target in
            GitCommentEditor(reference: target.reference) { text in
                guard model.selectedID == target.sessionID, model.projectURL == target.root else { return }
                let draft = draftForSession(target.sessionID)
                draft.wrappedValue = target.appending(text, to: draft.wrappedValue)
                notice = String(localized: "Comment added to the chat draft.")
            }
        }
        .onAppear {
            refresh()
            if ProcessInfo.processInfo.environment["TALOS_OPEN_GITHUB_PANEL"] == "1" {
                showGitHub = true
            }
            if ProcessInfo.processInfo.environment["TALOS_OPEN_DIAGNOSTICS"] == "1" {
                showDiagnostics = true
            }
        }
        .onChange(of: model.selectedID) { comment = nil }
        .onChange(of: model.projectURL) {
            comment = nil
            selected = nil
            commitMessage = ""
            refresh()
        }
        .frame(minWidth: 860, minHeight: 520)
    }

    private var changes: some View {
        let status = model.gitStatus
        let unstaged = status.reviewFiles(staged: false)
        let staged = status.reviewFiles(staged: true)
        return VStack(spacing: 0) {
            HStack {
                Image(systemName: "arrow.triangle.branch")
                    .foregroundStyle(.secondary)
                Text(status.branch ?? String(localized: "No repository"))
                    .font(.headline)
                    .lineLimit(1)
                Spacer()
                if status.hasChanges {
                    Text("\(status.files.count)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .padding(12)
            Divider()
            if !status.hasChanges {
                ContentUnavailableView(
                    status.isRepository ? "No Changes" : "No repository",
                    systemImage: status.isRepository ? "checkmark.circle" : "folder",
                    description: Text(LocalizedStringKey(status.isRepository ? "The working tree is clean." : "Open a Git repository to review changes."))
                ).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(selection: $selected) {
                    if !unstaged.isEmpty {
                        Section("Unstaged") { rows(unstaged) }
                    }
                    if !staged.isEmpty {
                        Section("Staged") { rows(staged) }
                    }
                }
                .listStyle(.inset)
            }
            Divider()
            HStack {
                Button("Stage All") {
                    refresh { root in
                        await GitService.stageAll(in: root, expected: status).map { String(localized: "Staged all changes.") }
                    }
                }
                .disabled(unstaged.isEmpty || status.hasConflicts || busy)
                Button("Unstage All") {
                    refresh { root in
                        await GitService.unstageAll(in: root, expected: status).map { String(localized: "Unstaged all changes.") }
                    }
                }
                .disabled(staged.isEmpty || status.hasConflicts || busy)
                Spacer()
                Button("Refresh") { refresh() }.disabled(busy)
            }
            .padding(10)
        }
    }

    private func rows(_ files: [GitReviewFile]) -> some View {
        ForEach(files) { selection in
            HStack(spacing: 7) {
                Text(selection.code)
                    .font(.caption.monospaced())
                    .foregroundStyle(selection.staged ? .green : .orange)
                    .frame(width: 20, alignment: .leading)
                Text(selection.path)
                    .font(.system(.callout, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .tag(selection)
        }
    }

    private var comparison: some View {
        let status = model.gitStatus
        return VStack(spacing: 0) {
            if let selected {
                GitFileDiff(root: model.projectURL, selection: selected, canComment: model.selectedID != nil,
                            busy: busy) { reference in
                    guard let session = model.selectedID else { return }
                    comment = GitDraftComment(sessionID: session, root: model.projectURL, reference: reference)
                } toggleFile: { review in
                    refresh { root in
                        await GitService.toggleStage(in: root, selection: selected, review: review).map {
                            selected.staged ? String(localized: "File unstaged.") : String(localized: "File staged.")
                        }
                    }
                } toggleHunk: { review, header in
                    refresh { root in
                        await GitService.toggleHunk(in: root, review: review, header: header).map {
                            selected.staged ? String(localized: "Hunk unstaged.") : String(localized: "Hunk staged.")
                        }
                    }
                }
                .id(selected)
                .id(refreshID)
            } else {
                Text("Diff").font(.system(size: 12, weight: .medium, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading).padding(10)
                Divider()
                ContentUnavailableView(
                    "Select a File",
                    systemImage: "doc.text.magnifyingglass",
                    description: Text("Choose a changed file to inspect its diff.")
                ).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    TextField("Commit message", text: $commitMessage)
                        .textFieldStyle(.roundedBorder)
                        .disabled(!model.gitStatus.isRepository || busy)
                    Button("Commit") {
                        let message = commitMessage
                        refresh { root in
                            await GitService.commit(in: root, message: message, expected: status).map { output in
                                if model.projectURL == root { commitMessage = "" }
                                return output.isEmpty ? String(localized: "Committed.") : output
                            }
                        }
                    }
                    .disabled(!model.gitStatus.files.contains(where: \.staged) || model.gitStatus.hasConflicts
                        || commitMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || busy)
                }
                if let notice {
                    Text(notice)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(4)
                        .textSelection(.enabled)
                }
            }
            .padding(10)
        }
    }

    private func refresh(after action: ((URL) async -> Result<String, Error>)? = nil) {
        let root = model.projectURL
        let request = UUID()
        pendingID = request
        notice = nil
        Task {
            let result = await action?(root)
            guard request == pendingID, model.projectURL == root else { return }
            switch result {
            case .success(let message): notice = message
            case .failure(let error): notice = error.localizedDescription
            case nil: break
            }
            await model.refreshGit()
            guard request == pendingID, model.projectURL == root else { return }
            if let selected {
                let status = model.gitStatus
                self.selected = status.reviewFiles(staged: selected.staged).first { $0.path == selected.path }
                    ?? status.reviewFiles(staged: !selected.staged).first { $0.path == selected.path }
            } else if model.gitStatus.files.count == 1 {
                // When there is a single change, open it without an extra click.
                selected = model.gitStatus.reviewFiles(staged: false).first
                    ?? model.gitStatus.reviewFiles(staged: true).first
            }
            refreshID = request
            pendingID = nil
        }
    }
}

private struct GitFileDiff: View {
    let root: URL
    let selection: GitReviewFile
    let canComment: Bool
    let busy: Bool
    let addComment: (String) -> Void
    let toggleFile: (GitFileReview?) -> Void
    let toggleHunk: (GitFileReview, Int) -> Void
    @State private var review: GitFileReview?
    @State private var errorMessage: String?

    var body: some View {
        HStack {
            Text(selection.path)
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            if selection.file.conflicted {
                Label("Merge conflict", systemImage: "exclamationmark.triangle")
            } else {
                Button(LocalizedStringKey(selection.staged ? "Unstage File" : "Stage File")) {
                    toggleFile(review)
                }.disabled(busy || (review == nil && errorMessage == nil))
            }
        }
        .padding(10)
        Divider()
        Group {
            if let errorMessage {
                Text(errorMessage).foregroundStyle(.secondary).padding()
            } else if let review {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(review.lines) { line in
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                if review.hunkHeaders.contains(line.id) {
                                    Button(LocalizedStringKey(selection.staged ? "Unstage Hunk" : "Stage Hunk")) {
                                        toggleHunk(review, line.id)
                                    }
                                    .controlSize(.small)
                                    .disabled(busy)
                                } else if let reference = line.reference(for: selection) {
                                    Button {
                                        addComment(reference)
                                    } label: {
                                        Image(systemName: "text.bubble")
                                    }
                                    .buttonStyle(.borderless)
                                    .accessibilityLabel("Add review comment")
                                    .help("Add review comment")
                                    .disabled(!canComment)
                                    .frame(width: 16)
                                } else {
                                    Color.clear.frame(width: 16, height: 1)
                                }
                                if !review.hunkHeaders.contains(line.id) {
                                    number(line.oldNumber)
                                    number(line.newNumber)
                                }
                                Text(line.text.isEmpty ? " " : line.text)
                                    .foregroundStyle(color(for: line))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                    .font(.system(size: 12, design: .monospaced))
                    .padding(10)
                }
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task {
            do {
                let snapshot = try await GitService.fileReview(in: root, selection: selection)
                guard !Task.isCancelled else { return }
                review = snapshot
                if snapshot.lines.isEmpty { errorMessage = String(localized: "No text changes to display.") }
            } catch {
                guard !Task.isCancelled else { return }
                errorMessage = error.localizedDescription
            }
        }
    }

    private func number(_ value: Int?) -> some View {
        Text(value.map(String.init) ?? "")
            .foregroundStyle(.secondary)
            .frame(width: 44, alignment: .trailing)
    }

    private func color(for line: GitReviewLine) -> Color {
        if line.oldNumber == nil, line.newNumber != nil { return .green }
        if line.newNumber == nil, line.oldNumber != nil { return .red }
        if line.text.hasPrefix("@@") { return .blue }
        return line.newNumber == nil ? .secondary : .primary
    }
}

private struct GitCommentEditor: View {
    @Environment(\.dismiss) private var dismiss
    let reference: String
    let submit: (String) -> Void
    @State private var text = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(reference).font(.body.monospaced()).textSelection(.enabled)
            TextField("Review comment", text: $text, axis: .vertical)
                .lineLimit(3...8)
                .textFieldStyle(.roundedBorder)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Add to Draft") { submit(text); dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 420)
    }
}
