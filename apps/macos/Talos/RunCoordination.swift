import Foundation
import TalosToolParser

/// Only one run can present interactive requests at a time. Waiters are
/// identified by generation so stopping a chat cannot cancel its replacement.
@MainActor
final class InteractionGate {
    private(set) var owner: UUID?
    private var waiters: [(UUID, CheckedContinuation<Bool, Never>)] = []

    func acquire(_ id: UUID) async -> Bool {
        guard !Task.isCancelled else { return false }
        if owner == nil {
            owner = id
            return true
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { waiters.append((id, $0)) }
        } onCancel: {
            Task { @MainActor in self.cancelWaiter(id) }
        }
    }

    private func cancelWaiter(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.0 == id }) else { return }
        waiters.remove(at: index).1.resume(returning: false)
    }

    func release(_ id: UUID) {
        guard owner == id else { return }
        owner = nil
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            owner = next.0
            next.1.resume(returning: true)
        }
    }
}

struct ActiveChatRun {
    let id: UUID
    let workspace: URL?
    let skills: [Skill]
    let choice: ModelChoice
    let generation: GenerationSettings
    let advertisesLocalTools: Bool
    let budget: ConversationBudget
    var worktrees: [URL] = []
    let task: Task<Void, Never>

    static func overlaps(_ lhs: URL, _ rhs: URL) -> Bool {
        let left = WorkspacePath.canonical(lhs)
        let right = WorkspacePath.canonical(rhs)
        let a = left.pathComponents
        let b = right.pathComponents
        if a.starts(with: b) || b.starts(with: a) { return true }
        // On case-insensitive volumes two spellings can name the same directory.
        let shorter = a.count <= b.count ? left : right
        var ancestor = a.count <= b.count ? right : left
        for _ in 0..<abs(a.count - b.count) { ancestor.deleteLastPathComponent() }
        guard let first = try? shorter.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier,
              let second = try? ancestor.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
        else { return false }
        return first.isEqual(second)
    }
}

/// Apply the selected mode before hooks, approval sheets or special-case tools.
/// New tools stay unavailable to planning runs until reviewed for side effects.
enum ConversationMode: String {
    case agent, plan, chat

    var title: String {
        switch self {
        case .agent: return String(localized: "Agent")
        case .plan: return String(localized: "Plan")
        case .chat: return String(localized: "Chat only")
        }
    }

    func allows(_ call: ToolCall) -> Bool {
        switch self {
        case .chat: return false
        case .agent: return true
        case .plan:
            switch call.name {
            case "read_file", "list_files", "search_files", "view_image", "update_plan", "ask_user":
                return true
            case "search_codebase":
                return ["search", "status"].contains(call.string("action")?.lowercased() ?? "search")
            default: return false
            }
        }
    }
}

struct AgentQuestion: Identifiable {
    let id = UUID()
    let sessionID: UUID
    let model: String
    let question: String
    let options: [String]

    init?(_ call: ToolCall, sessionID: UUID, model: String) {
        guard let question = call.string("question")?.trimmingCharacters(in: .whitespacesAndNewlines),
              !question.isEmpty, question.count <= 1_000 else { return nil }
        self.sessionID = sessionID
        self.model = model
        self.question = question
        var options: [String] = []
        if call.arguments["options"] != nil {
            guard let raw = call.array("options"), raw.count <= 6 else { return nil }
            for item in raw {
                guard let option = item.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !option.isEmpty, option.count <= 160, !options.contains(option) else { return nil }
                options.append(option)
            }
        }
        self.options = options
    }
}
