import SwiftUI
import AppKit

struct GitHubPanel: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var settings: SettingsStore
    @Environment(\.dismiss) private var dismiss

    struct Actions {
        var checkout: @MainActor (URL) async -> (GitHubRepository?, String?) = { root in
            async let repository = GitHubService.repository(in: root)
            async let branch = GitService.currentBranch(in: root)
            return await (repository, branch)
        }
        var connect: @MainActor (String, String) async -> GitHubService? = { host, endpoint in
            guard let token = await GitHubService.resolveToken(for: host) else { return nil }
            return GitHubService(apiBase: endpoint, token: token)
        }
        var push: @MainActor (URL, String) async -> Result<String, Error> = GitHubService.push
    }

    let initialPath: String?
    var actions = Actions()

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
    @State private var pending: Task<Void, Never>?
    private var busy: Bool { pending != nil }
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
                    if !busy, !tokenAvailable, error == nil, let repository {
                        Text("Sign in with `gh auth login --hostname \(repository.host)` and refresh.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    TextField("GitHub API base", text: $settings.githubAPIBase)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.caption, design: .monospaced))
                        .accessibilityLabel("GitHub API base URL")
                        .disabled(busy)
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
                                if let url = browserURL { NSWorkspace.shared.open(url) }
                            }
                            .disabled(browserURL == nil)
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
                            .disabled(busy || service == nil || pullRequest.headSHA == nil || reviewComment == nil)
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
                            .disabled(busy || service == nil || pullRequest.headSHA == nil || !canSubmitReview)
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
                                .disabled(busy || branch.isEmpty || repository == nil)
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
        .onChange(of: settings.githubAPIBase) { invalidateConnection() }
        .onChange(of: model.projectURL) {
            invalidateConnection()
            workspace = nil
            repository = nil
            branch = ""
            dismiss()
        }
    }

    private var browserURL: URL? {
        guard let repository, let pullRequest, let url = URL(string: pullRequest.htmlURL),
              url.scheme?.lowercased() == "https", url.host?.lowercased() == repository.host,
              url.user == nil, url.password == nil else { return nil }
        return url
    }

    private var reviewComment: GitHubReviewCommentInput? {
        guard !reviewPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !reviewBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return GitHubReviewCommentInput(path: reviewPath, line: reviewLine, body: reviewBody)
    }

    private var canSubmitReview: Bool {
        // Never silently drop inline text when its file path is missing.
        if !reviewBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && reviewComment == nil { return false }
        return reviewEvent == "APPROVE" || !reviewSummary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || (reviewEvent == "COMMENT" && reviewComment != nil)
    }

    private func invalidateConnection() {
        pending?.cancel()
        pending = nil
        service = nil
        tokenAvailable = false
        pullRequest = nil
        resetReview()
        notice = nil
        error = nil
    }

    private func resetReview() {
        reviewPath = initialPath ?? model.gitStatus.files.first?.path ?? ""
        reviewBody = ""
        reviewSummary = ""
        reviewLine = 1
        reviewEvent = "COMMENT"
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        notice = nil
        error = nil
        pending = Task {
            // A new endpoint or workspace may already own the progress indicator.
            defer { if !Task.isCancelled { pending = nil } }
            do {
                try Task.checkCancellation()
                try await action()
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    private func refresh() {
        let root = model.projectURL
        let configured = settings.githubAPIBase
        perform {
            service = nil
            tokenAvailable = false
            let (repo, current) = await actions.checkout(root)
            try Task.checkCancellation()
            let changed = workspace != root || repository?.host != repo?.host
                || repository?.fullName != repo?.fullName || branch != (current ?? "")
            workspace = root
            repository = repo
            branch = current ?? ""
            if changed {
                defaultBranch = "main"
                title = branch.replacingOccurrences(of: "-", with: " ")
                prBody = ""
                draft = false
                pullRequest = nil
                resetReview()
            }
            guard let repo else {
                throw GitHubError.message(String(localized: "No GitHub origin remote was found."))
            }
            let endpoint = try repo.apiEndpoint(configured: configured)
            guard let api = await actions.connect(repo.host, endpoint) else { return }
            try Task.checkCancellation()
            tokenAvailable = true
            let state = try await api.pullRequestState(repository: repo, branch: branch)
            try Task.checkCancellation()
            // Keep an unsent review during a failed refresh, with submission
            // disabled until the service verifies this exact revision again.
            if !changed && (pullRequest?.number != state.open?.number || pullRequest?.headSHA != state.open?.headSHA) {
                resetReview()
            }
            defaultBranch = state.base
            pullRequest = state.open
            service = api
        }
    }

    private func push() {
        guard let workspace, workspace == model.projectURL, repository != nil else { return }
        perform {
            let output = try await actions.push(workspace, branch).get()
            try Task.checkCancellation()
            notice = output.isEmpty ? "Pushed \(branch)." : output
        }
    }

    private func create() {
        guard workspace == model.projectURL, let repository, let service else { return }
        perform {
            let created = try await service.createPullRequest(
                repository: repository, title: title, body: prBody,
                head: branch, base: defaultBranch, draft: draft
            )
            try Task.checkCancellation()
            pullRequest = created
            notice = "Created pull request #\(created.number)."
        }
    }

    private func addComment() {
        guard workspace == model.projectURL, let repository, let pullRequest,
              let commit = pullRequest.headSHA, let service, let reviewComment else { return }
        perform {
            let url = try await service.addReviewComment(
                repository: repository, number: pullRequest.number, commitID: commit, comment: reviewComment
            )
            try Task.checkCancellation()
            notice = url
            reviewBody = ""
        }
    }

    private func submitReview() {
        guard workspace == model.projectURL, let repository, let pullRequest,
              let commit = pullRequest.headSHA, let service, canSubmitReview else { return }
        perform {
            let url = try await service.submitReview(
                repository: repository, number: pullRequest.number, event: reviewEvent,
                body: reviewSummary, comments: reviewComment.map { [$0] } ?? [], commitID: commit
            )
            try Task.checkCancellation()
            notice = url
            reviewSummary = ""
            reviewBody = ""
        }
    }
}
