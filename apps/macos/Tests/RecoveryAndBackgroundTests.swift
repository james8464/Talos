import XCTest
import TalosToolParser

final class RecoveryAndBackgroundTests: XCTestCase {
    func testSteeringRequiresFreshEvidenceAndPreservesUnverifiedWrites() {
        var checkpoint = RunCheckpoint()
        let read = ToolCall(name: "read_file", arguments: ["path": .string("first")])
        checkpoint.record(read, status: .succeeded)
        XCTAssertNil(checkpoint.verificationGap)
        checkpoint.beginCorrection()
        XCTAssertNotNil(checkpoint.verificationGap)
        checkpoint.record(ToolCall(name: "update_plan", arguments: [:]), status: .succeeded)
        XCTAssertNotNil(checkpoint.verificationGap)
        checkpoint.record(read, status: .succeeded)
        XCTAssertNil(checkpoint.verificationGap)
        checkpoint.record(ToolCall(name: "write_file", arguments: ["path": .string("other")]), status: .succeeded)
        checkpoint.beginCorrection()
        checkpoint.record(read, status: .succeeded)
        XCTAssertNotNil(checkpoint.verificationGap)
    }

    func testTextOnlyGoalsCannotVerifyUnseenScreenshots() throws {
        var checkpoint = RunCheckpoint()
        let screenshot = ToolCall(name: "computer", arguments: ["action": .string("screenshot")])
        checkpoint.record(ToolCall(name: "read_file", arguments: [:]), status: .succeeded)
        checkpoint.record(ToolCall(name: "view_image", arguments: [:]), status: .succeeded, allowImages: false)
        XCTAssertNotNil(checkpoint.verificationGap)
        checkpoint.record(ToolCall(name: "computer", arguments: ["action": .string("click")]), status: .succeeded)
        checkpoint.record(screenshot, status: .succeeded, allowImages: false)
        checkpoint = try JSONDecoder().decode(RunCheckpoint.self, from: JSONEncoder().encode(checkpoint))
        XCTAssertEqual(checkpoint.evidence?.pending, [.desktop])
        XCTAssertEqual(checkpoint.evidence?.observations, 1)
        XCTAssertNotNil(checkpoint.verificationGap)
        checkpoint.record(screenshot, status: .succeeded, allowImages: true)
        XCTAssertNil(checkpoint.verificationGap)
        checkpoint.record(ToolCall(name: "browser_cdp", arguments: ["action": .string("screenshot")]),
                          status: .succeeded, allowImages: false)
        XCTAssertNotNil(checkpoint.verificationGap)
        checkpoint.record(ToolCall(name: "browser_cdp", arguments: ["action": .string("read")]),
                          status: .succeeded, allowImages: false)
        XCTAssertNil(checkpoint.verificationGap)
    }

    func testTerminalExitStatusSurvivesReloadAndBufferReads() throws {
        var checkpoint = RunCheckpoint()
        let claim = "Tests passed.\n[GOAL VERIFIED]"
        checkpoint.record(ToolCall(name: "read_file", arguments: [:]), status: .succeeded)
        checkpoint.record(ToolCall(name: "terminal", arguments: ["command": .string("swift test")]), status: .failed)
        checkpoint = try JSONDecoder().decode(RunCheckpoint.self, from: JSONEncoder().encode(checkpoint))
        for action in ["read", "send", "interrupt", "close"] {
            checkpoint.record(ToolCall(name: "terminal", arguments: ["action": .string(action)]), status: .succeeded)
            XCTAssertEqual(checkpoint.evidence?.pending, [.command])
            XCTAssertNotEqual(checkpoint.evaluateGoal(claim), .accept("Tests passed."))
        }
        checkpoint.record(ToolCall(name: "apply_patch", arguments: [:]), status: .succeeded)
        XCTAssertEqual(checkpoint.evidence?.pending, [.workspace, .command])
        checkpoint.record(ToolCall(name: "terminal", arguments: ["action": .string("run"),
                                                                 "command": .string("swift test")]), status: .succeeded)
        XCTAssertEqual(checkpoint.evaluateGoal(claim), .accept("Tests passed."))
    }

    func testNamedToolClaimsNeedMatchingSuccessInCurrentTurn() {
        let read = ChatMessage(role: .tool, text: "source", toolName: "read_file", toolStatus: .succeeded)
        let write = ChatMessage(role: .tool, text: "saved", toolName: "write_file", toolStatus: .succeeded)
        let failed = ChatMessage(role: .tool, text: "failed", toolName: "write_file", toolStatus: .failed)
        let request = ChatMessage(role: .user, text: "Please save the file")
        let claim = "Tool result (write_file): saved"
        func rejected(_ history: [ChatMessage], _ text: String) -> Bool {
            GoalRunReply.unsupportedResult(text, lastToolStatus: .succeeded, history: history)
        }
        XCTAssertTrue(rejected([request, read], claim))
        XCTAssertTrue(rejected([write, request, read], claim))
        XCTAssertTrue(rejected([request, write, failed, read], claim))
        XCTAssertFalse(rejected([request, failed, write, read], claim))
        XCTAssertTrue(rejected([request, write, read], claim + "\nTool result (shell): passed"))
        XCTAssertFalse(rejected([request, read], "```text\n" + claim + "\n```"))
    }

    func testPauseReasonSurvivesRecoveryAndLegacyStepLimitIsRecognized() throws {
        var checkpoint = RunCheckpoint()
        checkpoint.transition(to: .paused, pauseReason: .goalUnverified)
        let restored = try JSONDecoder().decode(RunCheckpoint.self, from: JSONEncoder().encode(checkpoint))
        XCTAssertEqual(restored.pauseReason, .goalUnverified)
        XCTAssertEqual(restored.recoveryDetail, RunCheckpoint.PauseReason.goalUnverified.message)

        checkpoint.transition(to: .running)
        XCTAssertNil(checkpoint.recoveryDetail)
        checkpoint.transition(to: .paused, detail: "Tool step limit reached")
        XCTAssertEqual(checkpoint.recoveryDetail, RunCheckpoint.PauseReason.toolStepLimit.message)
    }

    func testGoalRunRequiresFinalVerificationMarkerAndReport() {
        XCTAssertNil(GoalRunReply.verifiedReport(in: "Waiting for a dependency."))
        XCTAssertNil(GoalRunReply.verifiedReport(in: "[GOAL VERIFIED]"))
        XCTAssertNil(GoalRunReply.verifiedReport(in: "Example\n[GOAL VERIFIED]\nStill waiting."))
        XCTAssertEqual(GoalRunReply.verifiedReport(in: "All 12 tests passed.\n\n[GOAL VERIFIED]\n"), "All 12 tests passed.")
    }

    func testPrematureCompletionGetsOneCheckAcrossReload() throws {
        var checkpoint = RunCheckpoint()
        let claim = "Verified.\n[GOAL VERIFIED]"
        XCTAssertEqual(checkpoint.evaluateGoal("Waiting for input."), .pause)
        guard case .requestCheck = checkpoint.evaluateGoal(claim) else {
            return XCTFail("No recorded work should prompt a check")
        }
        checkpoint.record(ToolCall(name: "verification", arguments: [:]), status: .failed)
        checkpoint = try JSONDecoder().decode(RunCheckpoint.self, from: JSONEncoder().encode(checkpoint))
        XCTAssertEqual(checkpoint.evaluateGoal(claim), .pause)
        checkpoint.record(ToolCall(name: "shell", arguments: [:]), status: .succeeded)
        XCTAssertEqual(checkpoint.evaluateGoal(claim), .accept("Verified."))
        checkpoint.record(ToolCall(name: "computer", arguments: ["action": .string("key")]), status: .failed)
        checkpoint.record(ToolCall(name: "update_plan", arguments: [:]), status: .succeeded)
        XCTAssertEqual(checkpoint.evaluateGoal(claim), .pause)
    }

    func testMovingGoalDiscardsEvidenceFromPriorWorkspace() throws {
        var chat = Session(title: "Goal", projectPath: "/first")
        chat.runCheckpoint = RunCheckpoint()
        chat.runCheckpoint?.record(ToolCall(name: "shell", arguments: [:]), status: .succeeded)
        XCTAssertNil(chat.runCheckpoint?.verificationGap)
        chat.move(toProjectPath: "/second")
        XCTAssertNotNil(chat.runCheckpoint?.verificationGap)
    }

    func testGoalChecksSurviveCompactionAndReloadWithoutRetainingInput() throws {
        var checkpoint = RunCheckpoint()
        XCTAssertNotNil(checkpoint.verificationGap)
        checkpoint.record(ToolCall(name: "read_file", arguments: [:]), status: .succeeded)
        XCTAssertNil(checkpoint.verificationGap)
        checkpoint.record(ToolCall(name: "write_file", arguments: ["content": .string("fixture-private")]), status: .succeeded)
        checkpoint.record(ToolCall(name: "update_plan", arguments: [:]), status: .succeeded)
        let data = try JSONEncoder().encode(checkpoint)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("fixture-private"))
        var restored = try JSONDecoder().decode(RunCheckpoint.self, from: data)
        XCTAssertNotNil(restored.verificationGap)
        XCTAssertEqual(restored.evidence?.successes, 2)
        restored.record(ToolCall(name: "shell", arguments: [:]), status: .failed)
        restored.record(ToolCall(name: "read_file", arguments: [:]), status: .succeeded)
        XCTAssertNotNil(restored.verificationGap)
        restored.record(ToolCall(name: "shell", arguments: [:]), status: .succeeded)
        XCTAssertNil(restored.verificationGap)
        XCTAssertEqual(restored.evidence?.failures, 1)
    }

    func testGoalChecksCannotSubstituteAcrossInterfaces() {
        var checkpoint = RunCheckpoint()
        func record(_ tool: String, _ action: String, _ status: ToolStatus = .succeeded) {
            checkpoint.record(ToolCall(name: tool, arguments: ["action": .string(action)]), status: status)
        }
        record("computer", "activate_app")
        record("computer", "key")
        record("browser", "type")
        record("browser_cdp", "click")
        record("computer", "frontmost_app")
        record("browser", "read")
        record("computer", "screenshot", .failed)
        XCTAssertEqual(checkpoint.evidence?.pending, [.desktop, .browserCDP])
        record("computer", "screenshot")
        XCTAssertNotNil(checkpoint.verificationGap)
        record("browser_cdp", "read")
        XCTAssertNil(checkpoint.verificationGap)
        record("computer", "type")
        XCTAssertNotNil(checkpoint.verificationGap)
    }

    func testLegacyGoalNeedsFreshEvidenceAndBookkeepingDoesNotCount() throws {
        let old = RunCheckpoint(lastToolStatus: .succeeded)
        var restored = try JSONDecoder().decode(RunCheckpoint.self, from: JSONEncoder().encode(old))
        for tool in ["update_plan", "remember", "update_goal", "tool_batch"] {
            restored.record(ToolCall(name: tool, arguments: [:]), status: .succeeded)
        }
        XCTAssertNotNil(restored.verificationGap)
        XCTAssertEqual(restored.evidence?.successes, 0)
    }

    func testGoalRecoveryResumesOnlyAtSafeBoundary() throws {
        for status in [RunCheckpoint.Status.running, .waitingForApproval, .executingTool] {
            var session = Session(title: "Goal", messages: [ChatMessage(role: .assistant, text: "Partial", isStreaming: true)])
            session.runCheckpoint = RunCheckpoint(status: status, pendingTool: status == .running ? nil : "write_file",
                                                   goalProvider: "local", goalModel: "fixture", goalRounds: 17)
            session = try JSONDecoder().decode(Session.self, from: JSONEncoder().encode(session))
            XCTAssertTrue(session.recoverInterruptedRun())
            XCTAssertEqual(session.runCheckpoint?.resumeAfterRelaunch, status == .running)
            XCTAssertEqual(session.runCheckpoint?.goalRounds, 17)
            XCTAssertFalse(session.recoverInterruptedRun())
            if status == .executingTool {
                XCTAssertTrue(session.messages.last?.text.contains("outcome is unknown") == true)
            }
        }
    }

    func testRunCommitKeepsQueuedWorkOnWriteFailure() throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        try fixture.write("blocked", "ordinary file")
        let queue = [QueuedPrompt(text: "next", attachments: ["fixture.txt"])]
        let original = Session(title: "Original", messages: [ChatMessage(role: .user, text: "keep")], queue: queue)
        var candidate = original
        candidate.queue.removeAll()
        candidate.messages = [ChatMessage(role: .user, text: "next")]
        candidate.runCheckpoint = RunCheckpoint()
        let store = SessionPersistence(fileURL: fixture.root.appendingPathComponent("blocked/history.json"))
        var live = [original]
        XCTAssertThrowsError(live = try store.committing(candidate, at: 0, in: live, selectedID: original.id))
        XCTAssertEqual(live, [original])
        var valid = SessionPersistence(fileURL: fixture.root.appendingPathComponent("history.json"))
        XCTAssertThrowsError(try valid.committing(candidate, at: 0, in: [Session(title: "Other")], selectedID: nil))
        XCTAssertNil(try valid.load())
        live = try valid.committing(candidate, at: 0, in: live, selectedID: original.id)
        XCTAssertEqual(try valid.load()?.sessions, live)
        XCTAssertTrue(live[0].queue.isEmpty)
        XCTAssertEqual(live[0].runCheckpoint?.id, candidate.runCheckpoint?.id)
    }

    func testStaleRunCannotFinishAnotherGeneration() {
        var checkpoint = RunCheckpoint()
        let id = checkpoint.id
        XCTAssertTrue(checkpoint.permitsReply(for: id))
        XCTAssertFalse(checkpoint.permitsReply(for: UUID()))
        checkpoint.transition(to: .cancelled)
        XCTAssertFalse(checkpoint.permitsReply(for: id))
    }

    func testGoalNeedsRecoveryAfterUnsuccessfulAction() throws {
        let reply = "All done.\n[GOAL VERIFIED]"
        for status in [ToolStatus.failed, .denied] {
            var checkpoint = RunCheckpoint()
            checkpoint.lastToolStatus = status
            let restored = try JSONDecoder().decode(RunCheckpoint.self, from: JSONEncoder().encode(checkpoint))
            XCTAssertNil(GoalRunReply.verifiedReport(in: reply, lastToolStatus: restored.lastToolStatus))
        }
        XCTAssertEqual(GoalRunReply.verifiedReport(in: reply, lastToolStatus: .succeeded), "All done.")
    }

    func testGoalResumeRequiresExistingUnchangedWorkspaceAndModel() throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        var chat = Session(title: "Goal", projectPath: fixture.root.path)
        chat.runCheckpoint = RunCheckpoint(goalProvider: "local", goalModel: "fixture")
        let endpoint = "https://fixture.invalid/model"
        chat.runCheckpoint?.goalDestination = RunCheckpoint.destination(workspace: fixture.root, endpoint: endpoint)
        XCTAssertTrue(chat.recoverInterruptedRun())
        let state = try XCTUnwrap(chat.runCheckpoint)
        XCTAssertTrue(state.canResumeGoal(provider: "local", model: "fixture", workspace: fixture.root, endpoint: endpoint))
        XCTAssertFalse(state.canResumeGoal(provider: "local", model: "other", workspace: fixture.root, endpoint: endpoint))
        XCTAssertFalse(state.canResumeGoal(provider: "local", model: "fixture",
            workspace: fixture.root.appendingPathComponent("missing"), endpoint: endpoint))
        chat.move(toProjectPath: fixture.root.deletingLastPathComponent().path)
        XCTAssertEqual(chat.runCheckpoint?.resumeAfterRelaunch, false)
    }

    func testUnverifiedResultPrefixRequiresRealExecution() {
        let reply = "Tool result: Computer action executed successfully."
        XCTAssertTrue(GoalRunReply.unsupportedResult(reply, lastToolStatus: nil))
        XCTAssertTrue(GoalRunReply.unsupportedResult("  Tool result (shell): exit 0", lastToolStatus: .failed))
        XCTAssertFalse(GoalRunReply.unsupportedResult(reply, lastToolStatus: .succeeded))
        XCTAssertFalse(GoalRunReply.unsupportedResult("Example of Tool result: ...", lastToolStatus: nil))
    }

    func testUnrecordedToolResultAfterIntroduction() {
        let reply = "Starting Blender.\n\n  Tool result: Activated Blender"
        XCTAssertTrue(GoalRunReply.unsupportedResult(reply, lastToolStatus: nil))
        XCTAssertFalse(GoalRunReply.unsupportedResult("```text\n" + reply + "\n```", lastToolStatus: nil))
    }

    func testUnreadableHistoryIsNotOverwritten() throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        let file = fixture.root.appendingPathComponent("sessions.json")
        let data = Data("incomplete session snapshot".utf8)
        try data.write(to: file)
        var store = SessionPersistence(fileURL: file)
        XCTAssertThrowsError(try store.load())
        XCTAssertThrowsError(try store.save(sessions: [Session(title: "Replacement")], selectedID: nil))
        XCTAssertEqual(try Data(contentsOf: file), data)
    }

    func testToolResultSurvivesRelaunchDuringPostToolHook() throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        var store = SessionPersistence(fileURL: fixture.root.appendingPathComponent("nested/sessions.json"))
        XCTAssertNil(try store.load())
        var session = Session(title: "Goal", messages: [
            ChatMessage(role: .tool, text: "Wrote answer.txt", toolName: "write_file", toolStatus: .succeeded),
        ])
        session.runCheckpoint = RunCheckpoint(status: .executingTool, completedSteps: 1,
            pendingTool: "post-tool hook for write_file", goalProvider: "local", goalModel: "fixture")
        try store.save(sessions: [session], selectedID: session.id)
        let snapshot = try XCTUnwrap(try store.load())
        XCTAssertEqual(snapshot.selectedID, session.id)
        var recovered = try XCTUnwrap(snapshot.sessions.first)
        XCTAssertTrue(recovered.recoverInterruptedRun())
        XCTAssertEqual(recovered.messages.first?.text, "Wrote answer.txt")
        XCTAssertEqual(recovered.messages.first?.toolStatus, .succeeded)
        XCTAssertEqual(recovered.messages.last?.toolName, "post-tool hook for write_file")
        XCTAssertEqual(recovered.runCheckpoint?.resumeAfterRelaunch, false)
        XCTAssertFalse(recovered.recoverInterruptedRun())
    }

    private func ended(_ store: BackgroundCommands, _ id: UUID, root: String) async throws -> BackgroundCommandRecord {
        for _ in 0..<250 {
            if let record = await store.get(id, workspace: root), record.endedAt != nil { return record }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        throw ToolError.message("Fixture process did not finish")
    }
    func testBackgroundCommandReturnsImmediatelyAndCapturesExitAndOutput() async throws {
        let fixture = try TestWorkspace(); defer { fixture.remove() }
        let store = BackgroundCommands(storageURL: nil)
        let start = Date()
        let job = try await store.start(command: "sleep 0.2; printf result; exit 7", workspace: fixture.root.path)
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.2)
        let result = try await ended(store, job.id, root: fixture.root.path)
        XCTAssertEqual(result.status, .failed)
        XCTAssertEqual(result.exitCode, 7)
        XCTAssertEqual(result.output, "result")
        let unrelated = await store.get(job.id, workspace: fixture.root.appendingPathComponent("other").path)
        XCTAssertNil(unrelated)
    }
    func testBackgroundConcurrencyLimitCancellationAndTimeout() async throws {
        let fixture = try TestWorkspace(); defer { fixture.remove() }
        let store = BackgroundCommands(storageURL: nil, limit: 1)
        let job = try await store.start(command: "exec sleep 30", workspace: fixture.root.path)
        do { _ = try await store.start(command: "printf extra", workspace: fixture.root.path); XCTFail("Limit must be enforced") }
        catch { XCTAssertTrue(error.localizedDescription.contains("limit")) }
        let denied = await store.stop(job.id, workspace: "/unrelated")
        XCTAssertFalse(denied)
        let stopped = await store.stop(job.id, workspace: fixture.root.path)
        XCTAssertTrue(stopped)
        let result = try await ended(store, job.id, root: fixture.root.path)
        XCTAssertEqual(result.status, .stopped)
        let timed = try await store.start(command: "trap '' TERM; sleep 30", workspace: fixture.root.path, timeout: 0.1)
        let timedResult = try await ended(store, timed.id, root: fixture.root.path)
        XCTAssertEqual(timedResult.status, .timedOut)
    }
    func testBackgroundLargeOutputAndHistorySurviveRestart() async throws {
        let fixture = try TestWorkspace(); defer { fixture.remove() }
        let file = fixture.root.appendingPathComponent("state/jobs.json")
        let store = BackgroundCommands(storageURL: file)
        let job = try await store.start(command: "/usr/bin/yes abc | /usr/bin/head -c 1000000; printf FINAL", workspace: fixture.root.path)
        let result = try await ended(store, job.id, root: fixture.root.path)
        XCTAssertEqual(result.status, .succeeded)
        XCTAssertTrue(result.output.hasSuffix("FINAL"))
        XCTAssertTrue(result.output.contains("truncated"))
        XCTAssertLessThan(result.output.utf8.count, 263_000)
        let restored = BackgroundCommands(storageURL: file)
        let saved = await restored.get(job.id, workspace: fixture.root.path)
        XCTAssertEqual(saved, result)
    }
    func testBackgroundRunningRecordsBecomeInterruptedWithoutReplay() async throws {
        let fixture = try TestWorkspace(); defer { fixture.remove() }
        let file = fixture.root.appendingPathComponent("jobs.json")
        let store = BackgroundCommands(storageURL: file)
        let job = try await store.start(command: "exec sleep 30", workspace: fixture.root.path)
        let restored = BackgroundCommands(storageURL: file)
        let record = await restored.get(job.id, workspace: fixture.root.path)
        XCTAssertEqual(record?.status, .interrupted)
        let replay = await restored.stop(job.id, workspace: fixture.root.path)
        XCTAssertFalse(replay)
        await store.stopAll()
    }

    func testBackgroundRecoveryKeepsOlderActiveJobAcrossPruningAndRestart() async throws {
        let fixture = try TestWorkspace(); defer { fixture.remove() }
        let root = fixture.root.path
        let file = fixture.root.appendingPathComponent("jobs.json")
        let active = BackgroundCommandRecord(id: UUID(), workspace: root, command: "unexpected replay",
                                             startedAt: Date(timeIntervalSince1970: 1))
        let completed = (0..<100).map { index in
            BackgroundCommandRecord(id: UUID(), workspace: root, command: "done", status: .succeeded,
                                    startedAt: Date(timeIntervalSince1970: Double(index + 2)), exitCode: 0)
        }
        try JSONEncoder().encode([active] + completed).write(to: file)
        let store = BackgroundCommands(storageURL: file)
        let recovered = await store.get(active.id, workspace: root)
        XCTAssertEqual(recovered?.status, .interrupted)
        XCTAssertNotNil(recovered?.endedAt)
        XCTAssertNil(recovered?.exitCode)

        let next = try await store.start(command: "true", workspace: root, executable: "/usr/bin/true", arguments: [])
        _ = try await ended(store, next.id, root: root)
        let reloaded = BackgroundCommands(storageURL: file)
        let persisted = await reloaded.get(active.id, workspace: root)
        XCTAssertEqual(persisted, recovered)
        let recent = await reloaded.get(next.id, workspace: root)
        XCTAssertEqual(recent?.status, .succeeded)
    }

    func testShutdownDoesNotOverwriteTimeoutWhileProcessIsTerminating() async throws {
        let fixture = try TestWorkspace(); defer { fixture.remove() }
        let root = fixture.root.path
        let file = fixture.root.appendingPathComponent("jobs.json")
        let store = BackgroundCommands(storageURL: file)
        // Ignore TERM so the actor has time to enter stopAll while its forced
        // termination is pending. Signal readiness only after installing the trap.
        let command = "trap '' TERM; printf ready; exec /bin/sleep 5"
        let job = try await store.start(command: command, workspace: root,
                                        executable: "/bin/sh", arguments: ["-c", command])
        for _ in 0..<150 {
            if await store.get(job.id, workspace: root)?.output == "ready" { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let timedOut = await store.stop(job.id, workspace: root, timedOut: true)
        await store.stopAll()
        XCTAssertTrue(timedOut)
        let record = try await ended(store, job.id, root: root)
        XCTAssertEqual(record.output, "ready")
        XCTAssertEqual(record.status, .timedOut)
        let persisted = await BackgroundCommands(storageURL: file).get(job.id, workspace: root)
        XCTAssertEqual(persisted, record)
    }

    func testRecoveryPreservesPlanPartialTextAndUnknownToolOutcomeOnce() throws {
        var chat = Session(title: "Recovery", messages: [ChatMessage(role: .user, text: "Finish the goal"),
            ChatMessage(role: .assistant, text: "Partial output", isStreaming: true)],
            plan: [PlanStep(title: "Verify", status: .inProgress)], approvedTools: ["shell"])
        chat.runCheckpoint = RunCheckpoint(status: .executingTool, completedSteps: 8, pendingTool: "shell")
        chat = try JSONDecoder().decode(Session.self, from: JSONEncoder().encode(chat))
        XCTAssertTrue(chat.recoverInterruptedRun())
        XCTAssertEqual(chat.runCheckpoint?.status, .interrupted)
        XCTAssertEqual(chat.plan.first?.status, .inProgress)
        XCTAssertFalse(chat.messages[1].isStreaming)
        XCTAssertEqual(chat.messages[1].text, "Partial output")
        XCTAssertTrue(chat.messages.last?.text.contains("outcome is unknown") == true)
        XCTAssertTrue(chat.approvedTools.isEmpty)
        XCTAssertFalse(chat.recoverInterruptedRun())
        XCTAssertEqual(chat.messages.count, 3)
    }
    func testRecoveryDoesNotInventToolExecutionWhileAwaitingApproval() {
        var chat = Session(title: "Approval")
        chat.runCheckpoint = RunCheckpoint(status: .waitingForApproval, pendingTool: "write_file")
        XCTAssertTrue(chat.recoverInterruptedRun())
        XCTAssertTrue(chat.messages.isEmpty)
        XCTAssertNil(chat.runCheckpoint?.pendingTool)
    }
    func testRetinaAndNegativeDisplayCoordinates() {
        let screen = CGRect(x: -1440, y: -900, width: 1440, height: 900)
        let result = ComputerGeometry.desktopPoint(pixel: CGPoint(x: 1440, y: 900), imageSize: CGSize(width: 2880, height: 1800), quartzBounds: screen)
        XCTAssertEqual(result, CGPoint(x: -720, y: -450))
        XCTAssertEqual(ComputerGeometry.localPoint(CGPoint(x: -720, y: -450), quartzBounds: screen), CGPoint(x: 720, y: 450))
        XCTAssertNil(ComputerGeometry.localPoint(CGPoint(x: CGFloat.infinity, y: 0), quartzBounds: screen))
        XCTAssertNil(ComputerGeometry.desktopPoint(pixel: .zero, imageSize: .zero, quartzBounds: screen))
        XCTAssertNil(ComputerGeometry.desktopPoint(pixel: CGPoint(x: -1, y: 0), imageSize: CGSize(width: 100, height: 100), quartzBounds: screen))
    }
    func testPrecisionCropAndDragUseOffsetDesktopCoordinates() throws {
        let display = CGRect(x: -1600, y: 0, width: 1600, height: 900)
        let region = CGRect(x: -240, y: 610, width: 180, height: 100)
        let bounds = try XCTUnwrap(ComputerGeometry.captureBounds(region: region, display: display))
        let size = CGSize(width: 360, height: 200)
        let start = try XCTUnwrap(ComputerGeometry.desktopPoint(pixel: CGPoint(x: 19, y: 29), imageSize: size, quartzBounds: bounds))
        let end = try XCTUnwrap(ComputerGeometry.desktopPoint(pixel: CGPoint(x: 219, y: 109), imageSize: size, quartzBounds: bounds))
        XCTAssertEqual(start, CGPoint(x: -230.5, y: 624.5))
        XCTAssertEqual(end, CGPoint(x: -130.5, y: 664.5))
        let path = ComputerGeometry.dragPoints(from: start, to: end, steps: 4)
        XCTAssertEqual(path.count, 4)
        XCTAssertEqual(path[1], CGPoint(x: -180.5, y: 644.5))
        XCTAssertEqual(path.last, end)
        XCTAssertNil(ComputerGeometry.captureBounds(region: CGRect(x: -50, y: 610, width: 180, height: 100), display: display))
        XCTAssertNil(ComputerGeometry.desktopPoint(pixel: CGPoint(x: 360, y: 200), imageSize: size, quartzBounds: bounds))
    }

    func testDesktopMouseActionsStillRequireApproval() {
        for action in ["move", "click", "drag", "scroll"] {
            XCTAssertTrue(ToolRunner.requiresApproval(ToolCall(name: "computer", arguments: ["action": .string(action)])))
        }
        XCTAssertFalse(ToolRunner.requiresApproval(ToolCall(name: "computer", arguments: ["action": .string("screenshot")])))
    }

    func testConcurrentTerminalAcquisitionReturnsTheSameReadySession() async throws {
        let fixture = try TestWorkspace(); defer { fixture.remove() }
        let manager = TerminalManager()
        async let first = manager.session(for: fixture.root.path)
        async let second = manager.session(for: fixture.root.path)
        let (a, b) = try await (first, second)
        XCTAssertTrue(a === b)
        let result = try await a.run("printf ready", timeout: 2)
        XCTAssertEqual(result.output, "ready")
        await manager.closeAll()
    }
    func testBackgroundMutationsRequireApproval() {
        XCTAssertTrue(ToolRunner.requiresApproval(ToolCall(name: "background_task", arguments: ["action": .string("start")])))
        XCTAssertTrue(ToolRunner.requiresApproval(ToolCall(name: "background_task", arguments: ["action": .string("stop")])))
        XCTAssertFalse(ToolRunner.requiresApproval(ToolCall(name: "background_task", arguments: ["action": .string("read")])))
    }
    @MainActor
    func testNewMemoryDraftPreservesIdentityEnabledStateAndGoalStatus() throws {
        let fixture = try TestWorkspace(); defer { fixture.remove() }
        let path = fixture.root.appendingPathComponent("memory.json")
        let store = MemoryStore(fileURL: path)
        var draft = MemoryItem(kind: .goal, text: "  Verify the release  ", goalStatus: .completed)
        draft.enabled = false
        XCTAssertTrue(store.saveDraft(draft))
        XCTAssertEqual(store.items.first?.id, draft.id)
        XCTAssertEqual(store.items.first?.text, "Verify the release")
        XCTAssertFalse(store.items.first!.enabled)
        XCTAssertTrue(store.activeGoals.isEmpty)
        draft.kind = .memory
        draft.text = "Updated preference"
        XCTAssertTrue(store.saveDraft(draft))
        XCTAssertEqual(store.items.count, 1)
        XCTAssertNil(store.items.first?.goalStatus)
        let restored = MemoryStore(fileURL: path)
        XCTAssertEqual(restored.items.first?.id, draft.id)
        XCTAssertFalse(restored.items.first!.enabled)
        draft.text = " \n "
        XCTAssertFalse(store.saveDraft(draft))
        XCTAssertEqual(store.items.first?.text, "Updated preference")
    }

}

extension RecoveryAndBackgroundTests {
    func testAutoQueueRequiresOriginalDestinationAfterReload() throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        let expected = try XCTUnwrap(RunCheckpoint.destination(workspace: fixture.root, endpoint: "first"))
        var prompt = QueuedPrompt(text: "next", provider: "local", model: "example")
        XCTAssertFalse(prompt.canSendAutomatically(provider: "local", model: "example", destination: expected))
        prompt.destination = expected
        let restored = try JSONDecoder().decode(QueuedPrompt.self, from: JSONEncoder().encode(prompt))
        XCTAssertTrue(restored.canSendAutomatically(provider: "local", model: "example", destination: expected))
        XCTAssertFalse(restored.canSendAutomatically(provider: "openAI", model: "example", destination: expected))
        XCTAssertFalse(restored.canSendAutomatically(provider: "local", model: "other", destination: expected))
        for changed in [RunCheckpoint.destination(workspace: fixture.root, endpoint: "second"),
                        RunCheckpoint.destination(workspace: nil, endpoint: "first"), nil] {
            XCTAssertFalse(restored.canSendAutomatically(provider: "local", model: "example", destination: changed))
        }
        let old = try JSONDecoder().decode(QueuedPrompt.self, from: Data(#"{"text":"next"}"#.utf8))
        XCTAssertFalse(old.canSendAutomatically(provider: "local", model: "example", destination: expected))
    }

    func testInterruptedSteeringIsRecoverableButNeverAutomaticallySent() throws {
        var checkpoint = RunCheckpoint()
        checkpoint.goalModel = "example"
        checkpoint.goalLimit = 8
        var item = QueuedPrompt(text: "correction", provider: "local", model: "example")
        item.destination = Data([42])
        item.steeringRunID = checkpoint.id
        var session = Session(title: "Steering", projectPath: "/tmp", queue: [item])
        session.runCheckpoint = checkpoint
        var restored = try JSONDecoder().decode(Session.self, from: JSONEncoder().encode(session))
        _ = restored.recoverInterruptedRun()
        XCTAssertEqual(restored.queue.first, item)
        XCTAssertEqual(restored.runCheckpoint?.resumeAfterRelaunch, false)
        XCTAssertFalse(try XCTUnwrap(restored.queue.first).canSendAutomatically(
            provider: "local", model: "example", destination: item.destination))
    }

    func testClearRemovesPendingWorkAndRecoveryAcrossReload() throws {
        var session = Session(title: "Old goal", titleSource: .generated, isPinned: true,
                              projectPath: "/tmp", messages: [ChatMessage(role: .user, text: "Old")],
                              queue: [QueuedPrompt(text: "next", attachments: [])], approvedTools: ["shell"])
        session.runCheckpoint = RunCheckpoint()
        session.compactionAnchor = "Old"
        session.patchCheckpoint = PatchCheckpoint(patch: "old", workspace: "/tmp")
        session.clearConversation()
        let restored = try JSONDecoder().decode(Session.self, from: JSONEncoder().encode(session))
        XCTAssertTrue(restored.messages.isEmpty && restored.queue.isEmpty && restored.approvedTools.isEmpty)
        XCTAssertNil(restored.runCheckpoint)
        XCTAssertNil(restored.compactionAnchor)
        XCTAssertNil(restored.patchCheckpoint)
        XCTAssertEqual(restored.titleSource, .placeholder)
        XCTAssertTrue(restored.isPinned)
        XCTAssertEqual(restored.projectPath, "/tmp")
        var named = Session(title: "Personal")
        named.clearConversation()
        XCTAssertEqual(named.title, "Personal")
    }

    func testHostedStreamsRequireCompletionEvenAfterToolText() throws {
        let cases: [(HostedResponseStream.Format, String, String)] = [
            (.chat, #"{"choices":[{"delta":{"content":"ACTION"}}]}"#, "[DONE]"),
            (.responses, #"{"type":"response.output_text.delta","delta":"ACTION"}"#,
             #"{"type":"response.completed","response":{"status":"completed","usage":{"input_tokens":3,"output_tokens":5}}}"#),
            (.anthropic, #"{"type":"content_block_delta","delta":{"type":"text_delta","text":"ACTION"}}"#,
             #"{"type":"message_stop"}"#)
        ]
        let action = "```tool\n{\"name\":\"list_files\",\"arguments\":{}}\n```"
        let encoded = String(decoding: try JSONEncoder().encode(action), as: UTF8.self)
        for (format, delta, end) in cases {
            var stream = HostedResponseStream(format)
            XCTAssertNil(try stream.receive(": keepalive"))
            XCTAssertEqual(try stream.receive("data: " + delta.replacingOccurrences(of: "\"ACTION\"", with: encoded)), action)
            XCTAssertThrowsError(try stream.validateEnd())
            XCTAssertNil(try stream.receive("data: " + end))
            XCTAssertNoThrow(try stream.validateEnd())
            if format == .responses { XCTAssertEqual(stream.usage?.total, 8) }
        }
    }

    func testHostedStreamFailuresCannotFinishNormally() {
        let cases: [(HostedResponseStream.Format, String)] = [
            (.chat, #"{"choices":[{"finish_reason":"length"}]}"#),
            (.chat, #"{"choices":[{"finish_reason":"content_filter"}]}"#),
            (.chat, #"{"error":{"message":"private detail"}}"#),
            (.responses, #"{"type":"response.failed"}"#),
            (.responses, #"{"type":"response.incomplete"}"#),
            (.responses, "[DONE]"),
            (.anthropic, #"{"type":"message_delta","delta":{"stop_reason":"max_tokens"}}"#),
            (.anthropic, #"{"type":"error","error":{"message":"private detail"}}"#),
            (.anthropic, "{")
        ]
        for (format, payload) in cases {
            var stream = HostedResponseStream(format)
            XCTAssertThrowsError(try stream.receive("data: " + payload)) {
                XCTAssertFalse($0.localizedDescription.contains("private detail"))
            }
        }
    }

    func testUsageAfterStopAndAnthropicUsageAcrossEvents() throws {
        var chat = HostedResponseStream(.chat)
        _ = try chat.receive(#"data: {"choices":[{"finish_reason":"stop","delta":{}}]}"#)
        _ = try chat.receive(#"data: {"choices":[],"usage":{"prompt_tokens":4,"completion_tokens":9}}"#)
        try chat.validateEnd()
        XCTAssertEqual(chat.usage?.total, 13)
        var claude = HostedResponseStream(.anthropic)
        _ = try claude.receive(#"data: {"type":"message_start","message":{"usage":{"input_tokens":4}}}"#)
        _ = try claude.receive(#"data: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":9}}"#)
        XCTAssertThrowsError(try claude.validateEnd())
        _ = try claude.receive(#"data: {"type":"message_stop"}"#)
        try claude.validateEnd()
        XCTAssertEqual(claude.usage?.total, 13)
    }
}

extension RecoveryAndBackgroundTests {
    func testDiscoverThousandToolsAndReadLargeSchemaWithoutInvocation() {
        let server = UUID()
        let schema = String(repeating: "x", count: 5500) + "lastParameter"
        let tools = (0..<1000).map { index in
            MCPTool(serverID: server, serverName: "fixture", name: "operation_\(index)",
                    description: "Search files", inputSchema: schema, uiResourceUri: nil)
        }
        let prompt = ToolDiscovery.prompt(tools)
        XCTAssertLessThan(prompt.count, 4500)
        XCTAssertTrue(prompt.contains("discover_tools"))
        let target = tools[999].toolName
        let search = ToolCall(name: "discover_tools", arguments: ["query": .string("files OPERATION_999")])
        XCTAssertTrue(ToolDiscovery.lookup(search, in: tools).output.contains(target))
        let first = ToolCall(name: "discover_tools", arguments: ["name": .string(target)])
        XCTAssertTrue(ToolDiscovery.lookup(first, in: tools).output.contains("Next offset: 4000"))
        let next = ToolCall(name: "discover_tools", arguments: ["name": .string(target), "offset": .number(4000)])
        XCTAssertTrue(ToolDiscovery.lookup(next, in: tools).output.hasSuffix("lastParameter"))
        XCTAssertEqual(ToolDiscovery.lookup(first, in: tools + [tools[999]]).status, .failed)
        let invalid = ToolCall(name: "discover_tools", arguments: ["offset": .number(-1)])
        XCTAssertEqual(ToolDiscovery.lookup(invalid, in: tools).status, .failed)
        XCTAssertTrue(ToolRunner.requiresApproval(ToolCall(name: target, arguments: [:])))
        XCTAssertTrue(RunEvidence.bookkeeping.contains(search.name))
    }
}

extension RecoveryAndBackgroundTests {
    func testGoalBudgetAcrossFourThousandRoundsAndRestarts() throws {
        var checkpoint = RunCheckpoint(goalProvider: "local", goalModel: "fixture", goalRounds: 0, goalLimit: 4096)
        for round in 0..<4096 {
            XCTAssertEqual(checkpoint.remainingRounds, 4096 - round)
            checkpoint.goalRounds = round + 1
            if round.isMultiple(of: 17) {
                checkpoint = try JSONDecoder().decode(RunCheckpoint.self, from: JSONEncoder().encode(checkpoint))
            }
        }
        XCTAssertEqual(checkpoint.remainingRounds, 0)
        var exhausted = Session(title: "Exhausted")
        exhausted.runCheckpoint = checkpoint
        XCTAssertTrue(exhausted.recoverInterruptedRun())
        XCTAssertEqual(exhausted.runCheckpoint?.resumeAfterRelaunch, false)
        for invalid in [Int.min, -1, 0, 257, Int.max] {
            checkpoint.goalLimit = invalid
            XCTAssertEqual(checkpoint.roundLimit, 256)
        }
        checkpoint.goalRounds = Int.min
        XCTAssertEqual(checkpoint.remainingRounds, 0)
        checkpoint.goalLimit = nil
        checkpoint.goalRounds = 255
        XCTAssertEqual(checkpoint.remainingRounds, 1)
    }

    func testRecoveryRejectsReplacementFolderChangedServerAndUnboundCheckpoints() throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        let root = fixture.root.appendingPathComponent("workspace")
        let manager = FileManager.default
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        let endpoint = "https://original.invalid/private-fixture"
        var checkpoint = RunCheckpoint(status: .interrupted, goalProvider: "local", goalModel: "fixture",
                                       resumeAfterRelaunch: true)
        func canResume(_ url: String) -> Bool {
            checkpoint.canResumeGoal(provider: "local", model: "fixture", workspace: root, endpoint: url)
        }
        XCTAssertFalse(canResume(endpoint))
        checkpoint.goalDestination = try XCTUnwrap(RunCheckpoint.destination(workspace: root, endpoint: endpoint))
        let encoded = try JSONEncoder().encode(checkpoint)
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("private-fixture"))
        checkpoint = try JSONDecoder().decode(RunCheckpoint.self, from: encoded)
        XCTAssertTrue(canResume(endpoint))
        XCTAssertFalse(canResume("https://changed.invalid"))
        try fixture.write("workspace/a.txt", "editing files must not change workspace identity")
        XCTAssertTrue(canResume(endpoint))
        try manager.moveItem(at: root, to: fixture.root.appendingPathComponent("original"))
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        XCTAssertFalse(canResume(endpoint))
    }

    func testUnchangedReadCyclesPauseButProgressAndPollingDoNot() {
        var tracker = UnchangedReadTracker()
        func check(_ path: String, _ output: String = "same", tool: String = "read_file") -> Bool {
            tracker.record(ToolCall(name: tool, arguments: ["path": .string(path)]), result: .ok(output))
        }
        for i in 0..<6 { XCTAssertEqual(check(i.isMultiple(of: 2) ? "a" : "b"), i == 5) }
        for i in 0..<500 { XCTAssertFalse(check("a", String(i))) }
        for _ in 0..<50 {
            XCTAssertFalse(check("a"))
            XCTAssertFalse(check("job", tool: "background_task"))
        }
        XCTAssertFalse(check("a"))
        XCTAssertFalse(check("a"))
        XCTAssertTrue(check("a"))
    }

    func testAmbiguousRunningCheckpointDoesNotAutoResume() {
        var session = Session(title: "Incomplete")
        session.runCheckpoint = RunCheckpoint(status: .running, pendingTool: "write_file",
                                               goalProvider: "local", goalModel: "fixture")
        XCTAssertTrue(session.recoverInterruptedRun())
        XCTAssertEqual(session.runCheckpoint?.resumeAfterRelaunch, false)
    }
}

extension RecoveryAndBackgroundTests {
    func testPlanModeUsesAnExplicitReadOnlyToolSetAndClearsApprovals() throws {
        var session = Session(title: "Planning", approvedTools: ["shell", "write_file"])
        session.mode = .plan
        XCTAssertTrue(session.approvedTools.isEmpty)
        let restored = try JSONDecoder().decode(Session.self, from: JSONEncoder().encode(session))
        XCTAssertEqual(restored.mode, .plan)
        for name in ["ask_user", "update_plan", "view_image", "read_file", "list_files", "search_files", "search_codebase"] {
            let call = ToolCall(name: name, arguments: [:])
            XCTAssertTrue(restored.mode.allows(call), name)
            XCTAssertFalse(ConversationMode.chat.allows(call), name)
        }
        for name in ["write_file", "create_document", "apply_patch", "mcp__server__action", "shell",
                     "terminal", "lsp", "computer", "browser", "browser_cdp", "background_task", "remember",
                     "update_goal", "fanout", "subagent", "implement_parallel", "web_fetch", "future_tool"] {
            XCTAssertFalse(restored.mode.allows(ToolCall(name: name, arguments: [:])), name)
        }
        XCTAssertFalse(restored.mode.allows(ToolCall(name: "search_codebase", arguments: ["action": .string("rebuild")])))
        session.mode = .chat
        XCTAssertTrue(session.chatOnly)
        session.mode = .agent
        XCTAssertFalse(session.chatOnly)
        XCTAssertEqual(session.mode, .agent)
    }

    func testClarificationValidationAndInterruptionNeverProveCompletionOrReplay() throws {
        func request(_ text: String, _ choices: [String]) -> AgentQuestion? {
            AgentQuestion(ToolCall(name: "ask_user", arguments: ["question": .string(text),
                "options": .array(choices.map(ToolValue.string))]), sessionID: UUID(), model: "fixture")
        }
        XCTAssertNil(request(" ", []))
        XCTAssertNil(request(String(repeating: "?", count: 1001), []))
        XCTAssertNil(request("Choose", ["Same ", " Same"]))
        XCTAssertNil(request("Choose", (1...7).map(String.init)))
        XCTAssertEqual(request(" Choose ", ["Yes", "No "])?.options, ["Yes", "No"])
        var checkpoint = RunCheckpoint()
        checkpoint.goalModel = "fixture"
        checkpoint.record(ToolCall(name: "ask_user", arguments: [:]), status: .succeeded)
        XCTAssertNotNil(checkpoint.verificationGap)
        checkpoint.transition(to: .waitingForInput, tool: "ask_user")
        var session = Session(title: "Clarification")
        session.runCheckpoint = checkpoint
        XCTAssertTrue(session.recoverInterruptedRun())
        XCTAssertEqual(session.runCheckpoint?.status, .interrupted)
        XCTAssertEqual(session.runCheckpoint?.resumeAfterRelaunch, false)
        XCTAssertTrue(session.messages.isEmpty)
    }
}
