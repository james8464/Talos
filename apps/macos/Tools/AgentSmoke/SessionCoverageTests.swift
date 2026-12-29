@testable import Talos
import Foundation

/// Runs in a fresh process with a disposable home and only the loopback provider.
@MainActor
func checkSessionCoverage(_ model: AppModel, home: URL) async throws {
    guard let root = model.currentProject, WorkspacePath.canonical(model.projectURL) == WorkspacePath.canonical(home),
          model.choice.provider == .local, model.choice.id == "fixture",
          model.settings.localURL.hasPrefix("http://127.0.0.1:") else {
        throw AgentSmoke.Failure("The session tests require the isolated fixture workspace.")
    }
    let suite = SessionChecks(model: model, root: root, home: home)
    try suite.navigation()
    try suite.commands()
    try await suite.queue()
    try await suite.profiles()
    try await suite.policy()
    try await suite.hooksAndRevisions()
    try await suite.steeringAndMemory()
    try await suite.repository()
    try await suite.mcpApp()
    try await suite.commandDestinations()
    try suite.exports()
}

@MainActor
private struct SessionChecks {
    let model: AppModel
    let root: Project
    let home: URL

    func check(_ ok: Bool, _ message: String) throws {
        guard ok else { throw AgentSmoke.Failure(message) }
    }

    func wait(_ message: String, until predicate: () -> Bool) async throws {
        for _ in 0..<500 {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw AgentSmoke.Failure("Timed out waiting for \(message)")
    }

    func selected() throws -> Session {
        guard let session = model.selected else { throw AgentSmoke.Failure("No selected task") }
        return session
    }

    func command(_ text: String, contains excerpt: String, accepted: Bool = true) throws {
        let previous = model.selected?.messages.last?.id
        try check(model.submit(text) == accepted, "Wrong acceptance for \(text)")
        let last = try selected().messages.last
        try check(last?.model == "Command" && last?.parentID == previous && last?.text.contains(excerpt) == true,
                  "Wrong command response for \(text)")
    }

    func navigation() throws {
        model.clearHistory()
        let first = try selected().id
        model.beginRename(first)
        model.commitRename(first, title: "   ")
        try check(model.renameTarget?.id == first, "Empty rename dismissed the editor")
        model.commitRename(first, title: "  " + String(repeating: "a", count: 121))
        try check(model.renameTarget == nil && model.selected?.title.count == 120, "Title length")
        try check(model.submit("/title Sample task"), "Task title")
        let inspector = model.showInspector
        model.performGesture(.none)
        model.performGesture(.toggleInspector)
        model.performGesture(.quickSwitcher)
        try check(model.showInspector != inspector && model.showQuickSwitcher, "Gesture navigation")
        model.performGesture(.newTask)
        let second = try selected()
        model.performGesture(.previousTask)
        try check(model.selectedID == first, "Previous gesture did not wrap")
        model.performGesture(.nextTask)
        try check(model.selectedID == second.id, "Next gesture did not wrap")
        model.search = "saMPle"
        try check(model.filteredSessions.map(\.id) == [first], "Case-insensitive title search")
        model.selectAdjacentTask(1)
        try check(model.selectedID == first, "Navigation outside filter")
        model.search = "missing"
        model.selectAdjacentTask(-1)
        try check(model.selectedID == first, "Empty search changed selection")
        model.search = ""
        model.setUnread(true, for: second.id)
        try check(model.nextAttentionID == second.id, "Next unread task")
        model.selectNextAttention()
        model.clearUnread()
        try check(!model.hasUnread && model.selectedID == second.id, "Clear unread")
        try check(model.submit("/pin") && model.selected?.isPinned == true, "Pin command")
        try check(model.submit("/archive") && model.selectedID == first &&
                  model.archivedSessions.map(\.id) == [second.id], "Archive selection")
        model.unarchive(second.id)
        let restored = try selected()
        try check(restored.id == second.id && restored.isPinned && !restored.archived, "Unarchive lost pin")
        model.requestDelete(second.id)
        model.confirmDelete()
        try check(model.selectedID == first && model.deleteCandidate == nil, "Delete confirmation")
        model.restoreDeleted(restored, at: -1)
        model.restoreDeleted(restored, at: 99)
        try check(model.sessions.count == 2 && model.sessions.first == restored, "Undo delete duplicated task")

        let directory = home.appendingPathComponent("other", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let other = model.projects.open(path: directory.path)
        model.openProject(other)
        try check(model.filteredSessions.count == 1 && model.selected?.projectPath == other.path,
                  "Opening an empty project must start a task there")
        model.renameProject(other, to: "  Other fixture  ")
        try check(model.currentProject?.name == "Other fixture", "Project rename")
        try command("/init", contains: "Created ")
        let instructions = directory.appendingPathComponent("AGENTS.md")
        let contents = try String(contentsOf: instructions, encoding: .utf8)
        try check(contents.contains("# Other fixture"), "Generated project instructions")
        try command("/init", contains: "already exists")
        try check(try String(contentsOf: instructions, encoding: .utf8) == contents, "Overwrote instructions")
        model.selected?.approvedTools = ["write_file"]
        model.moveChat(try selected().id, to: root)
        try check(model.currentProject?.id == root.id && model.selected?.approvedTools.isEmpty == true &&
                  model.filteredSessions.count == 3, "Move carried workspace approvals")
        model.newChat(in: other)
        let latest = model.selectedID
        model.openProject(root)
        model.openProject(other)
        try check(model.selectedID == latest, "Reopening project lost latest task")
        model.openProject(root)
        model.clearHistory()
        model.delete(try selected().id)
        try check(model.sessions.count == 1 && model.selected?.projectPath == root.path, "Deleted last task")
        print("PASS session navigation, search, archive, undo delete, project moves and initialization")
    }

    func commands() throws {
        let settings: [(String, SettingsSection)] = [
            ("config", .general), ("permissions", .tools), ("providers", .providers), ("profiles", .profiles),
            ("policy", .policy), ("catalog", .plugins), ("hooks", .hooks), ("models", .models),
            ("memory", .memory), ("suggestions", .chronicle), ("remote", .remote)
        ]
        for (name, section) in settings {
            try check(model.submit("/" + name) && model.settingsSection == section, "Settings routing for \(name)")
        }
        try check(model.selected?.messages.isEmpty == true, "Opening settings wrote to the transcript")
        model.showQuickSwitcher = false
        try check(model.submit("/resume old task") && model.resumeQuery == "old task" && model.showQuickSwitcher,
                  "Resume query")
        try check(model.submit("/model") && model.showModelPicker, "Model picker")
        try check(model.submit("/diff") && model.showGitPanel, "Diff panel")
        model.showGitPanel = false
        try check(model.submit("/pr") && model.showGitPanel, "Pull request panel")
        try check(model.submit("/worktree") && model.showWorktreeSheet, "Worktree sheet")
        try check(model.submit("/worktrees") && model.showWorktrees, "Worktree list")
        for name in ["rename", "merge", "fanout", "delegate"] {
            try command("/" + name, contains: "Usage:", accepted: false)
        }
        for text in ["/unknown", "/steer", "/steer correction", "/skill missing-fixture", "/terminal arguments"] {
            model.error = nil
            try check(!model.submit(text) && model.error != nil, "Invalid command accepted: \(text)")
        }
        for text in ["/terminal", "/side", "/help"] {
            try check(!model.submit(text, attachments: [home.appendingPathComponent("source.swift").path]),
                      "Disallowed attachment accepted: \(text)")
        }
        for (text, expected) in [
            ("/help", "/queue"), ("/agents", "audit"), ("/plugins", "No plugins"),
            ("/skills", "No skills"), ("/mcp", "No MCP tools"), ("/add-dir", "Open Folder"),
            ("/queue", "Queue is empty"), ("/todos", "No plan"), ("/usage", "All tasks:"),
            ("/cost", "This task:"), ("/status", root.path),
            ("/rewind", "Nothing to rewind"), ("/undo", "No tracked turn"),
            ("/undo-turn 0", "Usage:"), ("/undo-edit", "No file write"), ("/undo-patch", "No patch")
        ] {
            try command(text, contains: expected)
        }
        try command("/context", contains: model.contextLabel)
        model.selected?.plan = [PlanStep(title: "built", status: .completed),
                                PlanStep(title: "testing", status: .inProgress), PlanStep(title: "release")]
        try command("/todos", contains: "✓ built\n→ testing\n· release")
        try check(model.submit("/clear") && model.selected?.messages.isEmpty == true &&
                  model.selected?.plan.isEmpty == true, "Clear left stale state")
        print("PASS command routing, invalid input, settings and transcript summaries")
    }

    func exports() throws {
        model.newChat(in: root)
        let directory = home.appendingPathComponent(".talos/exports")
        let output = "First line\n```\nlast line"
        model.selected?.title = "Résumé / A"
        model.selected?.messages = [
            ChatMessage(role: .system, text: "hidden fixture"),
            ChatMessage(role: .user, text: "fixture input"),
            ChatMessage(role: .tool, text: output, toolName: "read_file"),
            ChatMessage(role: .assistant, text: "fixture output", model: "fixture")
        ]
        func export() throws -> URL {
            try command("/export", contains: "Exported to ")
            let reply = try selected().messages.last?.text ?? ""
            let path = String(reply.dropFirst("Exported to ".count))
            let url = URL(fileURLWithPath: path)
            try check(WorkspacePath.contains(url, in: directory) && url.pathExtension == "md", "Export location")
            return url
        }
        let first = try export()
        let second = try export()
        let contents = try String(contentsOf: first, encoding: .utf8)
        try check(first != second && FileManager.default.fileExists(atPath: second.path) &&
                  contents.contains("# Résumé / A") && !contents.contains("hidden fixture") &&
                  contents.contains("## User\n\nfixture input") && contents.contains("## fixture\n\nfixture output") &&
                  !contents.contains("Exported to "), "Repeated export overwrote a transcript or exposed internal text")
        try check(contents.contains("### Tool · read_file\n\n````\n" + output + "\n````"), "Tool output broke the Markdown fence")
        print("PASS rapid Markdown exports, nested code fences and system message omission")
    }

    func queue() async throws {
        let original = try selected().id
        let attachment = home.appendingPathComponent("source.swift").path
        try check(model.submit("/queue first", attachments: [attachment]) && model.submit("/queue second"),
                  "Queue submission")
        guard let item = try selected().queue.first, let destination = item.destination else {
            throw AgentSmoke.Failure("Queued destination")
        }
        try check(item.attachmentText?.contains("smokeValue") == true &&
                  item.canSendAutomatically(provider: "local", model: "fixture", destination: destination),
                  "Queued attachment snapshot")
        try check(!model.setMode(.chat) && !model.updateQueued(item.id, text: " \n") &&
                  !model.updateQueued(UUID(), text: "missing"), "Queue guards")
        try check(model.updateQueued(item.id, text: " revised ") && model.selected?.queue.first?.text == "revised",
                  "Queue update")
        try command("/queue", contains: "• revised\n• second")
        model.selected?.approvedTools = ["write_file"]
        try check(model.submit("/fork"), "Fork refused")
        let fork = try selected()
        try check(fork.forkedFromSessionID == original && fork.approvedTools.isEmpty && fork.queue.isEmpty &&
                  fork.messages.count == 1 && fork.messages.first?.id != model.sessions.last?.messages.first?.id,
                  "Fork inherited queued work, approvals or message identity")
        model.removeQueued(item.id)
        model.selectedID = original
        try check(model.selected?.queue.map(\.text) == ["second"], "Queue removal affected wrong task")
        model.clearQueue()
        model.setChatOnly(true)
        try check(model.selected?.mode == .chat && model.selected?.approvedTools.isEmpty == true, "Mode change")
        model.setChatOnly(false)
        let stale = await model.submitFromComposer("/clear", attachments: [], sessionID: fork.id)
        try check(!stale && model.selected?.messages.count == 1, "Stale composer acted on another task")
        try check(model.submit("/new") && model.selectedID != original, "New command")
        try check(model.submit("/doctor"), "Doctor submission")
        try await wait("diagnostics") { model.selected?.messages.last?.text.contains("Talos Doctor") == true }
        try check(model.selected?.messages.last?.text.contains("Workspace: " + root.path) == true, "Doctor workspace")
        print("PASS queue snapshots, updates, fork isolation, mode changes and diagnostics")
    }

    func profiles() async throws {
        let original = model.captureProfile(name: "original")
        var profile = original
        profile.name = "Planning"
        profile.model = "fixture-specialist"
        profile.sandbox = .readOnly
        profile.enableFileEdits = false
        model.profiles.upsert(profile)
        model.applyProfile(profile)
        try check(model.profiles.active == profile && model.choice.id == profile.model &&
                  !model.settings.enableFileEdits && model.settings.sandboxMode == .readOnly, "Apply profile")
        try await wait("reasoning controls") { !model.modelCapabilities.reasoningOptions.isEmpty }
        let level = model.modelCapabilities.reasoningOptions[0].id
        try check(model.submit("/reasoning") && model.showReasoningPicker &&
                  !model.submit("/reasoning unavailable") && model.submit("/reasoning " + level.uppercased()) &&
                  model.reasoningSelection == level, "Reasoning level selection")
        model.applyProfile(original)
        model.clearActiveProfile()
        model.profiles.remove(profile)
        try check(model.profiles.activeID == nil && model.choice.id == "fixture" &&
                  model.settings.sandboxMode == original.sandbox && !model.submit("/reasoning"), "Restore profile")
        model.reloadPolicy()
        try check(model.managedPolicy == nil && model.policyError == nil, "Unexpected policy in temporary home")
        print("PASS profile application, reasoning controls and reset")
    }
}

private extension SessionChecks {
    func commandDestinations() async throws {
        let source = try selected().id
        let other = model.projects.open(path: home.appendingPathComponent("other").path)
        for (request, result) in [("/doctor", "Workspace: " + root.path), ("/merge missing", "Merge failed:"),
                                  ("/worktree missing", "Worktree failed:")] {
            let before = try selected().messages.count
            try check(model.submit(request), "Start asynchronous command")
            model.newChat(in: other)
            let target = try selected().id
            try await wait("command completion for " + request) {
                model.sessions.first(where: { $0.id == source })?.messages.count != before ||
                    model.selected?.messages.isEmpty != true
            }
            let origin = model.sessions.first { $0.id == source }
            try check(model.selectedID == target && model.selected?.messages.isEmpty == true &&
                      origin?.messages.last?.text.contains(result) == true && origin?.isUnread == true,
                      "\(request) followed the selection into a different workspace")
            model.openProject(root)
            try check(model.selectedID == source, "Command lost originating task")
        }
        print("PASS asynchronous commands retain their original task and workspace")
    }
}

private extension SessionChecks {
    func policy() async throws {
        let original = model.choice
        let file = home.appendingPathComponent(".config/talos/policy.json")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let policy = ManagedPolicy(name: "Fixture", provider: .local, model: "fixture-specialist",
                                   reasoning: "high", sandbox: .readOnly, enableFileEdits: false, hooks: [])
        try JSONEncoder().encode(policy).write(to: file)
        model.reloadPolicy()
        model.choose(original)
        model.setReasoning("low")
        try check(model.managedPolicy == policy && model.choice.id == policy.model &&
                  model.reasoningSelection == "high" && model.hooks.managedLocked, "Managed model or hook bypass")
        try Data("invalid".utf8).write(to: file)
        model.reloadPolicy()
        try check(model.policyError != nil && model.managedPolicy == policy &&
                  model.settings.sandboxMode == .readOnly, "Failed reload unlocked policy")
        try JSONEncoder().encode(ManagedPolicy(model: original.id)).write(to: file)
        model.reloadPolicy()
        try check(model.choice == original && !model.hooks.managedLocked, "Replacing policy retained stale locks")
        try FileManager.default.removeItem(at: file)
        model.reloadPolicy()
        await model.refreshChoices()
        try check(model.managedPolicy == nil && model.policyError == nil, "Removing policy failed")
        print("PASS policy enforcement, malformed reload, replacement and removal")
    }

    func hooksAndRevisions() async throws {
        model.settings.chronicleEnabled = true
        model.settings.enableFileEdits = true
        model.settings.sandboxMode = .workspaceWrite
        let onStart = HookDefinition(name: "start", event: .sessionStart,
                                     command: #"echo '{"context":"session started"}'"#, trusted: true)
        model.hooks.add(onStart)
        model.newSession()
        let id = try selected().id
        try await wait("session hook") { model.selected?.messages.last?.model == "Hook" }
        try check(model.selected?.messages.last?.text.contains("session started") == true, "Hook context lost")
        model.hooks.remove(onStart)
        model.clearCurrentSession()
        let block = HookDefinition(name: "block", event: .userPromptSubmit,
                                   command: #"echo '{"decision":"block","reason":"fixture rule"}'"#)
        model.hooks.add(block)
        let blocked = Task { await model.submitWithHooks("SESSION_FIXTURE_47", sessionID: id) }
        try await wait("trust sheet") { model.pendingHookTrust != nil }
        guard let request = model.pendingHookTrust else { throw AgentSmoke.Failure("Missing trust request") }
        model.resolveHookTrust(.skip, for: UUID())
        try check(model.pendingHookTrust?.id == request.id, "A stale trust decision was accepted")
        model.resolveHookTrust(.runOnce, for: request.id)
        let accepted = await blocked.value
        try check(!accepted && model.error?.contains("fixture rule") == true &&
                  model.selected?.messages.isEmpty == true && model.hooks.enabled.first?.trusted == false,
                  "Blocked submission changed history or trust")
        let skipped = Task { await model.submitWithHooks("SESSION_FIXTURE_47", sessionID: id) }
        try await wait("second trust sheet") { model.pendingHookTrust != nil }
        if let request = model.pendingHookTrust { model.resolveHookTrust(.skip, for: request.id) }
        try check(await skipped.value, "Skipping hook blocked the prompt")
        try await wait("first response") { !model.hasActiveRuns }
        let messages = try selected().messages
        guard messages.count == 2, messages[1].text == "session-reply" else {
            throw AgentSmoke.Failure("Hook skip did not reach provider")
        }
        try check(model.chronicle.events.contains { $0.sessionID == id }, "Missing local activity record")
        model.hooks.setTrusted(block, true)
        model.editMessage(id, messages[0].id)
        guard let edit = model.editingMessage else { throw AgentSmoke.Failure("Edit target") }
        if case .success = await model.commitEditMessage(edit, text: " ") { throw AgentSmoke.Failure("Empty edit") }
        if case .success = await model.commitEditMessage(edit, text: "SESSION_FIXTURE_47 edited") {
            throw AgentSmoke.Failure("Blocked edit ran")
        }
        if case .success = await model.retryMessage(id, messages[1].id) { throw AgentSmoke.Failure("Blocked retry ran") }
        try check(model.selected?.messages == messages, "Rejected revision mutated history")
        model.hooks.remove(block)
        let extra = HookDefinition(name: "context", event: .userPromptSubmit, command: #"echo '{"context":"hook marker"}'"#)
        model.hooks.add(extra)
        let revision = Task { await model.commitEditMessage(edit, text: "SESSION_FIXTURE_47 edited") }
        try await wait("edit trust") { model.pendingHookTrust != nil }
        if let request = model.pendingHookTrust { model.resolveHookTrust(.alwaysTrust, for: request.id) }
        let revised = try await revision.value.get()
        try await wait("edited reply") { !model.hasActiveRuns }
        guard let reply = try selected().messages.last else { throw AgentSmoke.Failure("No revised reply") }
        try check(model.selected?.messages.first?.id == revised &&
                  model.selected?.messages.first?.text.contains("hook marker") == true &&
                  model.hooks.enabled.first?.trusted == true, "Edit lost hook context or trust")
        _ = try await model.retryMessage(id, reply.id).get()
        try await wait("retried reply") { !model.hasActiveRuns }
        try check(model.selected?.messages.last?.retryOf == reply.id, "Retry lost provenance")
        try check(model.selected?.messages.first?.text.components(separatedBy: "hook marker").count == 2,
                  "Retry repeated the same hook context")
        model.hooks.remove(extra)
        try check(model.submit("/rewind") && model.selected?.messages.last?.text == "Rewound the last turn.", "Rewind")
        if case .success = await model.commitEditMessage(edit, text: "stale") { throw AgentSmoke.Failure("Stale edit") }
        if case .success = await model.retryMessage(id, reply.id) { throw AgentSmoke.Failure("Stale retry") }
        try check(!model.submit("/retry"), "Retry launched after rewind")
        for action in [ChronicleAction.openMemory, .reviewChanges, .retry, .draft] {
            model.performSuggestion(AmbientSuggestion(title: "Fixture", detail: "", action: action, prompt: "draft"))
            switch action {
            case .openMemory: try check(model.settingsSection == .memory, "Memory suggestion")
            case .reviewChanges: try check(model.showGitPanel, "Review suggestion")
            case .retry: try check(model.settingsSection == .chronicle && !model.hasActiveRuns, "Retry suggestion")
            default: try check(model.pendingDraft == "draft", "Draft suggestion")
            }
        }
        print("PASS hook trust, blocking, context, edit, retry, rewind and suggestions")
    }
}

private extension SessionChecks {
    func git(_ folder: URL, _ arguments: String...) async throws {
        let result = await ToolRunner.runProcessDirect("/usr/bin/git", arguments, directory: folder, timeout: 10)
        try check(!result.timedOut && result.code == 0, "Temporary repository setup: " + result.text)
    }

    func runCommand(_ text: String, contains result: String) async throws {
        let previous = try selected().messages.last?.id
        try check(model.submit(text), "Start " + text)
        try await wait("completion for " + text) {
            !model.hasActiveRuns && model.selected?.messages.last?.id != previous
        }
        try check(model.selected?.messages.last?.text.contains(result) == true, "Result for " + text)
    }

    func repository() async throws {
        let directory = home.appendingPathComponent("repository", isDirectory: true).standardizedFileURL
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try await git(directory, "init", "--quiet", "--template=", "--initial-branch=main")
        try await git(directory, "config", "user.email", "fixture@example.invalid")
        try await git(directory, "config", "user.name", "Fixture")
        let file = directory.appendingPathComponent("example.txt")
        try Data("base\n".utf8).write(to: file)
        try await git(directory, "add", "example.txt")
        try await git(directory, "commit", "-q", "-m", "Baseline")
        let project = model.projects.open(path: directory.path)
        model.openProject(project)
        model.error = nil
        try check(model.submit("/review --invalid") && model.error?.contains("Usage:") == true, "Review scope")
        try await runCommand("/review", contains: "No tracked changes")
        try await runCommand("/review --commit missing", contains: "Review failed")
        try Data("SESSION_FIXTURE_47\n".utf8).write(to: file)
        try await git(directory, "add", "example.txt")
        try await runCommand("/security-review --staged", contains: "session-reply")
        try check(model.selected?.messages.last?.text.contains("Review · Staged changes") == true &&
                  model.selected?.messages.last?.text.contains("SESSION_FIXTURE_47") == false,
                  "Review retained diff instead of report")
        try await git(directory, "commit", "-q", "-m", "Reviewed")
        try await runCommand("/review --commit HEAD", contains: "Review · Commit HEAD")
        try await runCommand("/delegate @audit SESSION_FIXTURE_47 audit", contains: "session-reply")
        try await runCommand("/subagent SESSION_FIXTURE_47 investigate", contains: "session-reply")
        try await runCommand("/fanout SESSION_FIXTURE_47 first | SESSION_FIXTURE_47 second", contains: "session-reply")
        try check(model.selected?.messages.last?.text.components(separatedBy: "session-reply").count == 3,
                  "Fanout omitted a result")
        let worktree = try await model.createWorktree(name: "Feature").get()
        let location = URL(fileURLWithPath: worktree.path, isDirectory: true)
        guard WorkspacePath.contains(location, in: home), worktree.path != project.path else {
            throw AgentSmoke.Failure("Worktree escaped temporary project")
        }
        try Data("merged\n".utf8).write(to: location.appendingPathComponent("example.txt"))
        try await git(location, "commit", "-qam", "Feature")
        model.openProject(project)
        try await wait("worktree list for original project") {
            model.worktrees.contains { $0.path == project.path && $0.isCurrent } &&
                model.worktrees.contains { $0.path == worktree.path && !$0.isCurrent }
        }
        guard let tree = model.worktrees.first(where: { $0.path == worktree.path && !$0.isCurrent }) else {
            throw AgentSmoke.Failure("No linked worktree")
        }
        model.openWorktree(tree)
        try check(model.currentProject?.id == worktree.id && !model.showWorktrees, "Open linked worktree")
        model.openProject(project)
        _ = try await model.mergeWorktree(tree).get()
        try check(try Data(contentsOf: file) == Data("merged\n".utf8), "Merged contents")
        _ = try await model.removeWorktree(tree).get()
        try check(!FileManager.default.fileExists(atPath: location.path), "Worktree removal")
        try await edits(in: model.projectURL, file: model.projectURL.appendingPathComponent("example.txt"))
        try await parallel(in: directory)
        try await backgroundGit(project)
        model.openProject(root)
        print("PASS disposable repository reviews, delegation, merging and file recovery")
    }

    func backgroundGit(_ project: Project) async throws {
        let source = try selected().id
        try check(model.submit("/worktree background"), "Background worktree")
        model.newChat(in: root)
        let target = try selected().id
        try await wait("background worktree") {
            model.sessions.first { $0.id == source }?.messages.last?.text.hasPrefix("Created worktree ") == true
        }
        let checkouts = await GitService.listWorktrees(in: URL(fileURLWithPath: project.path))
        guard let branch = checkouts.first(where: { $0.branch?.hasSuffix("background") == true })?.branch else {
            throw AgentSmoke.Failure("Worktree was created in the wrong repository")
        }
        try check(model.selectedID == target && model.currentProject?.id == root.id,
                  "Worktree completion interrupted another task")
        model.openProject(project)
        let previous = try selected().messages.count
        try check(model.submit("/merge " + branch), "Background merge")
        model.newChat(in: root)
        try await wait("merge result") {
            model.sessions.first { $0.id == source }?.messages.count != previous
        }
        let response = model.sessions.first { $0.id == source }?.messages.last
        try check(response?.model == "Command" && response?.text.hasPrefix("Merge failed") == false &&
                  model.selected?.messages.isEmpty == true, "Merge ran outside its originating workspace")
    }

    func edits(in directory: URL, file: URL) async throws {
        let original = try Data(contentsOf: file)
        let written = Data("revised\n".utf8)
        let checkpoint = FileWriteCheckpoint.capture(file: file, root: directory, written: written)
        model.selected?.fileWriteCheckpoint = checkpoint
        try written.write(to: file)
        try command("/undo-edit", contains: "Restore the prior file contents")
        try Data("outside change".utf8).write(to: file)
        try command("/undo-edit example.txt", contains: "file changed")
        try check(try Data(contentsOf: file) == Data("outside change".utf8), "Undo overwrote an intervening edit")
        try written.write(to: file)
        try command("/undo-edit example.txt", contains: "Undid the file write")
        try check(try Data(contentsOf: file) == original, "Undo file write")
        for change in ["first", "second"] {
            guard let capture = EditHistory.prepare(file: file, in: directory) else {
                throw AgentSmoke.Failure("Could not capture fixture history")
            }
            let data = Data(change.utf8)
            try data.write(to: file)
            var result = ToolResult.ok("changed")
            result.editChanges = capture.finish(in: directory, written: data)
            model.selected?.editHistory.record(result, turnID: UUID())
        }
        _ = try selected().editHistory.previewUndo(turns: 2)
        try command("/undo-turn 2", contains: "/undo-turn 2 confirm")
        try check(try Data(contentsOf: file) == Data("second".utf8), "Preview changed a file")
        try command("/undo-turn 2 confirm", contains: "Restored native file edits")
        try check(try Data(contentsOf: file) == original, "Multi-turn recovery")
        let patch = "--- a/example.txt\n+++ b/example.txt\n@@ -1 +1 @@\n-merged\n+revised\n"
        try written.write(to: file)
        model.selected?.patchCheckpoint = PatchCheckpoint(patch: patch, workspace: WorkspacePath.canonical(directory).path)
        try command("/undo-patch", contains: "/undo-patch confirm")
        try check(model.submit("/undo-patch confirm"), "Reverse patch")
        try await wait("patch reversal") { !model.hasActiveRuns }
        try check(try Data(contentsOf: file) == original && model.selected?.patchCheckpoint == nil, "Patch recovery")
    }
}

private extension SessionChecks {
    func parallel(in directory: URL) async throws {
        model.settings.autoReviewTools = true
        model.settings.approvalPolicy = .onRequest
        let request = "/implement-parallel SESSION_FIXTURE_47 implement left | SESSION_FIXTURE_47 implement right"
        try command("/implement-parallel missing", contains: "Usage:")
        try check(model.submit(request), "Start parallel implementation")
        try await wait("independent approval review") { model.pendingApproval != nil && !model.approvalReviewing }
        try check(model.approvalReview?.verdict == .caution && model.approvalReview?.failed == false &&
                  model.pendingApproval?.toolName == "implement_parallel", "Wrong approval recommendation")
        model.resolveApproval(.deny)
        try await wait("declining implementation") { !model.hasActiveRuns }
        let before = await GitService.listWorktrees(in: directory)
        try check(before.count == 1, "Denied work created a worktree")
        model.settings.autoReviewTools = false
        try check(model.submit(request), "Restart parallel implementation")
        try await wait("parallel worktree approval") { model.pendingApproval != nil }
        model.resolveApproval(.allowOnce)
        try await wait("isolated implementations") { !model.hasActiveRuns }
        let trees = await GitService.listWorktrees(in: directory).filter { !$0.isCurrent }
        try check(trees.count == 2 && model.showWorktrees &&
                  !FileManager.default.fileExists(atPath: directory.appendingPathComponent("change.txt").path),
                  "Parallel work escaped its worktrees")
        let summaries = try selected().messages.suffix(2).map(\.text)
        try check(summaries.count == 2 && summaries.allSatisfy {
            $0.contains("session-reply") && !$0.contains("Implementation incomplete")
        }, "Parallel tasks reported incomplete results")
        for tree in trees {
            let root = URL(fileURLWithPath: tree.path, isDirectory: true)
            try check(WorkspacePath.contains(root, in: home), "Unexpected worktree path")
            try check(try Data(contentsOf: root.appendingPathComponent("change.txt")) == Data("isolated".utf8),
                      "Missing isolated edit")
        }
        print("PASS approval review, denial, single-use approval and isolated parallel edits")
    }
}

private extension SessionChecks {
    func steeringAndMemory() async throws {
        model.newSession()
        let hook = HookDefinition(name: "steer", event: .userPromptSubmit,
                                  command: #"echo '{"decision":"block","reason":"fixture rule"}'"#)
        model.hooks.add(hook)
        for reason in [RunCheckpoint.PauseReason.correctionChanged, .hookBlocked] {
            model.send("SESSION_FIXTURE_47 setup")
            try check(model.submit("/steer correction"), "Initial correction")
            try await wait("steering hook") { model.pendingHookTrust != nil }
            guard let request = model.pendingHookTrust, let item = try selected().queue.first else {
                throw AgentSmoke.Failure("No correction awaiting trust")
            }
            if reason == .correctionChanged {
                try check(model.updateQueued(item.id, text: "revision"), "Edit pending correction")
                model.resolveHookTrust(.skip, for: request.id)
            } else {
                model.resolveHookTrust(.runOnce, for: request.id)
            }
            try await wait("steering pause") { !model.hasActiveRuns }
            try check(model.selected?.runCheckpoint?.pauseReason == reason &&
                      model.selected?.queue.map(\.text) == [reason == .correctionChanged ? "revision" : "correction"],
                      "Lost a blocked or changed correction")
            model.clearCurrentSession()
        }
        model.hooks.remove(hook)
        model.send("SESSION_FIXTURE_47 start")
        try check(model.isStreaming && model.submit("SESSION_FIXTURE_47 queued") &&
                  model.submit("/steer SESSION_FIXTURE_47 correction") && !model.submit("/steer duplicate"),
                  "Enqueue and steer a running task")
        try await wait("queued answer after correction") {
            !model.hasActiveRuns && model.selected?.queue.isEmpty == true
        }
        let messages = try selected().messages
        try check(messages.filter { $0.role == .user }.map(\.text) == [
            "SESSION_FIXTURE_47 start", "SESSION_FIXTURE_47 correction", "SESSION_FIXTURE_47 queued"
        ] && messages.last?.text == "session-reply", "Correction and queued prompt ordering")
        let hooks = [HookEvent.preToolUse, .postToolUse].map {
            HookDefinition(name: "memory", event: $0, command: #"echo '{"context":"memory hook"}'"#,
                           matcher: "remember", trusted: true)
        }
        hooks.forEach { model.hooks.add($0) }
        try await runCommand("SESSION_FIXTURE_47 save", contains: "session-reply")
        hooks.forEach { model.hooks.remove($0) }
        try check(model.hooks.log.filter { $0.hookName == "memory" && $0.status == "OK" }.count == 2 &&
                  model.selected?.messages.contains { $0.text.contains("memory hook") } == true,
                  "Pre- or post-tool hook missing")
        try check(model.memories.memories.map(\.text) == ["fixture preference"] &&
                  model.memories.activeGoals.map(\.text) == ["fixture goal"], "Save preferences and goal")
        try await runCommand("SESSION_FIXTURE_47 completed", contains: "session-reply")
        model.memories.reload()
        try check(model.memories.goals.count == 1 && model.memories.goals.first?.goalStatus == .completed &&
                  model.memories.activeGoals.isEmpty, "Case-insensitive goal completion")
        try await runCommand("SESSION_FIXTURE_47 remove", contains: "session-reply")
        model.memories.reload()
        try check(model.memories.goals.isEmpty && model.memories.memories.count == 1, "Remove goal retained memory")
        print("PASS steering, queue order, persistent preference and goal lifecycle")
    }
}

private extension SessionChecks {
    /// A local stdio peer exercises the same bidirectional RPC path as an installed MCP app.
    static let peer = #"""
    import json, sys
    def send(**message):
        print(json.dumps(dict(jsonrpc="2.0", **message)), flush=True)

    uri = "ui://session/panel"
    for line in sys.stdin:
        request = json.loads(line)
        if "id" not in request:
            continue
        method = request["method"]
        if method == "initialize":
            result = {"capabilities": {"tools": {}, "resources": {}}}
        elif method == "tools/list":
            result = {"tools": [{"name": "panel", "description": "Fixture app",
                                 "_meta": {"ui": {"resourceUri": uri}}}]}
        elif method == "resources/list":
            result = {"resources": [{"uri": uri, "name": "Panel"}]}
        elif method == "resources/templates/list":
            result = {"resourceTemplates": [{"uriTemplate": "ui://session/{id}", "name": "Detail"}]}
        elif method == "resources/read":
            result = {"contents": [{"uri": uri, "mimeType": "text/html", "text": "<p>Fixture</p>"}]}
        elif method == "tools/call":
            operation = request["params"]["arguments"]["operation"]
            if operation == "form":
                send(id="ask", method="elicitation/create", params={
                    "message": "Fixture form", "requestedSchema": {"type": "object",
                    "properties": {"label": {"type": "string"}}, "required": ["label"]}})
                response = json.loads(next(sys.stdin))
                text = response["result"]["content"]["label"]
            else:
                send(id="sample", method="sampling/createMessage", params={
                    "systemPrompt": "Sampling fixture", "maxTokens": 8, "temperature": 0.25,
                    "messages": [{"role": "assistant", "content": "prior"},
                                 {"role": "user", "content": [
                                     {"type": "text", "text": "SESSION_FIXTURE_47 " + operation},
                                     {"type": "image", "mimeType": "image/png", "data": "YQ=="}]}]})
                response = json.loads(next(sys.stdin))
                text = response["error"]["message"] if "error" in response else response["result"]["content"]["text"]
                if operation == "delayed" and "result" in response:
                    text = response["result"]["model"] + ": " + text
            result = {"content": [{"type": "text", "text": text}]}
        else:
            send(id=request["id"], error={"code": -32601, "message": "Unknown method"})
            continue
        send(id=request["id"], result=result)
    """#

    func mcpApp() async throws {
        let server = MCPServerConfig(name: "Fixture", command: "/usr/bin/python3", args: ["-I", "-u", "-c", Self.peer])
        model.settings.addMCPServer(server)
        await model.reloadMCP()
        try await wait("MCP connection after policy reloads") { model.mcpTools.contains { $0.serverID == server.id } }
        await model.refreshMCPResources()
        guard let tool = model.mcpTools.first, tool.serverID == server.id,
              model.mcpResources.count == 1, model.mcpResourceTemplates.count == 1 else {
            throw AgentSmoke.Failure("MCP fixture discovery failed: \(model.mcpStatus)")
        }
        try command("/mcp", contains: tool.toolName)
        await model.presentMCPApp(for: tool.toolName)
        try check(model.activeMCPApp?.html == "<p>Fixture</p>", "Missing MCP app resource")
        if case .success = await model.callMCPAppTool("panel", serverName: "Other", arguments: [:]) {
            throw AgentSmoke.Failure("MCP app reached an unrelated server")
        }
        func invoke(_ operation: String) -> Task<String, Error> {
            Task { try await model.callMCPAppTool("panel", serverName: server.name,
                                                   arguments: ["operation": operation]).get() }
        }
        let form = invoke("form")
        try await wait("MCP form") { model.mcpElicitation != nil }
        model.answerElicitation(.init(action: .accept, content: ["label": "accepted"]))
        try check(try await form.value == "accepted", "MCP form round trip")
        for approval in [MCPSamplingApproval.deny, .once, .session] {
            let request = invoke("sample")
            try await wait("MCP sampling approval") { model.pendingSampling != nil }
            try check(model.pendingSampling?.serverName == server.name && model.pendingSampling?.maxTokens == 8,
                      "Sampling approval details")
            model.resolveSamplingApproval(approval)
            let result = try await request.value
            switch approval {
            case .deny: try check(result.contains("declined"), "Denied request reached model")
            default: try check(result == "sample reply", "MCP sampling failed")
            }
        }
        // Delay the first response until a different task and model are selected.
        // The empty-response retry and both usage entries belong to the original request.
        let origin = try selected().id
        let target = model.choice
        let previous = model.usage.records.count
        func delayedSample(change: () -> Void) async throws -> String {
            let started = home.appendingPathComponent("sampling-started")
            let resume = home.appendingPathComponent("sampling-resume")
            let repeated = invoke("delayed")
            try await wait("delayed sample with session approval") {
                FileManager.default.fileExists(atPath: started.path)
            }
            change()
            try Data().write(to: resume)
            let result = try await repeated.value
            try FileManager.default.removeItem(at: started)
            try FileManager.default.removeItem(at: resume)
            return result
        }
        let response = try await delayedSample {
            model.newSession()
            model.choose(ModelChoice(provider: .local, id: "fixture-specialist"))
        }
        let billed = model.usage.records.dropFirst(previous)
        try check(response == "fixture: sample reply" && billed.count == 2 && billed.allSatisfy {
            $0.sessionID == origin && $0.model == target.id
        }, "MCP sampling followed a different conversation or model")
        model.choose(target)
        let endpoint = model.settings.localURL
        let stale = try await delayedSample { model.settings.localURL = endpoint + "/changed" }
        model.settings.localURL = endpoint
        try check(stale.contains(RunCheckpoint.PauseReason.destinationChanged.message) &&
                  model.usage.records.count == previous + 3, "Retried sampling after the endpoint changed")
        model.selected?.approvedTools = [tool.toolName, "write_file"]
        model.settings.removeMCPServer(server)
        await model.reloadMCP()
        try check(model.selected?.approvedTools == ["write_file"] && model.activeMCPApp == nil &&
                  model.mcpTools.isEmpty && model.mcpResources.isEmpty, "Disconnect retained MCP state")
        let report = model.auditDocument()
        let data = try AuditExport.data(report)
        try check(report["schema"] as? String == AuditExport.schema && report["workspace"] as? String == root.path &&
                  (report["sessions"] as? [[String: Any]])?.count == model.sessions.count && !data.isEmpty,
                  "Session audit metadata")
        print("PASS MCP app discovery, form, sampling approval, disconnect and audit")
    }
}
