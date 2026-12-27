import SwiftUI
import AppKit

struct GitHubPanel: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var settings: SettingsStore
    @Environment(\.dismiss) private var dismiss

    let initialPath: String?

    @State private var repository: GitHubRepository?
    @State private var branch = ""
    @State private var defaultBranch = "main"
    @State private var pullRequest: GitHubPullRequest?
    @State private var tokenAvailable = false
    @State private var service: GitHubService?
    @State private var workspace: URL?
    @State private var title = ""
    @State private var prBody = ""
    @State private var draft = false
    @State private var reviewPath = ""
    @State private var reviewLine = 1
    @State private var reviewBody = ""
    @State private var reviewEvent = "COMMENT"
    @State private var reviewSummary = ""
    @State private var busy = false
    @State private var notice: String?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("GitHub Pull Request", systemImage: "arrow.triangle.pull")
                    .font(.title3.weight(.semibold))
                Spacer()
                Button("Refresh") { refresh() }
                    .disabled(busy)
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }

            Form {
                Section("Repository") {
                    LabeledContent("Remote", value: repository?.fullName ?? String(localized: "Detecting…"))
                    LabeledContent("Branch", value: branch.isEmpty ? "—" : branch)
                    LabeledContent("Default base", value: defaultBranch)
                    LabeledContent("Authentication") {
                        if service != nil {
                            Text("Connected")
                        } else if tokenAvailable {
                            Text("Connection unverified")
                        } else {
                            Text("Not available")
                        }
                    }
                    if !tokenAvailable, let repository {
                        Text("Sign in with `gh auth login --hostname \(repository.host)` and refresh.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    TextField("GitHub API base", text: $settings.githubAPIBase)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.caption, design: .monospaced))
                        .accessibilityLabel("GitHub API base URL")
                        .disabled(busy)
                        .onChange(of: settings.githubAPIBase) {
                            service = nil
                            pullRequest = nil
                        }
                }

                if let pullRequest {
                    Section("Open pull request") {
                        LabeledContent("#\(pullRequest.number)", value: pullRequest.title)
                        LabeledContent("Base", value: pullRequest.base)
                        LabeledContent("Status") {
                            Text(LocalizedStringKey(pullRequest.draft ? "Draft" : "Open"))
                        }
                        HStack {
                            Button("Open in Browser") {
                                if let url = URL(string: pullRequest.htmlURL) {
                                    NSWorkspace.shared.open(url)
                                }
                            }
                            Spacer()
                            Text(pullRequest.htmlURL)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }

                    Section("Review comment") {
                        TextField("File path", text: $reviewPath)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(.caption, design: .monospaced))
                            .accessibilityLabel("Review file path")
                        Stepper("Line \(reviewLine)", value: $reviewLine, in: 1...100_000)
                        TextEditor(text: $reviewBody)
                            .font(.body)
                            .frame(minHeight: 64)
                            .accessibilityLabel("Review comment body")
                        Button("Add Review Comment") { addComment() }
                            .disabled(busy || service == nil || pullRequest.headSHA == nil || reviewPath.isEmpty
                                      || reviewBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    Section("Submit review") {
                        Picker("Decision", selection: $reviewEvent) {
                            Text("Comment").tag("COMMENT")
                            Text("Approve").tag("APPROVE")
                            Text("Request changes").tag("REQUEST_CHANGES")
                        }
                        TextEditor(text: $reviewSummary)
                            .font(.body)
                            .frame(minHeight: 54)
                            .accessibilityLabel("Review summary")
                        Button("Submit Review") { submitReview() }
                            .disabled(busy || service == nil || pullRequest.headSHA == nil)
                    }
                } else {
                    Section("Create pull request") {
                        TextField("Title", text: $title)
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel("Pull request title")
                        TextEditor(text: $prBody)
                            .font(.body)
                            .frame(minHeight: 70)
                            .accessibilityLabel("Pull request description")
                        TextField("Base branch", text: $defaultBranch)
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel("Base branch")
                        Toggle("Draft", isOn: $draft)
                            .accessibilityLabel("Draft pull request")
                        HStack {
                            Button("Push Branch") { push() }
                                .disabled(busy || branch.isEmpty)
                            Spacer()
                            Button("Create Pull Request") { create() }
                                .disabled(busy || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                          || branch.isEmpty || service == nil)
                        }
                    }
                }

                if let notice {
                    Section {
                        Text(notice)
                            .font(.caption)
                            .foregroundStyle(.green)
                            .textSelection(.enabled)
                    }
                }
                if let error {
                    Section {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .textSelection(.enabled)
                    }
                }
            }
            .formStyle(.grouped)
            .disabled(busy)
        }
        .padding(16)
        .frame(width: 640, height: 720)
        .task { refresh() }
    }

    private func refresh() {
        busy = true
        service = nil
        notice = nil
        error = nil
        let root = model.projectURL
        let configured = settings.githubAPIBase
        Task {
            defer { busy = false }
            async let detection = GitHubService.repository(in: root)
            async let currentBranch = GitService.currentBranch(in: root)
            let (repo, current) = await (detection, currentBranch)
            workspace = root
            repository = repo
            branch = current ?? ""
            pullRequest = nil
            tokenAvailable = false
            if title.isEmpty { title = branch.replacingOccurrences(of: "-", with: " ") }
            if reviewPath.isEmpty { reviewPath = initialPath ?? model.gitStatus.files.first?.path ?? "" }
            guard let repo else {
                error = String(localized: "No GitHub origin remote was found.")
                return
            }
            do {
                let endpoint = try repo.apiEndpoint(configured: configured)
                guard let token = await GitHubService.resolveToken(for: repo.host) else { return }
                tokenAvailable = true
                let api = GitHubService(apiBase: endpoint, token: token)
                let state = try await api.pullRequestState(repository: repo, branch: branch)
                defaultBranch = state.base
                pullRequest = state.open
                service = api
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func push() {
        guard let workspace else { return }
        busy = true
        notice = nil
        error = nil
        Task {
            defer { busy = false }
            switch await GitHubService.push(in: workspace, branch: branch) {
            case .success(let output):
                notice = output.isEmpty ? "Pushed \(branch)." : output
            case .failure(let failure):
                error = failure.localizedDescription
            }
        }
    }

    private func create() {
        guard let repository, let service else { return }
        busy = true
        notice = nil
        error = nil
        Task {
            do {
                let created = try await service.createPullRequest(
                    repository: repository,
                    title: title,
                    body: prBody,
                    head: branch,
                    base: defaultBranch,
                    draft: draft
                )
                await MainActor.run {
                    pullRequest = created
                    notice = "Created pull request #\(created.number)."
                    busy = false
                }
            } catch {
                await MainActor.run {
                    self.error = error.localizedDescription
                    busy = false
                }
            }
        }
    }

    private func addComment() {
        guard let repository, let pullRequest, let commit = pullRequest.headSHA, let service else { return }
        busy = true
        notice = nil
        error = nil
        Task {
            do {
                let url = try await service.addReviewComment(
                    repository: repository,
                    number: pullRequest.number,
                    commitID: commit,
                    comment: GitHubReviewCommentInput(path: reviewPath, line: reviewLine, body: reviewBody)
                )
                await MainActor.run {
                    notice = url
                    reviewBody = ""
                    busy = false
                }
            } catch {
                await MainActor.run {
                    self.error = error.localizedDescription
                    busy = false
                }
            }
        }
    }

    private func submitReview() {
        guard let repository, let pullRequest, let commit = pullRequest.headSHA, let service else { return }
        busy = true
        notice = nil
        error = nil
        Task {
            var comments: [GitHubReviewCommentInput] = []
            if !reviewPath.isEmpty,
               !reviewBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                comments = [GitHubReviewCommentInput(path: reviewPath, line: reviewLine, body: reviewBody)]
            }
            do {
                let url = try await service.submitReview(
                    repository: repository,
                    number: pullRequest.number,
                    event: reviewEvent,
                    body: reviewSummary,
                    comments: comments,
                    commitID: commit
                )
                await MainActor.run {
                    notice = url
                    reviewSummary = ""
                    reviewBody = ""
                    busy = false
                }
            } catch {
                await MainActor.run {
                    self.error = error.localizedDescription
                    busy = false
                }
            }
        }
    }
}
