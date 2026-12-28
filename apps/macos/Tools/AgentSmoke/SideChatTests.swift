@testable import Talos
import Foundation

@MainActor
func checkSideChat(_ model: AppModel) async throws {
    typealias Failure = AgentSmoke.Failure
    func wait(_ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !ready() {
            guard ContinuousClock.now < deadline else { throw Failure("Side chat timed out") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
    guard let original = model.selected else { throw Failure("Missing original chat") }
    let before = model.sessions
    let endpoint = model.settings.localURL
    defer {
        model.closeSideChat()
        model.error = nil
        model.settings.localURL = endpoint
        model.sessions = before
        model.selectedID = original.id
        model.saveSessions()
    }
    let main = Session(title: "Concurrent", projectPath: original.projectPath)
    model.sessions.insert(main, at: 0)
    model.selectedID = main.id
    guard model.submit("/pin"), model.selected?.isPinned == true,
          model.submit("/pin"), model.selected?.isPinned == false,
          await model.submitWithHooks("main waiting", sessionID: main.id),
          !model.submit("/side", attachments: ["never-sent"]),
          model.sideChat == nil else { throw Failure("Pin, main or attachment precondition failed") }
    model.error = nil
    try await wait { model.selected?.messages.contains(where: { $0.text == "main waiting" }) == true }
    guard model.submit("/side side fixture one"), let side = model.sideChat, !side.includeContext else {
        throw Failure("Could not start an isolated side chat")
    }
    try await wait { !side.streaming }
    guard side.messages.last?.text == "short explanation", model.isStreaming, model.selected?.queue.isEmpty == true else {
        throw Failure("Side chat blocked or interrupted the main task")
    }
    side.draft = "side fixture two"
    guard side.send(using: model), !side.send(using: model) else { throw Failure("Double send accepted") }
    try await wait { !side.streaming && !model.hasActiveRuns }
    guard side.messages.last?.text.contains("write_file") == true, model.pendingApproval == nil,
          model.selected?.messages.last?.text == "finished main",
          !FileManager.default.fileExists(atPath: model.projectURL.appendingPathComponent("side.txt").path) else {
        throw Failure("A side reply was executed or the main reply was lost")
    }
    model.closeSideChat()
    let saved = model.sessions
    guard model.openSideChat(), let second = model.sideChat, second.messages.isEmpty else {
        throw Failure("Closed chat leaked")
    }
    second.includeContext = true
    second.draft = "side fixture context"
    guard second.send(using: model) else { throw Failure("Could not use context") }
    try await wait { !second.streaming }
    guard second.messages.last?.text == "saw main" else { throw Failure("Incorrect context snapshot") }
    second.draft = "cancel me"
    guard second.send(using: model) else { throw Failure("Could not start cancellation test") }
    second.stop()
    guard second.messages.count == 2, second.draft == "cancel me" else { throw Failure("Cancelled text lost") }
    model.settings.localURL = "http://127.0.0.1:1"
    guard second.send(using: model) else { throw Failure("Destination test failed") }
    try await wait { !second.streaming }
    guard second.error == RunCheckpoint.PauseReason.destinationChanged.message, second.draft == "cancel me",
          model.sessions == saved else { throw Failure("Changed destination or chat history") }
    model.selectedID = original.id
    try await wait { model.sideChat == nil }
    print("PASS pin and temporary side chats during main runs, context opt-in, tool isolation, cancellation and endpoint changes")
}

@MainActor
func checkGoalControls(_ model: AppModel) async throws {
    typealias Failure = AgentSmoke.Failure
    guard let original = model.selected else { throw Failure("No original session") }
    let before = model.sessions
    defer {
        model.stop()
        model.sessions = before
        model.selectedID = original.id
        model.saveSessions()
    }
    let session = Session(title: "Goal controls", projectPath: original.projectPath)
    model.sessions.insert(session, at: 0)
    model.selectedID = session.id
    var previous: UUID?
    for objective in ["initial objective", "revised objective"] {
        guard await model.submitWithHooks(objective, sessionID: session.id, goalMode: true) else {
            throw Failure("Could not start objective")
        }
        let deadline = ContinuousClock.now + .seconds(10)
        while model.pendingQuestion == nil {
            guard ContinuousClock.now < deadline else { throw Failure("No goal question") }
            try await Task.sleep(for: .milliseconds(20))
        }
        guard let checkpoint = model.selected?.runCheckpoint, checkpoint.id != previous,
              let prompt = model.selected?.messages.first(where: { $0.id == checkpoint.goalRequestID }),
              prompt.text == objective, !model.clearGoal(checkpoint.id) else { throw Failure("Incorrect goal identity") }
        model.pauseGoal(previous ?? UUID())
        guard model.isStreaming else { throw Failure("Stale pause cancelled a goal") }
        model.pauseGoal(checkpoint.id)
        guard !model.isStreaming, model.pendingQuestion == nil,
              model.selected?.runCheckpoint?.status == .paused else { throw Failure("Could not pause goal") }
        previous = checkpoint.id
    }
    let transcript = model.selected?.messages
    guard let previous, !model.clearGoal(UUID()), model.clearGoal(previous),
          model.selected?.runCheckpoint == nil, model.selected?.messages == transcript else { throw Failure("Unsafe goal clear") }
    print("PASS goal pause, revision, stale action rejection and clearing without deleting history")
}
