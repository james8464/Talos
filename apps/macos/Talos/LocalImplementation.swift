import Foundation

struct LocalImplementationResult: Sendable {
    let task: String
    let worktree: GitWorktree?
    let summary: String
    var succeeded = false
}

@MainActor
struct LocalImplementationEngine {
    let root: URL
    let tasks: [String]
    let instructions: @MainActor (URL) -> String?
    let onPrepared: @MainActor (GitWorktree) -> Void
    var enabledSemanticIndex = false
    var isCurrent: @MainActor () -> Bool = { true }
    let complete: @MainActor ([ChatMessage]) async throws -> (String, TokenUsage)

    func run() async throws -> [LocalImplementationResult] {
        try Task.checkCancellation()
        guard isCurrent() else { throw ToolError.message(RunCheckpoint.PauseReason.destinationChanged.message) }
        guard let base = await GitService.headRevision(in: root) else {
            throw GitError.message("Parallel implementation requires an existing Git commit.")
        }
        var ready: [(Int, GitWorktree, Data)] = []
        var results: [(Int, LocalImplementationResult)] = []
        for (index, task) in tasks.enumerated() {
            try Task.checkCancellation()
            guard isCurrent() else { throw ToolError.message(RunCheckpoint.PauseReason.destinationChanged.message) }
            let name = UUID().uuidString
            switch await GitService.createWorktree(in: root, name: name, branchPrefix: "talos/", baseRevision: base) {
            case .success(let worktree):
                let folder = URL(fileURLWithPath: worktree.path, isDirectory: true)
                let identity = RunCheckpoint.destination(workspace: folder, endpoint: worktree.branch)
                onPrepared(worktree)
                guard let identity else {
                    results.append((index, LocalImplementationResult(task: task, worktree: worktree,
                        summary: RunCheckpoint.PauseReason.destinationChanged.message)))
                    continue
                }
                ready.append((index, worktree, identity))
            case .failure(let error):
                results.append((index, LocalImplementationResult(task: task, worktree: nil, summary: error.localizedDescription)))
            }
        }

        await withTaskGroup(of: (Int, LocalImplementationResult).self) { group in
            for (index, worktree, identity) in ready {
                group.addTask { (index, await self.runTask(self.tasks[index], in: worktree, identity: identity)) }
            }
            for await result in group { results.append(result) }
        }
        return results.sorted { $0.0 < $1.0 }.map { $0.1 }
    }

    private func runTask(_ task: String, in worktree: GitWorktree, identity: Data) async -> LocalImplementationResult {
        let folder = URL(fileURLWithPath: worktree.path, isDirectory: true)
        let valid: @MainActor () -> Bool = {
            self.isCurrent() && RunCheckpoint.destination(workspace: folder, endpoint: worktree.branch) == identity
        }
        let context = ToolContext(workspace: worktree.path, sandbox: .workspaceWrite, network: false,
                                  enabledShell: false, enabledFileEdits: true, enabledComputerUse: false,
                                  enabledWeb: false, enabledBrowser: false, enabledPlan: false,
                                  skills: [], mcpTools: [], workspaceOnly: true, enabledLSP: false,
                                  enabledSemanticIndex: enabledSemanticIndex)
        do {
            try Task.checkCancellation()
            guard valid() else { throw ToolError.message(RunCheckpoint.PauseReason.destinationChanged.message) }
            let outcome = try await SubagentEngine(
                label: String(task.prefix(55)), task: task, maxSteps: 16, context: context,
                projectInstructions: instructions(folder),
                instructions: """
                Implement this task in your isolated worktree using the available file tools.
                Keep the changes ready for review. Summarize the edits and any verification the parent still needs to run.
                """,
                maxDepth: 0,
                isCurrent: valid,
                complete: complete
            ).run()
            guard outcome.completedEdit, !outcome.hitStepLimit else {
                return LocalImplementationResult(task: task, worktree: worktree,
                    summary: "Implementation incomplete. No confirmed edit or the last action failed.\n\n" + outcome.report)
            }
            let status = await GitService.status(in: folder)
            try Task.checkCancellation()
            guard valid() else { throw ToolError.message(RunCheckpoint.PauseReason.destinationChanged.message) }
            guard status.isRepository, status.branch == worktree.branch, status.hasChanges else {
                return LocalImplementationResult(task: task, worktree: worktree,
                    summary: "Implementation incomplete. Git did not confirm changes on the prepared branch.\n\n" + outcome.report)
            }
            return LocalImplementationResult(task: task, worktree: worktree, summary: outcome.report, succeeded: true)
        } catch {
            return LocalImplementationResult(task: task, worktree: worktree, summary: error.localizedDescription)
        }
    }
}
