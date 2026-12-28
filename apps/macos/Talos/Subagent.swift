import Foundation
import TalosToolParser

struct SubagentOutcome {
    let label: String
    let task: String
    let summary: String
    let steps: [String]
    let usage: TokenUsage
    let hitStepLimit: Bool
    var completedEdit = false

    var report: String {
        var lines = [
            "Subagent: \(label)",
            "Task: \(task)",
            "Steps: \(steps.count)",
        ]
        if !steps.isEmpty {
            lines.append("Tool calls:")
            lines.append(contentsOf: steps.map { "- \($0)" })
        }
        lines.append("")
        lines.append(hitStepLimit ? "The subagent hit its step limit. Partial report:" : "Report:")
        lines.append(summary.isEmpty ? "No report was produced." : summary)
        return lines.joined(separator: "\n")
    }
}

/// Runs a delegated task in an isolated conversation with its supplied tool permissions.
///
/// The engine owns the tool loop but not the provider: `complete` streams one
/// assistant reply for a message history, so the same engine works with every
/// provider and can be exercised with a scripted completion.
@MainActor
struct SubagentEngine {
    let label: String
    let task: String
    let maxSteps: Int
    let context: ToolContext
    let projectInstructions: String?
    var specialist: Specialist? = nil
    var instructions: String? = nil
    var depth: Int = 0
    var maxDepth: Int = 2
    var historyCharacterBudget = 32_000
    var nestedRunner: (@MainActor (ToolCall, Int) async -> ToolResult)? = nil
    var isCurrent: @MainActor () -> Bool = { true }
    let complete: @MainActor ([ChatMessage]) async throws -> (String, TokenUsage)

    private func checkRun() throws {
        try Task.checkCancellation()
        guard isCurrent() else { throw ToolError.message(RunCheckpoint.PauseReason.destinationChanged.message) }
    }

    func run() async throws -> SubagentOutcome {
        var context = specialist?.scoped(to: self.context) ?? self.context
        if !context.enabledFileEdits {
            context.enabledLSP = false
            context.enabledSemanticIndex = false
        }
        let initial: [ChatMessage] = [
            ChatMessage(role: .system, text: systemPrompt(context)),
            ChatMessage(role: .user, text: task),
        ]
        var history: [ChatMessage] = []
        var earlierResults: [String] = []
        var steps: [String] = []
        var usage = TokenUsage(prompt: 0, completion: 0, estimated: false)
        let runner = ToolRunner(context: context)
        let limit = max(1, maxSteps)

        var lastStatus: ToolStatus?
        var editSucceeded = false
        var failures = ToolFailureTracker()
        var reads = UnchangedReadTracker()
        for _ in 0..<limit {
            try checkRun()
            let (raw, used) = try await complete(initial + compactHistory(&history, earlierResults: &earlierResults))
            try checkRun()
            usage = TokenUsage(
                prompt: TokenUsage.addingCounts(usage.prompt, used.prompt),
                completion: TokenUsage.addingCounts(usage.completion, used.completion),
                estimated: usage.estimated || used.estimated,
                tokenizer: usage.tokenizer == true || used.tokenizer == true ? true : nil
            )

            let parsed = ToolParser.extractAll(from: raw)
            let feedback = parsed.batchFeedback(limit: 8)
            if parsed.calls.isEmpty, feedback == nil {
                guard !parsed.cleaned.isEmpty else {
                    throw ToolError.message("The provider ended the agent turn without a reply.")
                }
                if GoalRunReply.unsupportedResult(parsed.cleaned, lastToolStatus: lastStatus) {
                    throw ToolError.message(RunCheckpoint.PauseReason.unverifiedAction.message)
                }
                return SubagentOutcome(
                    label: label,
                    task: task,
                    summary: parsed.cleaned,
                    steps: steps,
                    usage: usage,
                    hitStepLimit: false,
                    completedEdit: editSucceeded && lastStatus == .succeeded
                )
            }

            let names = parsed.calls.map(\.name).joined(separator: ", ")
            let narration = names.isEmpty ? "The tool request was incomplete." : "Calling \(names)."
            history.append(ChatMessage(role: .assistant,
                                       text: clipped(parsed.cleaned.isEmpty ? narration : parsed.cleaned)))
            if let feedback {
                lastStatus = .failed
                history.append(ChatMessage(role: .tool, text: feedback, toolName: "tool_batch", toolStatus: .failed))
                if failures.record(ToolCall(name: "tool_batch", arguments: [:]), result: .fail(feedback)) {
                    throw ToolError.message(RunCheckpoint.PauseReason.repeatedFailure.message)
                }
                continue
            }
            for (offset, call) in parsed.calls.enumerated() {
                try checkRun()
                let result: ToolResult
                if let specialist, !specialist.permits(call, in: context) {
                    result = .denied("Agent \(specialist.name) cannot use \(call.name) with this scope.")
                } else if call.name == "subagent" {
                    if !context.allowNestedAgents || nestedRunner == nil {
                        result = .fail("Nested delegation is disabled for this task.")
                    } else if let nestedRunner, depth < maxDepth {
                        result = await nestedRunner(call, depth + 1)
                    } else {
                        result = .fail("Nested subagents are blocked at the depth limit (depth \(depth), limit \(maxDepth)).")
                    }
                } else {
                    result = await runner.run(call)
                }
                try checkRun()
                if ["write_file", "apply_patch", "create_document"].contains(call.name) {
                    editSucceeded = result.status == .succeeded
                }
                if reads.record(call, result: result) {
                    throw ToolError.message(RunCheckpoint.PauseReason.unchangedReads.message)
                }
                lastStatus = result.status
                if failures.record(call, result: result) {
                    throw ToolError.message(RunCheckpoint.PauseReason.repeatedFailure.message + " " + String(result.output.prefix(240)))
                }
                steps.append("\(call.name): \(result.status.rawValue) — \(result.output.prefix(120))")
                history.append(ChatMessage(
                    role: .tool,
                    text: "Tool result (\(call.name)):\n\(clipped(result.output))",
                    toolName: call.name,
                    toolStatus: result.status
                ))
                if result.status != .succeeded, let skipped = parsed.skippedAfterFailure(at: offset) {
                    history.append(ChatMessage(role: .tool, text: skipped, toolName: "tool_batch", toolStatus: .failed))
                    break
                }
            }
        }

        return SubagentOutcome(
            label: label,
            task: task,
            summary: "Stopped after \(limit) steps without a final answer. Narrow the task or raise max_steps.",
            steps: steps,
            usage: usage,
            hitStepLimit: true
        )
    }

    private func clipped(_ text: String) -> String {
        let limit = max(256, min(12_000, historyCharacterBudget / 3))
        guard text.count > limit else { return text }
        let first = limit / 3
        return String(text.prefix(first)) + "\n[Output shortened]\n" + String(text.suffix(limit - first))
    }

    private func compactHistory(_ history: inout [ChatMessage], earlierResults: inout [String]) -> [ChatMessage] {
        let budget = max(1_024, historyCharacterBudget)
        var size = history.reduce(0) { $0 + $1.text.count }
        var cutoff = history.startIndex
        while size > budget, cutoff < history.endIndex - 1 {
            let removed = history[cutoff]
            cutoff += 1
            size -= removed.text.count
            if removed.role == .tool {
                let firstLine = removed.text.split(separator: "\n", maxSplits: 2).dropFirst().first
                earlierResults.append("\(removed.toolName ?? "tool") [\(removed.toolStatus?.rawValue ?? "unknown")]: "
                                      + String((firstLine ?? Substring(removed.text)).prefix(160)))
            }
        }
        if cutoff > 0 { history.removeFirst(cutoff) }
        if earlierResults.count > 16 { earlierResults.removeFirst(earlierResults.count - 16) }
        guard !earlierResults.isEmpty else { return history }
        let ledger = String(earlierResults.joined(separator: "\n").suffix(budget / 4))
        return [ChatMessage(role: .assistant, text: "Earlier tool outcomes (abridged):\n" + ledger)] + history
    }

    private func systemPrompt(_ context: ToolContext) -> String {
        var prompt = specialist?.prompt(in: context) ?? ToolPrompt.system(context: context)
        if let instructions {
            prompt += "\n\n" + instructions
        } else if specialist == nil {
            prompt += "\n\n" + """
            You are a subagent. The parent agent delegated one focused task to you.
            You share the workspace but not the parent's conversation.
            You are read-only: inspect files, search, and use the web when it is enabled. You cannot edit files or run shell commands.
            Do not ask for approval. When you have enough evidence, answer with a concise report: findings, exact file paths, and anything the parent should verify.
            """
            if context.allowNestedAgents, nestedRunner != nil, depth < maxDepth {
                prompt += "\nYou may delegate focused research to one more subagent. It is also read-only."
            } else {
                prompt += "\nNested delegation is disabled. Complete this task directly."
            }
        }
        if let projectInstructions {
            prompt += "\n\n" + projectInstructions
        }
        return prompt
    }
}
