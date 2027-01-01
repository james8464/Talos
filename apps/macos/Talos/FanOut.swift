import Foundation

struct FanOutTask: Identifiable, Sendable {
    let id = UUID()
    let label: String
    let task: String
    var specialist: Specialist? = nil
    var after: [Int] = []
}

enum FanOutStatus: String, Sendable {
    case succeeded
    case failed
    case cancelled
}

struct FanOutResult: Identifiable, Sendable {
    let id: UUID
    let label: String
    let task: String
    let status: FanOutStatus
    let summary: String
    let steps: [String]
    let usage: TokenUsage
    let duration: TimeInterval
    let error: String?
}

struct FanOutOutcome: Sendable {
    let results: [FanOutResult]
    let concurrency: Int
    let duration: TimeInterval

    var validationError: String? = nil

    var succeeded: Int {
        results.filter { $0.status == .succeeded }.count
    }

    var toolResult: ToolResult {
        !results.isEmpty && succeeded == results.count ? .ok(report) : .fail(report)
    }

    var report: String {
        if let validationError { return validationError }
        let header = "Fan-out: \(results.count) tasks · \(succeeded) succeeded · concurrency \(concurrency) · \(String(format: "%.1f", duration))s"
        // Reserve space for every child, including failures after verbose reports.
        let budget = (30_000 - header.count) / max(1, results.count)
        func clip(_ text: String, to limit: Int) -> String {
            guard limit > 0 else { return "" }
            return text.count <= limit ? text : String(text.prefix(limit - 1)) + "…"
        }
        var report = header
        for (index, result) in results.enumerated() {
            let timing = String(format: "%.1f", result.duration)
            let label = clip(result.label, to: min(160, budget / 4))
            let heading = "\n\n[\(index + 1)] \(label) — \(result.status.rawValue) · \(timing)s · \(result.steps.count) step\(result.steps.count == 1 ? "" : "s")\n"
            let body = result.error.map { "Error: " + $0 } ?? (result.summary.isEmpty ? "No report." : result.summary)
            let section = clip(heading + body, to: budget)
            report += section
            if !result.steps.isEmpty, budget - section.count > 12 {
                report += clip("\nTools: " + result.steps.joined(separator: "; "), to: budget - section.count)
            }
        }
        return report
    }
}

/// Runs several read-only child tasks with bounded concurrency.
///
/// Each task gets its own `SubagentEngine`, so message histories, tool traces,
/// and reports never cross between tasks. Only the provider closure is shared.
@MainActor
struct FanOutEngine {
    let tasks: [FanOutTask]
    let maxConcurrency: Int
    let maxSteps: Int
    let context: ToolContext
    let projectInstructions: String?
    var specialistComplete: (@MainActor (Specialist, [ChatMessage]) async throws -> (String, TokenUsage))? = nil
    let complete: @MainActor ([ChatMessage]) async throws -> (String, TokenUsage)

    func run() async -> FanOutOutcome {
        let started = Date()
        guard (1...32).contains(tasks.count) else {
            return FanOutOutcome(results: [], concurrency: 0, duration: 0,
                                 validationError: "fanout requires between 1 and 32 tasks per call.")
        }
        // One-based references must point backwards. This rules out cycles
        // before scheduling any provider request.
        for (i, task) in tasks.enumerated() {
            guard Set(task.after).count == task.after.count,
                  task.after.allSatisfy({ $0 > 0 && $0 <= i }) else {
                return FanOutOutcome(results: [], concurrency: 0, duration: 0,
                                     validationError: "Each dependency must be a distinct earlier task number.")
            }
        }
        let limit = min(max(1, maxConcurrency), tasks.count)
        let results = await withTaskGroup(of: (Int, FanOutResult).self) { group in
            var waiting = Set(tasks.indices)
            var finished = [Int: FanOutResult]()
            var active = 0
            while !waiting.isEmpty || active > 0 {
                for i in tasks.indices where waiting.contains(i) && active < limit {
                    let task = tasks[i]
                    let inputs = task.after.compactMap { finished[$0 - 1] }
                    guard Task.isCancelled || inputs.count == task.after.count else { continue }
                    waiting.remove(i)
                    if Task.isCancelled || inputs.contains(where: { $0.status != .succeeded }) {
                        finished[i] = FanOutResult(
                            id: task.id, label: task.label, task: task.task, status: .cancelled,
                            summary: "", steps: [], usage: TokenUsage(prompt: 0, completion: 0, estimated: false),
                            duration: 0, error: Task.isCancelled ? "Cancelled before starting." : "Prerequisite failed."
                        )
                        continue
                    }
                    // A dependency is an ordering constraint only. Never forward
                    // a report to a different specialist or provider implicitly.
                    group.addTask { (i, await self.runTask(task)) }
                    active += 1
                }
                if let (index, result) = await group.next() {
                    finished[index] = result
                    active -= 1
                }
            }
            return tasks.indices.compactMap { finished[$0] }
        }
        return FanOutOutcome(results: results, concurrency: limit, duration: Date().timeIntervalSince(started))
    }

    private func runTask(_ task: FanOutTask) async -> FanOutResult {
        let started = Date()
        do {
            let outcome = try await SubagentEngine(
                label: task.label,
                task: task.task,
                maxSteps: maxSteps,
                context: context,
                projectInstructions: projectInstructions,
                specialist: task.specialist
            ) { messages in
                guard let specialist = task.specialist else { return try await complete(messages) }
                guard let specialistComplete else {
                    throw ToolError.message("Missing completion provider for agent \(specialist.name).")
                }
                return try await specialistComplete(specialist, messages)
            }.run()
            return FanOutResult(
                id: task.id,
                label: task.label,
                task: task.task,
                status: outcome.hitStepLimit ? .failed : .succeeded,
                summary: outcome.summary,
                steps: outcome.steps,
                usage: outcome.usage,
                duration: Date().timeIntervalSince(started),
                error: outcome.hitStepLimit ? outcome.summary : nil
            )
        } catch {
            let cancelled = Task.isCancelled || error is CancellationError
            return FanOutResult(
                id: task.id,
                label: task.label,
                task: task.task,
                status: cancelled ? .cancelled : .failed,
                summary: "",
                steps: [],
                usage: TokenUsage(prompt: 0, completion: 0, estimated: false),
                duration: Date().timeIntervalSince(started),
                error: cancelled ? "Cancelled." : error.localizedDescription
            )
        }
    }
}
