import Foundation
import CryptoKit
import TalosToolParser

/// A recovery marker, never an instruction to replay a side effect.
struct RunCheckpoint: Codable, Equatable {
    enum PauseReason: String, Codable {
        case planRestriction, questionSkipped, hookBlocked, correctionChanged
        case unchangedReads, destinationChanged, goalUnverified, goalRoundLimit, toolStepLimit, repeatedFailure, approvalDenied, unverifiedAction, missingFileAction

        var message: String {
            switch self {
            case .correctionChanged: return String(localized: "Correction changed during a hook. Check the queue before continuing.")
            case .planRestriction: return String(localized: "Plan mode blocked an action. Switch to Agent to make changes.")
            case .questionSkipped: return String(localized: "Question skipped. Send more details when you’re ready.")
            case .hookBlocked: return String(localized: "A hook stopped the run after the last action.")
            case .unchangedReads: return String(localized: "The same checks returned unchanged results three times. Review the plan before continuing.")
            case .destinationChanged: return String(localized: "The project folder or provider address changed. Review the destination before continuing.")
            case .missingFileAction: return String(localized: "The local model didn’t run a file tool. Try another model and continue.")
            case .unverifiedAction: return String(localized: "The model reported an action without a matching tool result.")
            case .repeatedFailure: return String(localized: "The same action failed three times. Review the error before continuing.")
            case .approvalDenied: return String(localized: "Approval declined. No further actions were run.")
            case .goalUnverified: return String(localized: "Goal completion was not confirmed.")
            case .goalRoundLimit: return String(localized: "The goal reached its round limit.")
            case .toolStepLimit: return String(localized: "The run reached its tool step limit.")
            }
        }
    }

    enum Status: String, Codable {
        case running, waitingForApproval, waitingForInput, executingTool, interrupted, paused, completed, failed, cancelled
        var title: String {
            switch self {
            case .running: return String(localized: "Running")
            case .waitingForInput: return String(localized: "Waiting for your answer")
            case .waitingForApproval: return String(localized: "Waiting for approval")
            case .executingTool: return String(localized: "Using a tool")
            case .interrupted: return String(localized: "Interrupted")
            case .paused: return String(localized: "Paused")
            case .completed: return String(localized: "Completed")
            case .failed: return String(localized: "Failed")
            case .cancelled: return String(localized: "Stopped")
            }
        }
        var canContinue: Bool { self == .interrupted || self == .paused || self == .failed || self == .cancelled }
        var isActive: Bool { self == .running || self == .waitingForInput || self == .waitingForApproval || self == .executingTool }
    }
    var id = UUID()
    var status: Status = .running
    var startedAt = Date()
    var updatedAt = Date()
    var completedSteps = 0
    var pendingTool: String?
    var detail: String?
    var pauseReason: PauseReason?
    var goalProvider: String?
    var goalModel: String?
    // Point to the original transcript entry without storing a second copy.
    var goalRequestID: UUID?
    var goalRounds: Int?
    var goalLimit: Int?
    // Keep the original Codable key for goal checkpoints saved before ordinary runs were pinned.
    var goalDestination: Data?
    var resumeAfterRelaunch: Bool?
    var lastToolStatus: ToolStatus?
    var evidence: RunEvidence?
    var requestedVerification: Bool?

    enum GoalDecision: Equatable {
        case accept(String)
        case requestCheck(String)
        case pause
    }

    func evaluateGoal(_ reply: String) -> GoalDecision {
        guard let report = GoalRunReply.verifiedReport(in: reply) else { return .pause }
        if let gap = verificationGap {
            return requestedVerification == true ? .pause : .requestCheck(gap)
        }
        return .accept(report)
    }

    mutating func record(_ call: ToolCall, status: ToolStatus, workspace: URL? = nil, allowImages: Bool = true) {
        if status != .succeeded || !RunEvidence.bookkeeping.contains(call.name) {
            lastToolStatus = status
        }
        if call.name == "verification" { requestedVerification = true }
        if evidence == nil { evidence = RunEvidence() }
        evidence?.record(call, status: status, workspace: workspace, allowImages: allowImages)
    }

    mutating func recordStep() {
        if completedSteps < .max { completedSteps += 1 }
    }

    mutating func beginCorrection() {
        lastToolStatus = nil
        requestedVerification = nil
        evidence?.requireNewObservation()
    }

    var verificationGap: String? {
        if let guidance = (evidence ?? RunEvidence()).guidance { return guidance }
        return lastToolStatus == .succeeded ? nil : "Check the failed action and verify the outcome before claiming completion."
    }

    func permitsReply(for runID: UUID) -> Bool {
        id == runID && status.isActive
    }

    static let roundLimits = [64, 256, 1024, 4096]
    static func validatedLimit(_ value: Int?) -> Int {
        guard let value, roundLimits.contains(value) else { return 256 }
        return value
    }

    var roundLimit: Int { Self.validatedLimit(goalLimit) }

    var remainingRounds: Int {
        let used = goalRounds ?? 0
        guard used >= 0, used < roundLimit else { return 0 }
        return roundLimit - used
    }

    // A folder can be replaced at the same path, or a provider redirected
    // without changing its model name. Persist only a digest of the destination.
    static func destination(workspace: URL?, endpoint: String) -> Data? {
        guard !endpoint.isEmpty else { return nil }
        guard let workspace else {
            return Data(SHA256.hash(data: Data("chat\0\(endpoint)".utf8)))
        }
        guard WorkspacePath.isAvailable(workspace) else { return nil }
        let folder = WorkspacePath.canonical(workspace)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: folder.path),
              let volume = attributes[.systemNumber] as? NSNumber,
              let inode = attributes[.systemFileNumber] as? NSNumber else { return nil }
        let identity = [folder.path, volume.stringValue, inode.stringValue, endpoint].joined(separator: "\u{0}")
        return Data(SHA256.hash(data: Data(identity.utf8)))
    }

    func matchesDestination(workspace: URL, endpoint: String) -> Bool {
        guard let goalDestination else { return false }
        return goalDestination == Self.destination(workspace: workspace, endpoint: endpoint)
    }

    func canResumeGoal(provider: String, model: String, workspace: URL, endpoint: String) -> Bool {
        status == .interrupted && resumeAfterRelaunch == true && pendingTool == nil
            && goalProvider == provider && goalModel == model && remainingRounds > 0
            && matchesDestination(workspace: workspace, endpoint: endpoint)
    }


    mutating func transition(to status: Status, tool: String? = nil, detail: String? = nil,
                             pauseReason: PauseReason? = nil) {
        self.status = status
        pendingTool = tool
        self.detail = detail
        self.pauseReason = pauseReason
        updatedAt = Date()
    }

    var recoveryDetail: String? {
        if let pauseReason { return pauseReason.message }
        switch detail {
        case "Goal run round limit reached": return PauseReason.goalRoundLimit.message
        case "Tool step limit reached": return PauseReason.toolStepLimit.message
        default: return detail
        }
    }
}

/// Bounded run state. No model text, file contents, commands or screenshots.
struct RunEvidence: Codable, Equatable {
    enum Check: String, Codable, Hashable {
        case workspace, command, desktop, browser, browserCDP
    }

    static let bookkeeping: Set<String> = ["ask_user", "discover_tools", "tool_batch", "verification", "update_plan", "remember", "update_goal"]
    private(set) var pending = Set<Check>()
    private var changedFiles = Set<Data>()
    private var needsWorkspaceTest = false
    private var unseenImage: Bool?
    private(set) var successes = 0
    private(set) var failures = 0
    private(set) var observations = 0

    // Earlier changes still need verification after a change of direction,
    // but old observations cannot establish that the new request succeeded.
    mutating func requireNewObservation() {
        observations = 0
    }

    mutating func record(_ call: ToolCall, status: ToolStatus, workspace: URL? = nil, allowImages: Bool = true) {
        guard !Self.bookkeeping.contains(call.name) else { return }
        let action = call.string("action")?.lowercased()
        // Only a completed terminal run reports the command's exit status.
        // Reading the buffer or closing the PTY says nothing about success.
        let isCommand = call.name == "shell" || (call.name == "terminal" && (action ?? "run") == "run")
        guard status == .succeeded else {
            if isCommand { pending.insert(.command) }
            if failures < .max { failures += 1 }
            return
        }
        if successes < .max { successes += 1 }
        // A saved attachment can be shown to the user even when it is omitted
        // from the model request. The native browser also returns OCR text.
        if !allowImages && (call.name == "view_image" ||
            (action == "screenshot" && (call.name == "computer" || call.name == "browser_cdp"))) {
            unseenImage = true
            return
        }
        if isCommand {
            pending.remove(.command)
            pending.remove(.workspace)
            changedFiles.removeAll()
            needsWorkspaceTest = false
            observe()
            return
        }
        func fileID() -> Data? {
            guard let path = call.string("path"), !path.isEmpty else { return nil }
            guard let workspace else { return nil }
            let normalized = ToolRunner.resolve(path, in: workspace).path
            return Data(SHA256.hash(data: Data(normalized.utf8)))
        }
        switch call.name {
        case "write_file", "create_document":
            pending.insert(.workspace)
            if let id = fileID(), changedFiles.count < 128 {
                changedFiles.insert(id)
            } else {
                needsWorkspaceTest = true
            }
        case "apply_patch", "implement_parallel":
            pending.insert(.workspace)
            needsWorkspaceTest = true
        case "lsp":
            if ToolRunner.requiresApproval(call) {
                pending.insert(.workspace)
                needsWorkspaceTest = true
            }
        case "read_file", "view_image":
            if let id = fileID() { changedFiles.remove(id) }
            if changedFiles.isEmpty && !needsWorkspaceTest { pending.remove(.workspace) }
            observe()
        case "computer":
            if action == "screenshot" {
                pending.remove(.desktop)
                observe()
            } else if ToolRunner.requiresApproval(call) {
                pending.insert(.desktop)
            } else if action == "frontmost_app" || action == "list_windows" {
                observe()
            }
        case "browser", "browser_cdp":
            let check: Check = call.name == "browser" ? .browser : .browserCDP
            if action == "read" || action == "screenshot" {
                pending.remove(check)
                observe()
            } else if ToolRunner.requiresApproval(call) {
                pending.insert(check)
            }
        case "list_files", "search_files", "search_codebase", "web_search", "web_fetch", "read_skill":
            observe()
        default: break
        }
    }

    private mutating func observe() {
        unseenImage = nil
        if observations < .max { observations += 1 }
    }

    var guidance: String? {
        if unseenImage == true {
            return "The model did not receive the image. Verify with a text-based check or ask for a model with vision."
        }
        var next: [String] = []
        if pending.contains(.command) { next.append("Resolve the failed command and run a successful verification command.") }
        if pending.contains(.workspace) {
            next.append(needsWorkspaceTest ? "Run a relevant workspace check with shell." : "Read back each changed file or run relevant tests with shell.")
        }
        if pending.contains(.desktop) { next.append("Check the changed UI with a targeted computer screenshot.") }
        if pending.contains(.browser) { next.append("Check the page with browser read or screenshot.") }
        if pending.contains(.browserCDP) { next.append("Check the page with browser_cdp read or screenshot.") }
        if next.isEmpty && observations <= 0 { next.append("Use a relevant inspection or test tool to check the outcome.") }
        return next.isEmpty ? nil : next.joined(separator: " ")
    }
}

enum GoalRunReply {
    // Limit recovery to explicit file requests followed by a refusal or a promise to run a missing tool.
    static func missingFileAction(request: String, reply: String) -> Bool {
        let task = request.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let directRequest = ["read ", "open ", "inspect ", "please read "].contains(where: task.hasPrefix)
        let fileReference = task.contains("file") || task.contains("workspace") ||
            task.contains(/\b[\w-]+\.[a-z0-9]+\b/)
        guard task.contains("read_file") || (directRequest && fileReference) else { return false }
        let answer = reply.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .replacingOccurrences(of: "’", with: "'")
        if answer.contains("wait for the tool result") || answer.contains("waiting for the tool result") ||
            answer.hasPrefix("i am ready to read ") || answer.hasPrefix("i will now read ") {
            return true
        }
        return ["i cannot access", "i can't access", "i don't have access", "i do not have access",
                "i cannot read", "i can't read"].contains(where: answer.hasPrefix)
            && ["files", "file system", "filesystem", "workspace", "tools", "local file"].contains(where: answer.prefix(160).contains)
    }

    /// A successful read cannot substantiate a claimed write or test run.
    /// Only inspect this turn's tool receipts, ignoring fenced examples.
    static func unsupportedResult(_ response: String, lastToolStatus: ToolStatus?,
                                  history: [ChatMessage] = []) -> Bool {
        var fence: Substring?
        var latest: [String: ToolStatus]?
        for line in response.split(whereSeparator: \.isNewline) {
            let text = line.drop(while: { $0.isWhitespace })
            if let marker = fence {
                if text.hasPrefix(marker) { fence = nil }
                continue
            }
            if text.hasPrefix("```") || text.hasPrefix("~~~") {
                fence = text.prefix(3)
                continue
            }
            let prefix = text.prefix(16).lowercased()
            if prefix.hasPrefix("tool result:") {
                if lastToolStatus != .succeeded { return true }
                continue
            }
            guard prefix.hasPrefix("tool result (") else { continue }
            guard lastToolStatus == .succeeded, let close = text.firstIndex(of: ")") else { return true }
            let name = text[..<close].dropFirst("tool result (".count)
                .trimmingCharacters(in: .whitespaces)
            if latest == nil {
                var results: [String: ToolStatus] = [:]
                for message in history.reversed() {
                    if message.role == .user { break }
                    guard message.role == .tool, let tool = message.toolName, results[tool] == nil else { continue }
                    results[tool] = message.toolStatus ?? .failed
                }
                latest = results
            }
            if latest?[name] != .succeeded { return true }
        }
        return false
    }

    static let completionMarker = "[GOAL VERIFIED]"

    static func verifiedReport(in response: String, lastToolStatus: ToolStatus? = nil) -> String? {
        guard lastToolStatus == nil || lastToolStatus == .succeeded else { return nil }
        let text = response.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let lineBreak = text.lastIndex(of: "\n"),
              text[text.index(after: lineBreak)...] == completionMarker else { return nil }
        let report = text[..<lineBreak].trimmingCharacters(in: .whitespacesAndNewlines)
        return report.isEmpty ? nil : report
    }
}

extension Session {
    /// Idempotent on every launch. A tool may have completed externally before
    /// the process died; continuation must inspect the result, never replay it.
    @discardableResult
    mutating func recoverInterruptedRun() -> Bool {
        guard var checkpoint = runCheckpoint, checkpoint.status.isActive else { return false }
        let uncertainTool = checkpoint.status == .executingTool ? checkpoint.pendingTool : nil
        if uncertainTool == "write_file" || uncertainTool == "apply_patch" {
            discardEditCheckpoints()
            checkpoint.evidence = nil
        }
        if uncertainTool != nil { checkpoint.lastToolStatus = .failed }
        checkpoint.resumeAfterRelaunch = checkpoint.goalModel != nil && checkpoint.status == .running
            && checkpoint.pendingTool == nil && checkpoint.remainingRounds > 0
            && !queue.contains { $0.steeringRunID == checkpoint.id }
        checkpoint.transition(to: .interrupted, tool: uncertainTool)
        runCheckpoint = checkpoint
        for index in messages.indices where messages[index].isStreaming {
            messages[index].isStreaming = false
            if checkpoint.resumeAfterRelaunch == true {
                messages[index].text += "\n\n[Response interrupted before completion.]"
            }
        }
        if let uncertainTool {
            messages.append(ChatMessage(role: .tool,
                text: "Talos stopped while executing \(uncertainTool). Its outcome is unknown. Inspect current files and external state before deciding what remains. Do not assume failure or replay the action automatically.",
                toolName: uncertainTool, toolStatus: .failed))
        }
        approvedTools = []
        return true
    }
}

struct ProviderHTTPFailure: LocalizedError {
    let status: Int
    let detail: String
    let retryAfter: String?

    init(_ response: HTTPURLResponse, detail: String) {
        status = response.statusCode
        self.detail = detail
        retryAfter = response.value(forHTTPHeaderField: "Retry-After")
    }

    var errorDescription: String? { detail }
}

enum ProviderRetry {
    static func delay(for error: Error, attempt: Int, now: Date = Date()) -> TimeInterval? {
        let backoff: TimeInterval = attempt == 0 ? 1 : 3
        if let http = error as? ProviderHTTPFailure {
            guard [429, 502, 503, 504, 529].contains(http.status) else { return nil }
            guard let retryAfter = http.retryAfter else { return backoff }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss z"
            guard let wait = Double(retryAfter) ?? formatter.date(from: retryAfter)?.timeIntervalSince(now),
                  wait.isFinite, wait <= 30 else { return nil }
            return max(backoff, wait)
        }
        guard let urlError = error as? URLError else { return nil }
        switch urlError.code {
        case .timedOut, .cannotConnectToHost, .networkConnectionLost, .notConnectedToInternet:
            return backoff
        default:
            return nil
        }
    }
}
