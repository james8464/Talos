import Foundation

extension ChatMessage {
    // Commands and summaries share the assistant role for display, but they
    // never represent a model reply to retry.
    var isRetryableReply: Bool {
        role == .assistant && !isStreaming && model != "Command" && model != "Context summary"
    }
}

extension Session {
    var latestRetryableReply: ChatMessage? {
        guard let user = messages.lastIndex(where: { $0.role == .user }) else { return nil }
        return messages[user...].last(where: \.isRetryableReply)
    }

    /// Only the most recent retained successful update can restore a plan.
    /// Never fall back past a legacy or oversized update without a snapshot.
    func planForPrefix(_ count: Int) -> [PlanStep] {
        guard messages.dropFirst(count).contains(where: \.isSuccessfulPlanUpdate) else { return plan }
        return messages.prefix(count).last(where: \.isSuccessfulPlanUpdate)?.planSnapshot ?? []
    }
}

struct MessageEditPlan {
    let prefix: [ChatMessage]
    let user: ChatMessage
    let parentID: UUID?
}

struct MessageRetryPlan {
    let prefix: [ChatMessage]
    let user: ChatMessage
    let assistant: ChatMessage
    let parentID: UUID?
}

enum ConversationBranching {
    static func edit(_ messages: [ChatMessage], messageID: UUID) -> MessageEditPlan? {
        guard let index = messages.firstIndex(where: { $0.id == messageID }),
              messages[index].role == .user else { return nil }
        let prefix = Array(messages[..<index])
        return MessageEditPlan(
            prefix: prefix,
            user: messages[index],
            parentID: prefix.last?.id
        )
    }

    static func retry(_ messages: [ChatMessage], messageID: UUID) -> MessageRetryPlan? {
        guard let index = messages.firstIndex(where: { $0.id == messageID }),
              messages[index].isRetryableReply else { return nil }
        guard let userIndex = messages[..<index].lastIndex(where: { $0.role == .user }) else {
            return nil
        }
        let prefix = Array(messages[..<userIndex])
        return MessageRetryPlan(
            prefix: prefix,
            user: messages[userIndex],
            assistant: messages[index],
            parentID: prefix.last?.id
        )
    }

    static func fork(_ messages: [ChatMessage], messageID: UUID) -> [ChatMessage]? {
        guard let index = messages.firstIndex(where: { $0.id == messageID }) else { return nil }
        return Array(messages[...index])
    }
}

extension ConversationBranching {
    /// Forks have distinct message identities and retain links inside the branch.
    static func copy(_ messages: [ChatMessage]) -> [ChatMessage] {
        var ids: [UUID: UUID] = [:]
        for message in messages { ids[message.id] = UUID() }
        return messages.map { message in
            var copy = message
            copy.id = ids[message.id] ?? UUID()
            copy.isStreaming = false
            copy.parentID = message.parentID.flatMap { ids[$0] }
            copy.revisionOf = message.revisionOf.map { ids[$0] ?? $0 }
            copy.retryOf = message.retryOf.map { ids[$0] ?? $0 }
            return copy
        }
    }
}
