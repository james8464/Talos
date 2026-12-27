import Foundation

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
