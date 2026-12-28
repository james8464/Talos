@testable import Talos
import SwiftUI

extension WindowProbe {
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
        model.showProjectBrowser = true
        _ = try await expect("Fixture.swift")
        try await press("Refresh")
        try await closeSheet("Done")
        model.showWorktreeSheet = true
        try await closeSheet()
        model.showWorktrees = true
        _ = try await expect("Switch", role: "AXButton")
        try await closeSheet("Done")
        await model.refreshGit()
        guard model.gitStatus.isRepository, model.gitStatus.files.count == 1 else { throw Failure("Missing fixture repository") }
        model.showGitPanel = true
        _ = try await expect("Fixture.swift")
        try await press("Stage All")
        try await wait("file staged") { model.gitStatus.files.first?.staged == true }
        try await press("Unstage All")
        try await wait("file unstaged") { model.gitStatus.files.first?.staged == false }
        try await closeSheet("Done")
        guard try String(contentsOf: model.projectURL.appendingPathComponent("Fixture.swift"), encoding: .utf8) == "let version = 2\n" else {
            throw Failure("Staging changed the working file")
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
