@testable import Talos
import Foundation

@MainActor
func checkChatAttention(_ model: AppModel) async throws {
    guard let original = model.selected, !model.hasActiveRuns else {
        throw AgentSmoke.Failure("Expected a fresh chat for the attention check")
    }
    let initial = model.sessions
    let search = model.search
    defer {
        model.search = search
        model.sessions = initial
        model.selectedID = original.id
        model.saveSessions()
    }
    var history = SessionPersistence()
    let chat = Session(title: "Background result", projectPath: original.projectPath)
    model.sessions.insert(chat, at: 0)
    model.selectedID = chat.id
    guard await model.submitWithHooks("counter sample", sessionID: chat.id) else {
        throw AgentSmoke.Failure("Could not start the background reply")
    }
    model.selectedID = original.id
    let deadline = ContinuousClock.now + .seconds(10)
    while model.hasActiveRuns {
        guard ContinuousClock.now < deadline else { throw AgentSmoke.Failure("Background reply timed out") }
        try await Task.sleep(for: .milliseconds(20))
    }
    guard let saved = try history.load()?.sessions.first(where: { $0.id == chat.id }),
          saved.messages.last?.text == "text only", saved.runCheckpoint?.status == .completed,
          saved.isUnread, model.nextAttentionID == chat.id else {
        throw AgentSmoke.Failure("A background reply did not persist its unread indicator")
    }
    model.search = "hidden by search"
    model.selectNextAttention()
    while model.selected?.isUnread == true {
        guard ContinuousClock.now < deadline else { throw AgentSmoke.Failure("Unread status did not clear on selection") }
        try await Task.sleep(for: .milliseconds(10))
    }
    guard model.search.isEmpty, model.selectedID == chat.id, !model.hasUnread,
          try history.load()?.sessions.first(where: { $0.id == chat.id })?.isUnread == false else {
        throw AgentSmoke.Failure("Opening an unread chat did not persist the read state")
    }
    model.setUnread(true, for: chat.id)
    model.setUnread(true, for: original.id)
    guard model.nextAttentionID == original.id, model.selected?.isUnread == true,
          model.selected?.updatedAt == saved.updatedAt else {
        throw AgentSmoke.Failure("Marking chats unread reordered chats or lost the next target")
    }
    model.clearUnread()
    guard !model.hasUnread, model.nextAttentionID == nil,
          try history.load()?.sessions.contains(where: \.isUnread) == false else {
        throw AgentSmoke.Failure("Clearing indicators did not persist")
    }
    model.setUnread(true, for: chat.id)
    model.archive(chat.id)
    guard !model.hasUnread, model.nextAttentionID == nil else {
        throw AgentSmoke.Failure("A stale unread marker survived archiving")
    }
    print("PASS background reply, attention navigation, persistent read status and archive")
}
