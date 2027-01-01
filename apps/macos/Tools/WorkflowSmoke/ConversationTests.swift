@testable import Talos
import SwiftUI

extension WindowProbe {
    func appBridge() async throws {
        let html = """
        <script>
        (async () => {
          let failures = 0;
          for (const pair of [["", {}], ["bad", []], ["bad", {x: "a".repeat(256001)}], ["denied", {}]]) {
            try { await talos.callTool(...pair) } catch { failures++ }
          }
          const replies = await Promise.all([talos.callTool("slow"), talos.callTool("fast")]);
          await talos.callTool("done", { failures, replies });
        })();
        </script>
        """
        var calls = [String]()
        var valid = false
        try await show(MCPWebView(html: html, title: "Synthetic app", reloadToken: 0,
                                  onStateChange: { _ in }, onFailure: { _ in calls.append("failed") }) { name, args in
            calls.append(name)
            if name == "denied" { return .failure(Failure("Denied")) }
            if name == "slow" { try? await Task.sleep(for: .milliseconds(100)) }
            if name == "done" {
                valid = args["failures"] as? Int == 4 && args["replies"] as? [String] == ["slow", "fast"]
            }
            return .success(name)
        })
        try await wait("web app tool replies") { calls.contains("done") }
        guard valid, calls == ["denied", "slow", "fast", "done"] else { throw Failure("Web app bridge mismatch") }
        print("PASS native WebKit tool replies, invalid payloads, rejections and concurrent calls")
    }

    func toolDialogs() async throws {
        guard model.choice.provider == .local, model.settings.localURL == "http://127.0.0.1:" + CommandLine.arguments[2] else {
            throw Failure("The dialog tests require the isolated provider")
        }
        let file = model.projectURL.appendingPathComponent("Fixture.swift")
        model.showInspector = false
        model.settings.enableFileEdits = true
        model.newSession()
        try await show(ContentView())
        guard model.submit("/agent UI question") else { throw Failure("Question not submitted") }
        _ = try await expect("Choose a direction")
        try await press("North")
        try await closeSheet("Send answer")
        try await wait("answer received by fixture") {
            !self.model.hasActiveRuns && self.model.selected?.messages.last?.text == "Confirmed North"
        }
        let priorReview = model.settings.autoReviewTools
        defer { model.settings.autoReviewTools = priorReview }
        model.settings.autoReviewTools = true
        for (prompt, label) in [("UI replacement", "Replace this exact text"), ("UI patch", "Patch preview")] {
            model.newSession()
            guard model.submit("/agent " + prompt) else { throw Failure("Edit not submitted") }
            try await wait("edit approval") { self.model.pendingApproval != nil }
            _ = try await expect(label)
            _ = try await expect("Fixture.swift")
            let verdict = prompt == "UI replacement" ? "allow" : "deny"
            _ = try await expect("Review " + verdict, timeout: .seconds(15))
            guard model.pendingApproval != nil, model.approvalReview?.verdict.rawValue == verdict,
                  !model.approvalReviewing, model.approvalReviewError == nil else {
                throw Failure("Automatic review replaced the user’s approval decision")
            }
            try await closeSheet("Deny")
            try await wait("rejected edit") { !self.model.hasActiveRuns }
            guard try String(contentsOf: file, encoding: .utf8) == "let version = 2\n",
                  model.pendingApproval == nil else { throw Failure("Rejected edit affected the workspace") }
        }
        print("PASS native question response, replacement and patch previews, denial and unchanged file")
    }

    func conversationWorkflows() async throws {
        let user = ChatMessage(role: .user, text: "Fixture request", attachments: ["Fixture.swift"])
        let reply = ChatMessage(role: .assistant, text: "Fixture reply\n\n```swift\nlet version = 2\n```", model: "fixture:2b")
        let tool = ChatMessage(role: .tool, text: "Fixture.swift", toolName: "read_file", toolStatus: .succeeded)
        let failure = ChatMessage(role: .tool, text: "File unavailable", toolName: "read_file", toolStatus: .failed)
        var chat = Session(title: "Test conversation", projectPath: model.projectURL.path,
                           messages: [user, tool, failure, reply],
                           plan: [PlanStep(title: "First", status: .completed), PlanStep(title: "Second", status: .inProgress)],
                           queue: [QueuedPrompt(text: "Next step")])
        var checkpoint = RunCheckpoint()
        checkpoint.status = .paused
        checkpoint.pauseReason = .missingFileAction
        checkpoint.goalRequestID = user.id
        checkpoint.goalModel = "fixture:2b"
        checkpoint.goalRounds = 2
        checkpoint.goalLimit = 4
        chat.runCheckpoint = checkpoint
        model.sessions = [chat]
        model.selectedID = chat.id
        model.choices = [model.choice, ModelChoice(provider: .local, id: "fixture:7b"),
                         ModelChoice(provider: .openAI, id: "fixture-cloud")]
        model.localModels = [LocalModel(name: "fixture:2b", size: 1_234_567, parameterSize: "2B")]
        model.showInspector = true
        model.error = nil
        try await show(ContentView())
        _ = try await expect("Run paused")
        try await press("Change model")
        try await wait("model picker") { model.showModelPicker }
        model.showModelPicker = false
        try await settle()
        model.showInspector = false
        try await press("Edit queued message")
        _ = try await expect("Edit Queued Message")
        try await closeSheet()
        guard model.selected?.queue == chat.queue else { throw Failure("Cancelled edit changed the queue") }
        try await press("Remove queued message")
        try await wait("queue removal") { model.selected?.queue.isEmpty == true }
        model.renameTarget = chat
        try await closeSheet("Save")
        model.editingMessage = MessageEditTarget(sessionID: chat.id, messageID: user.id, text: user.text, attachments: [])
        try await closeSheet()
        guard model.selected?.messages == chat.messages else { throw Failure("Cancelling an edit changed the transcript") }
        model.showHelp = true
        _ = try await expect("Keyboard shortcuts")
        try await closeSheet("Done")
        model.showReasoningPicker = true
        try await closeSheet("Done")
        model.showQuickSwitcher = true
        try await wait("quick switcher") { !window.sheets.isEmpty }
        model.showQuickSwitcher = false
        try await wait("quick switcher dismissal") { window.sheets.isEmpty }
        model.showBackgroundTasks = true
        try await closeSheet("Done")
        model.showRecentDocuments = true
        try await closeSheet("Done")
        model.presentDebugSurface("approval")
        try await closeSheet("Deny")
        guard model.pendingApproval == nil else { throw Failure("Denied action still pending") }
        model.presentDebugSurface("hooktrust")
        try await closeSheet("Skip")
        guard model.pendingHookTrust == nil else { throw Failure("Skipped hook still pending") }
        model.presentDebugSurface("mcpapp")
        _ = try await expect("Sandboxed web view. External links open in your browser.")
        try await press("Reload")
        try await closeSheet("Close")
        guard model.activeMCPApp == nil else { throw Failure("App panel remained open") }
        model.showProjectBrowser = true
        _ = try await expect("Fixture.swift")
        try await press("Refresh")
        try await editField("Find files by name or path", "no-such-file")
        _ = try await expect("No matching files")
        try await press("Clear search")
        try await press("New File")
        try await press("Cancel")
        try await press("New File")
        try await editField("File name", "NewNote")
        try await press("Create")
        let note = model.projectURL.appendingPathComponent("NewNote.md")
        try await wait("new file") { FileManager.default.fileExists(atPath: note.path) }
        _ = try await expect("NewNote.md")
        try await closeSheet("Done")
        try FileManager.default.removeItem(at: note)
        model.showWorktreeSheet = true
        try await closeSheet()
        guard let original = model.currentProject else { throw Failure("No original project") }
        let occupied = model.projectURL.deletingLastPathComponent().appendingPathComponent("project-ui-check")
        try Data("keep".utf8).write(to: occupied, options: .withoutOverwriting)
        model.showWorktreeSheet = true
        try await editField("Worktree name", "UI Check")
        _ = try await expect(occupied.path + "-1")
        try await closeSheet("Create Worktree")
        guard model.projectURL.lastPathComponent == "project-ui-check-1",
              try Data(contentsOf: occupied) == Data("keep".utf8) else {
            throw Failure("Worktree creation did not preserve the occupied path")
        }
        model.openProject(original)
        model.showWorktrees = true
        _ = try await expect("Switch", role: "AXButton")
        try await press("Refresh")
        try await closeSheet("Done")
        await model.refreshGit()
        guard model.gitStatus.isRepository, model.gitStatus.files.count == 1 else { throw Failure("Missing fixture repository") }
        model.showGitPanel = true
        _ = try await expect("Fixture.swift")
        try await press("Add review comment")
        try await press("Cancel")
        try await press("Stage Hunk")
        try await wait("hunk staged") { model.gitStatus.files.first?.staged == true }
        try await press("Unstage Hunk")
        try await wait("hunk unstaged") { model.gitStatus.files.first?.staged == false }
        try await press("Stage File")
        try await wait("single file staged") { model.gitStatus.files.first?.staged == true }
        try await press("Unstage File")
        try await wait("single file unstaged") { model.gitStatus.files.first?.staged == false }
        try await press("Stage All")
        try await wait("file staged") { model.gitStatus.files.first?.staged == true }
        try await press("Unstage All")
        try await wait("file unstaged") { model.gitStatus.files.first?.staged == false }
        try await closeSheet("Done")
        guard try String(contentsOf: model.projectURL.appendingPathComponent("Fixture.swift"), encoding: .utf8) == "let version = 2\n" else {
            throw Failure("Staging changed the working file")
        }
        try await show(DiagnosticsPanel())
        // A cold language server has its own ten-second diagnostic deadline.
        _ = try await expect("Check Changed Files", role: "AXButton", enabled: true, timeout: .seconds(20))
        try await show(GitHubPanel(initialPath: "Fixture.swift"))
        _ = try await expect("No GitHub origin remote was found.")
        var opens = 0
        var quits = 0
        try await show(MenuBarPanel(onShow: { opens += 1 }, onQuit: { quits += 1 }))
        _ = try await expect("Ready in project")
        try await press("Open Talos")
        try await press("New chat")
        guard opens == 2, model.selectedID != chat.id else { throw Failure("New chat did not open from the menu") }
        model.error = "Menu fixture failure"
        _ = try await expect("Menu fixture failure")
        try await press("Quit")
        guard quits == 1 else { throw Failure("Quit callback missing") }
        model.error = nil
        let draft = DraftFixture()
        draft.attachments = [model.projectURL.appendingPathComponent("Fixture.swift")]
        try await show(ComposerFixture(draft: draft))
        try await press("Remove Fixture.swift")
        guard draft.attachments.isEmpty else { throw Failure("Removed attachment still in draft") }
        try await press("Send message")
        try await wait("local help command") {
            draft.text.isEmpty && self.model.selected?.messages.last?.text.contains("/help") == true
        }
        for (status, label) in [(RunCheckpoint.Status.failed, "Run failed"), (.cancelled, "Run stopped"),
                                (.interrupted, "Run interrupted"), (.running, "Fixture request")] {
            checkpoint.status = status
            checkpoint.pendingTool = status == .interrupted ? "write_file" : nil
            chat.runCheckpoint = checkpoint
            try await show(RunRecoveryBar(session: chat))
            _ = try await expect(label)
        }
        print("PASS transcript, model picker, recovery, approvals, files, worktrees and staging")
    }
}

private final class DraftFixture: ObservableObject {
    @Published var text = "/help"
    @Published var attachments = [URL]()
}

private struct ComposerFixture: View {
    @ObservedObject var draft: DraftFixture
    @FocusState private var focused: Bool

    var body: some View {
        ComposerView(draft: $draft.text, composerFocused: $focused, attachments: $draft.attachments)
    }
}
