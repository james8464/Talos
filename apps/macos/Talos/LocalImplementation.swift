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
    let complete: @MainActor ([ChatMessage]) async throws -> (String, TokenUsage)

    func run() async throws -> [LocalImplementationResult] {
        guard let base = await GitService.headRevision(in: root) else {
            throw GitError.message("Parallel implementation requires an existing Git commit.")
        }
        var ready: [(Int, GitWorktree)] = []
        var results: [(Int, LocalImplementationResult)] = []
        for (index, task) in tasks.enumerated() {
            if Task.isCancelled { break }
            let name = UUID().uuidString
            switch await GitService.createWorktree(in: root, name: name, branchPrefix: "talos/", baseRevision: base) {
            case .success(let worktree):
                onPrepared(worktree)
                ready.append((index, worktree))
            case .failure(let error):
                results.append((index, LocalImplementationResult(task: task, worktree: nil, summary: error.localizedDescription)))
            }
        }

        await withTaskGroup(of: (Int, LocalImplementationResult).self) { group in
            for (index, worktree) in ready {
                group.addTask { (index, await self.runTask(self.tasks[index], in: worktree)) }
            }
            for await result in group { results.append(result) }
        }
        return results.sorted { $0.0 < $1.0 }.map { $0.1 }
    }

    private func runTask(_ task: String, in worktree: GitWorktree) async -> LocalImplementationResult {
        let context = ToolContext(workspace: worktree.path, sandbox: .workspaceWrite, network: false,
                                  enabledShell: false, enabledFileEdits: true, enabledComputerUse: false,
                                  enabledWeb: false, enabledBrowser: false, enabledPlan: false,
                                  skills: [], mcpTools: [], workspaceOnly: true, enabledLSP: false)
        do {
            let outcome = try await SubagentEngine(
                label: String(task.prefix(55)), task: task, maxSteps: 16, context: context,
                projectInstructions: instructions(URL(fileURLWithPath: worktree.path)),
                instructions: """
                Implement this task in your isolated worktree using the available file tools.
                Keep the changes ready for review. Summarize the edits and any verification the parent still needs to run.
                """,
                maxDepth: 0,
                complete: complete
            ).run()
            return LocalImplementationResult(task: task, worktree: worktree, summary: outcome.report,
                                             succeeded: !outcome.hitStepLimit)
        } catch {
            return LocalImplementationResult(task: task, worktree: worktree, summary: error.localizedDescription)
        }
    }
}
