import XCTest
import TalosToolParser

final class LongRunningStateTests: XCTestCase {
    func testCompactionRetainsAnEditableGoalAfterCorrectionsAndManualContinuation() throws {
        let original = ChatMessage(role: .user, text: "Build the report")
        var session = Session(title: "Goal", messages: [
            ChatMessage(role: .user, text: "Earlier task"),
            original,
            ChatMessage(role: .assistant, text: "Progress")
        ])
        session.runCheckpoint = RunCheckpoint(goalModel: "local", goalRequestID: original.id)
        for followUp in ["Use the new inputs", "Continue from the saved plan"] {
            session.messages += [ChatMessage(role: .user, text: followUp), ChatMessage(role: .assistant, text: "Result")]
            let snapshot = session.messages
            var pages = CompactionPages(snapshot, characterLimit: 64, goalRequestID: session.retainedGoalID)
            var excerpt = ""
            while let page = pages.next() { excerpt.append(page) }
            XCTAssertTrue(excerpt.contains("Progress") || excerpt.contains("Earlier conversation summary:"))
            XCTAssertFalse(excerpt.contains(original.text))
            XCTAssertTrue(session.applyCompaction("Earlier steps", replacing: snapshot))
            session = try JSONDecoder().decode(Session.self, from: JSONEncoder().encode(session))
            XCTAssertEqual(session.messages.count, 4)
            XCTAssertEqual(session.messages[1], original)
            XCTAssertEqual(session.messages[2].text, followUp)
            XCTAssertEqual(session.retainedGoalID, original.id)
            session.runCheckpoint?.transition(to: .paused)
        }
        session.runCheckpoint?.transition(to: .completed)
        XCTAssertNil(session.retainedGoalID)
        XCTAssertTrue(session.applyCompaction("Done", replacing: session.messages))
        XCTAssertFalse(session.messages.contains(original))
    }

    func testHistoryWithAmbiguousIdentifiersIsProtectedFromOverwrite() throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        let url = fixture.root.appendingPathComponent("sessions.json")
        let message = ChatMessage(role: .user, text: "Example")
        let prompt = QueuedPrompt(text: "Next", attachments: [])
        let chat = Session(title: "One", messages: [message], queue: [prompt])
        var repeatedMessage = chat
        repeatedMessage.messages.append(message)
        var repeatedQueue = chat
        repeatedQueue.queue.append(prompt)
        for invalid in [[chat, chat], [repeatedMessage], [repeatedQueue]] {
            let data = try JSONEncoder().encode(SessionPersistence.Snapshot(sessions: invalid, selectedID: chat.id))
            try data.write(to: url)
            var store = SessionPersistence(fileURL: url)
            XCTAssertThrowsError(try store.load())
            XCTAssertThrowsError(try store.save(sessions: [], selectedID: nil))
            XCTAssertEqual(try Data(contentsOf: url), data)
        }
    }

    func testRestoredRunCountersCannotOverflow() throws {
        var checkpoint = RunCheckpoint(completedSteps: .max)
        checkpoint.recordStep()
        XCTAssertEqual(checkpoint.completedSteps, .max)
        var evidence = RunEvidence()
        let call = ToolCall(name: "list_files", arguments: [:])
        evidence.record(call, status: .succeeded)
        let data = try JSONEncoder().encode(evidence)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        for key in ["successes", "failures", "observations"] { object[key] = Int.max }
        evidence = try JSONDecoder().decode(RunEvidence.self, from: JSONSerialization.data(withJSONObject: object))
        evidence.record(call, status: .succeeded)
        evidence.record(call, status: .failed)
        XCTAssertEqual(evidence.successes, .max)
        XCTAssertEqual(evidence.failures, .max)
        XCTAssertEqual(evidence.observations, .max)
    }

    func testUnreadStatusSurvivesHistoryRoundTripAndClearsWithConversation() throws {
        var chat = try JSONDecoder().decode(Session.self, from: Data(#"{"title":"Legacy"}"#.utf8))
        XCTAssertFalse(chat.isUnread)
        chat.isUnread = true
        var restored = try JSONDecoder().decode(Session.self, from: JSONEncoder().encode(chat))
        XCTAssertEqual(restored, chat)
        XCTAssertTrue(restored.needsAttention)
        restored.clearConversation()
        XCTAssertFalse(restored.needsAttention)
    }

    func testAttentionCyclesAcrossProjectsIgnoringCurrentAndArchivedChats() {
        var unread = Session(title: "New reply", projectPath: "/a")
        unread.isUnread = true
        var archived = Session(title: "Archived", archived: true)
        archived.isUnread = true
        var waiting = Session(title: "Approval", projectPath: "/b")
        waiting.runCheckpoint = RunCheckpoint()
        waiting.runCheckpoint?.transition(to: .waitingForApproval)
        let chats = [unread, archived, Session(title: "Read"), waiting]
        XCTAssertNil(Session.nextAttentionID(in: [], after: nil))
        XCTAssertEqual(Session.nextAttentionID(in: chats, after: nil), unread.id)
        XCTAssertEqual(Session.nextAttentionID(in: chats, after: UUID()), unread.id)
        XCTAssertEqual(Session.nextAttentionID(in: chats, after: unread.id), waiting.id)
        XCTAssertEqual(Session.nextAttentionID(in: chats, after: waiting.id), unread.id)
        XCTAssertNil(Session.nextAttentionID(in: [archived, waiting], after: waiting.id))
        waiting.runCheckpoint?.transition(to: .waitingForInput)
        XCTAssertTrue(waiting.needsAttention)
        waiting.runCheckpoint?.transition(to: .executingTool)
        XCTAssertFalse(waiting.needsAttention)
    }

    func testCuttingAConversationRestoresOnlyTheLastRetainedPlan() throws {
        let original = [PlanStep(title: "Inspect", status: .completed), PlanStep(title: "Verify", status: .inProgress)]
        let replacement = [PlanStep(title: "Later work")]
        let first = ChatMessage(role: .tool, text: "Updated", toolName: "update_plan", toolStatus: .succeeded,
                                planSnapshot: original)
        let failure = ChatMessage(role: .tool, text: "Rejected", toolName: "update_plan", toolStatus: .failed,
                                  planSnapshot: replacement)
        let last = ChatMessage(role: .tool, text: "Updated", toolName: "update_plan", toolStatus: .succeeded,
                               planSnapshot: replacement)
        let session = Session(title: "Branch", messages: [first, failure, last, failure], plan: replacement)
        let encoded = try JSONEncoder().encode(session)
        let saved = try JSONDecoder().decode(Session.self, from: encoded)
        XCTAssertEqual(saved, session)
        XCTAssertNil(saved.messages[1].planSnapshot)
        XCTAssertEqual(saved.messages[0].planSnapshot, original)
        XCTAssertTrue(saved.planForPrefix(0).isEmpty)
        XCTAssertEqual(saved.planForPrefix(1), original)
        XCTAssertEqual(saved.planForPrefix(2), original)
        XCTAssertEqual(saved.planForPrefix(3), replacement)
        XCTAssertEqual(ConversationBranching.copy(saved.messages).first?.planSnapshot, original)
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("arguments"))

        // A successful legacy receipt is newer than the known snapshot.
        // Skipping it would revive an obsolete plan.
        let legacy = try JSONDecoder().decode(ChatMessage.self, from: Data(
            #"{"role":"tool","text":"Updated","toolName":"update_plan","toolStatus":"succeeded"}"#.utf8))
        var mixed = saved
        mixed.messages[1] = legacy
        XCTAssertTrue(mixed.planForPrefix(2).isEmpty)
        mixed.messages = [first, ChatMessage(role: .user, text: "New direction"), last, failure]
        XCTAssertTrue(mixed.applyCompaction("Earlier work", replacing: mixed.messages))
        XCTAssertTrue(mixed.planForPrefix(2).isEmpty)
    }

    func testPlanSnapshotLimitsExcludeUnrelatedAndOversizedResultsWithoutClipping() throws {
        func receipt(_ steps: [PlanStep], name: String = "update_plan") -> ChatMessage {
            ChatMessage(role: .tool, text: "Updated", toolName: name, toolStatus: .succeeded, planSnapshot: steps)
        }
        let full = (0..<64).map { PlanStep(title: "Item \($0)") }
        XCTAssertEqual(receipt(full).planSnapshot, full)
        XCTAssertNil(receipt(full + [PlanStep(title: "Excess")]).planSnapshot)
        XCTAssertNil(receipt(full, name: "read_file").planSnapshot)
        let bytes = PlanStep(title: String(repeating: "é", count: 4096))
        XCTAssertEqual(receipt([bytes]).planSnapshot, [bytes])
        XCTAssertNil(receipt([bytes, PlanStep(title: "x")]).planSnapshot)
        let encoded = try JSONEncoder().encode(receipt([bytes, PlanStep(title: "x")]))
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("planSnapshot"))
        let invalid = #"{"role":"tool","toolName":"update_plan","toolStatus":"succeeded","planSnapshot":"invalid"}"#
        let decoded = try JSONDecoder().decode(ChatMessage.self, from: Data(invalid.utf8))
        XCTAssertNil(decoded.planSnapshot)
        XCTAssertTrue(decoded.isSuccessfulPlanUpdate)
    }

    func testLocalAgentNoticeTracksCapabilityAndMode() {
        let local = ModelChoice(provider: .local, id: "model")
        let remote = ModelChoice(provider: .openAI, id: "model")
        let tools = OllamaModelInfo(capabilities: ["tools"], contextLength: nil, parameterSize: nil)
        let plain = OllamaModelInfo(capabilities: ["vision"], contextLength: nil, parameterSize: nil)
        XCTAssertNil(LocalAgentNotice.resolve(choice: remote, chatOnly: false, info: tools))
        XCTAssertNil(LocalAgentNotice.resolve(choice: local, chatOnly: true, info: plain))
        XCTAssertEqual(LocalAgentNotice.resolve(choice: local, chatOnly: false, info: nil), .unknown)
        XCTAssertEqual(LocalAgentNotice.resolve(choice: local, chatOnly: false, info: plain), .unadvertised)
        XCTAssertEqual(LocalAgentNotice.resolve(choice: local, chatOnly: false, info: tools), .advertised)
    }

    func testFileAccessRefusalRequiresDirectRequestAndReply() {
        let refusal = "I cannot access external files or tools."
        XCTAssertTrue(GoalRunReply.missingFileAction(request: "Read example.swift", reply: refusal))
        XCTAssertTrue(GoalRunReply.missingFileAction(request: "Please read the workspace files", reply: "I don’t have access to your workspace."))
        XCTAssertTrue(GoalRunReply.missingFileAction(request: "Read sample.txt", reply: "Please wait for the tool result."))
        XCTAssertFalse(GoalRunReply.missingFileAction(request: "What tools do you have?", reply: refusal))
        XCTAssertFalse(GoalRunReply.missingFileAction(request: "Read this paragraph", reply: refusal))
        XCTAssertFalse(GoalRunReply.missingFileAction(request: "Read file.txt", reply: "Example: " + refusal))
        XCTAssertFalse(GoalRunReply.missingFileAction(request: "Read file.txt", reply: "I cannot access the internet."))
    }

    func testActivePlanSurvivesCompactionAndRestartWithoutFloodingContext() throws {
        var session = Session(title: "Plan", messages: [ChatMessage(role: .user, text: "start"),
            ChatMessage(role: .assistant, text: "planning"), ChatMessage(role: .user, text: "continue")])
        session.plan = (0..<1000).map { PlanStep(title: "Pending \($0)") }
        session.plan.append(PlanStep(title: "Already done", status: .completed))
        session.plan.append(PlanStep(title: "Verify changes", status: .inProgress))
        XCTAssertTrue(session.applyCompaction("History", replacing: session.messages))
        var restored = try JSONDecoder().decode(Session.self, from: JSONEncoder().encode(session))
        let plan = try XCTUnwrap(restored.planContext)
        XCTAssertTrue(plan.contains("[In progress] Verify changes"))
        XCTAssertTrue(plan.contains("1 of 1002 complete"))
        XCTAssertFalse(plan.contains("Already done"))
        XCTAssertLessThan(plan.count, 2400)
        restored.chatOnly = true
        XCTAssertNil(restored.planContext)
    }

    func testTenThousandTurnsAreCoveredWithoutDroppingLatestCorrection() throws {
        let turns = (0..<10_000).map { ChatMessage(role: .assistant, text: "verified-\($0) 👩🏽‍💻") }
        let correction = ChatMessage(role: .user, text: "Keep API v2", attachments: ["spec.pdf"])
        let tail = [ChatMessage(role: .tool, text: "build", toolName: "shell", toolStatus: .failed),
                    ChatMessage(role: .assistant, text: "repair"), ChatMessage(role: .tool, text: "pass")]
        var chat = Session(title: "Long task", messages: turns + [correction] + tail)
        var pages = CompactionPages(chat.messages, characterLimit: 317)
        var text = ""
        while let page = pages.next() {
            XCTAssertLessThanOrEqual(page.count, 317)
            text += page
        }
        let expected = turns.map { "assistant:\n\($0.text)\n\n" }.joined() + "Tool result (shell, failed):\nbuild\n\n"
        XCTAssertEqual(text, expected)
        XCTAssertTrue(chat.applyCompaction("Build initially failed", replacing: chat.messages))
        let restored = try JSONDecoder().decode(Session.self, from: JSONEncoder().encode(chat))
        XCTAssertEqual(Array(restored.messages.dropFirst()), [correction] + tail.suffix(2))
    }

    func testCompactionPageBoundariesAndPriorSummary() {
        let messages = [ChatMessage(role: .system, text: "private"), ChatMessage(role: .assistant, text: "prior summary"),
                        ChatMessage(role: .user, text: "old request", attachments: ["input.pdf"]),
                        ChatMessage(role: .user, text: "new request"), ChatMessage(role: .assistant, text: "recent")]
        let expected = "assistant:\nprior summary\n\nuser:\nold request\nAttachments: input.pdf\n\n"
        for limit in 1...expected.count {
            var pages = CompactionPages(messages, characterLimit: limit)
            var actual = ""
            while let page = pages.next() { actual += page }
            XCTAssertEqual(actual, expected)
        }
    }

    func testRequestBudgetPreservesInstructionsAndBoundsLargeToolResults() throws {
        let budget = ConversationBudget(window: 4096, requestedOutput: 8192)
        XCTAssertEqual(budget.output, 1024)
        let giant = "START" + String(repeating: "a", count: 1_000_000) + "END"
        let instructions = ChatMessage(role: .user, text: "Inspect both failures")
        let turns = [instructions, ChatMessage(role: .tool, text: giant), ChatMessage(role: .tool, text: giant)]
        let request = try budget.request(turns)
        XCTAssertEqual(request[0], instructions)
        for turn in request.dropFirst() {
            XCTAssertTrue(turn.text.hasPrefix("START") && turn.text.hasSuffix("END"))
            XCTAssertTrue(turn.text.contains("shortened"))
        }
        XCTAssertLessThanOrEqual(request.reduce(0) { $0 + TokenEstimator.estimate($1.text) + 4 }, budget.input)
        XCTAssertEqual(turns[1].text, giant)
        XCTAssertThrowsError(try budget.request([ChatMessage(role: .user, text: giant)]))
        XCTAssertEqual(ConversationBudget(window: nil, requestedOutput: 1024).window, 16_384)
    }

    func testBudgetUsesUnusedSpaceFromShortResultsRegardlessOfOrder() throws {
        let budget = ConversationBudget(window: 280, requestedOutput: 20)
        let log = ChatMessage(role: .tool, text: String(repeating: "x", count: 400))
        let ok = ChatMessage(role: .tool, text: "Done")
        let answer = ChatMessage(role: .tool, text: "North", toolName: "ask_user")
        for turns in [[log, ok, answer], [answer, ok, log]] {
            XCTAssertEqual(try budget.request(turns), turns)
        }
        let veryLong = ChatMessage(role: .tool, text: String(repeating: "a", count: 800))
        let clipped = try budget.request([veryLong, ok, answer])
        XCTAssertEqual(clipped[1], ok)
        XCTAssertEqual(clipped[2], answer)
        XCTAssertTrue(clipped[0].text.contains("shortened"))
        XCTAssertLessThanOrEqual(TokenEstimator.estimate(clipped), budget.input)
    }

    func testFileCallMetadataIsBudgetedAndNeverSaved() throws {
        let result = ChatMessage(role: .tool, text: "Saved", toolName: "write_file")
        let write = ToolCall(name: "write_file", arguments: [
            "path": .string("sample.txt"), "old_text": .string("previous"), "content": .string("next")
        ])
        let receipt = try XCTUnwrap(NativeFileReceipt(id: result.id, call: write, failed: false))
        let budget = ConversationBudget(window: 2048, requestedOutput: 256)
        let request = try budget.request([result], receipts: [result.id: receipt])
        XCTAssertEqual(request[0].fileReceipt, receipt)
        XCTAssertNil(result.fileReceipt)
        let data = try JSONEncoder().encode(request)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("previous"))
        XCTAssertNil(try JSONDecoder().decode([ChatMessage].self, from: data)[0].fileReceipt)
        let tight = ConversationBudget(window: 160, requestedOutput: 16)
        XCTAssertEqual(try tight.request([result], receipts: [result.id: receipt]), [result])
        let unknown = ToolCall(name: "shell", arguments: ["command": .string("ls")])
        XCTAssertNil(NativeFileReceipt(id: result.id, call: unknown, failed: false))
        let invalid = ToolCall(name: "write_file", arguments: ["content": .string("partial")])
        XCTAssertNil(NativeFileReceipt(id: result.id, call: invalid, failed: true))
    }

    func testRepeatedCompactionRetainsRecentTurnsAndStaysBounded() throws {
        var chat = Session(title: "Long project", projectPath: "/fixture/project")
        for cycle in 0..<250 {
            chat.messages += [ChatMessage(role: .user, text: "Implement step \(cycle)"),
                              ChatMessage(role: .assistant, text: "Step \(cycle) completed")]
            let snapshot = chat.messages
            XCTAssertTrue(chat.applyCompaction("Goal: finish project. Steps through \(cycle) verified.", replacing: snapshot))
            XCTAssertEqual(chat.messages.count, 3)
            XCTAssertEqual(chat.compactionAnchor, "Implement step 0")
            XCTAssertEqual(chat.messages.last?.text, "Step \(cycle) completed")
            XCTAssertEqual(chat.messages[1].text, "Implement step \(cycle)")
            chat = try JSONDecoder().decode(Session.self, from: JSONEncoder().encode(chat))
        }
    }

    func testCompactionRejectsStaleOrEmptySummaries() {
        var chat = Session(title: "Concurrent changes", messages: [ChatMessage(role: .user, text: "Original")])
        let snapshot = chat.messages
        chat.messages.append(ChatMessage(role: .user, text: "A newer turn"))
        XCTAssertFalse(chat.applyCompaction("Stale summary", replacing: snapshot))
        XCTAssertEqual(chat.messages.count, 2)
        XCTAssertFalse(chat.applyCompaction(" \n ", replacing: chat.messages))
        XCTAssertEqual(chat.messages.last?.text, "A newer turn")
    }

    func testCompactionAfterReorderingTargetsTheOriginalConversation() {
        var chats = [Session(title: "Original", messages: [ChatMessage(role: .user, text: "One"),
            ChatMessage(role: .assistant, text: "Two"), ChatMessage(role: .user, text: "Three")])]
        let id = chats[0].id, snapshot = chats[0].messages
        chats.insert(Session(title: "New chat"), at: 0)
        let index = chats.firstIndex(where: { $0.id == id })!
        XCTAssertTrue(chats[index].applyCompaction("Original goal", replacing: snapshot))
        XCTAssertTrue(chats[0].messages.isEmpty)
        XCTAssertEqual(chats[1].messages.first?.model, "Context summary")
    }

    func testRetryPolicyHonorsShortRateLimitAndRejectsPermanentFailures() throws {
        let url = try XCTUnwrap(URL(string: "https://fixture.invalid"))
        func failure(_ status: Int, retryAfter: String? = nil) throws -> ProviderHTTPFailure {
            let response = try XCTUnwrap(HTTPURLResponse(
                url: url, statusCode: status, httpVersion: nil,
                headerFields: retryAfter.map { ["Retry-After": $0] }
            ))
            return ProviderHTTPFailure(response, detail: "fixture")
        }
        XCTAssertEqual(ProviderRetry.delay(for: try failure(429, retryAfter: "7"), attempt: 0), 7)
        XCTAssertNil(ProviderRetry.delay(for: try failure(429, retryAfter: "120"), attempt: 0))
        XCTAssertNil(ProviderRetry.delay(for: try failure(401), attempt: 0))
        XCTAssertEqual(ProviderRetry.delay(for: URLError(.networkConnectionLost), attempt: 1), 3)
        XCTAssertNil(ProviderRetry.delay(for: URLError(.cancelled), attempt: 0))
    }

    func testStoppingKeepsPartialOutputAndClearsStreamingState() {
        var chat = Session(title: "Stop", messages: [ChatMessage(role: .assistant, text: "Partial result", isStreaming: true)])
        chat.stopStreaming()
        XCTAssertEqual(chat.messages.last?.text, "Partial result")
        XCTAssertFalse(chat.messages.last!.isStreaming)
        chat.messages.append(ChatMessage(role: .assistant, text: "", isStreaming: true))
        chat.stopStreaming()
        XCTAssertEqual(chat.messages.last?.text, "Stopped.")
        XCTAssertFalse(chat.messages.last!.isStreaming)
    }

    @MainActor
    func testGoalsAndMemorySurviveManyRestartsAndElapsedDays() throws {
        let fixture = try TestWorkspace(); defer { fixture.remove() }
        let file = fixture.root.appendingPathComponent("new-parent/memory.json")
        var store = MemoryStore(fileURL: file)
        let goal = try XCTUnwrap(store.add(kind: .goal, text: "Finish and verify the project"))
        var aged = goal
        aged.createdAt = Date().addingTimeInterval(-3 * 86_400)
        store.update(aged)
        _ = store.add(kind: .memory, text: "Use focused regression tests")
        for _ in 0..<100 {
            store = MemoryStore(fileURL: file)
            XCTAssertEqual(store.activeGoals.first?.id, goal.id)
            XCTAssertTrue(store.contextSection?.contains("Finish and verify the project") == true)
        }
        store.setGoalStatus(goal, .completed)
        let restored = MemoryStore(fileURL: file)
        XCTAssertTrue(restored.activeGoals.isEmpty)
        XCTAssertFalse(restored.contextSection?.contains("Finish and verify the project") == true)
        XCTAssertTrue(restored.contextSection?.contains("Use focused regression tests") == true)
    }
}

@MainActor
final class DelegationTests: XCTestCase {
    private func context(_ workspace: TestWorkspace) -> ToolContext {
        ToolContext(workspace: workspace.root.path, sandbox: .readOnly, network: false,
                    enabledShell: false, enabledFileEdits: true, enabledComputerUse: false,
                    enabledWeb: false, enabledBrowser: false, enabledPlan: false,
                    skills: [], mcpTools: [], readOnly: true)
    }

    func testFanOutDependenciesBlockOnlyAffectedTasksAndRejectCycles() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        let tasks = [
            FanOutTask(label: "start", task: "first"),
            FanOutTask(label: "failed", task: "second", after: [1]),
            FanOutTask(label: "skipped", task: "third", after: [1, 2]),
            FanOutTask(label: "separate", task: "fourth", after: [1]),
        ]
        var called = [String]()
        func run(_ batch: [FanOutTask]) async -> FanOutOutcome {
            await FanOutEngine(tasks: batch, maxConcurrency: 3, maxSteps: 1,
                               context: context(fixture), projectInstructions: nil) { messages in
                let task = messages[1].text
                called.append(task)
                XCTAssertFalse(messages.contains { $0.text.contains("private report") })
                if task == "second" { throw ToolError.message("offline") }
                return ("private report", TokenUsage(prompt: 1, completion: 3, estimated: false))
            }.run()
        }
        for invalid in [[0], [-1], [2], [1, 1]] {
            var bad = tasks
            bad[1].after = invalid
            let result = await run(bad)
            XCTAssertNotNil(result.validationError)
            XCTAssertTrue(called.isEmpty)
        }
        let result = await run(tasks)
        XCTAssertEqual(result.results.map(\.status), [.succeeded, .failed, .cancelled, .succeeded])
        XCTAssertEqual(called.first, "first")
        XCTAssertEqual(called.count, 3)
        XCTAssertFalse(called.contains("third"))
    }

    func testFanOutCancellationPreservesRunningAndQueuedTaskIdentities() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        let tasks = ["running", "queued"].map { FanOutTask(label: $0, task: $0) }
        let (started, signal) = AsyncStream<Void>.makeStream()
        let engine = FanOutEngine(tasks: tasks, maxConcurrency: 1, maxSteps: 1,
                                  context: context(fixture), projectInstructions: nil) { messages in
            XCTAssertEqual(messages[1].text, "running")
            signal.yield(())
            try await Task.sleep(for: .seconds(5))
            throw ToolError.message("Expected cancellation")
        }
        let run = Task { await engine.run() }
        for await _ in started { break }
        run.cancel()
        let outcome = await run.value
        XCTAssertEqual(outcome.results.map(\.id), tasks.map(\.id))
        XCTAssertEqual(outcome.results.map(\.status), [.cancelled, .cancelled])
        XCTAssertEqual(outcome.toolResult.status, .failed)
        XCTAssertTrue(outcome.report.contains("Cancelled before starting."))
    }

    func testFanOutKeepsLateFailuresAfterVerboseReports() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        let tasks = ["verbose", "failed"].map { FanOutTask(label: $0, task: $0) }
        let engine = FanOutEngine(tasks: tasks, maxConcurrency: 2, maxSteps: 1,
                                  context: context(fixture), projectInstructions: nil) { messages in
            XCTAssertFalse(messages[0].text.contains("You may delegate"))
            if messages[1].text == "failed" { throw ToolError.message("Provider unavailable") }
            return (String(repeating: "finding ", count: 10_000), TokenUsage(prompt: 1, completion: 1, estimated: false))
        }
        let outcome = await engine.run()
        XCTAssertEqual(outcome.succeeded, 1)
        XCTAssertEqual(outcome.toolResult.status, .failed)
        XCTAssertLessThanOrEqual(outcome.report.count, 30_000)
        XCTAssertTrue(outcome.report.contains("finding"))
        XCTAssertTrue(outcome.report.contains("Provider unavailable"))
    }

    func testCancellationDuringFinalNestedCallOverridesStepLimit() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        var permissions = context(fixture)
        permissions.allowNestedAgents = true
        let engine = SubagentEngine(label: "Parent", task: "Delegate", maxSteps: 1,
                                     context: permissions, projectInstructions: nil,
                                     nestedRunner: { _, _ in
            withUnsafeCurrentTask { $0?.cancel() }
            return .fail("Cancelled")
        }) { _ in
            ("```tool\n{\"name\":\"subagent\",\"arguments\":{\"task\":\"Read\"}}\n```", TokenUsage(prompt: 1, completion: 1, estimated: false))
        }
        do {
            _ = try await Task { try await engine.run() }.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
    }
}

extension DelegationTests {
    func testExcessiveFanOutRejectedBeforeSpendingTokens() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        let tasks = (0..<33).map { FanOutTask(label: "Task", task: "Read \($0)") }
        let engine = FanOutEngine(tasks: tasks, maxConcurrency: 3, maxSteps: 1,
                                  context: context(fixture), projectInstructions: nil) { _ in
            XCTFail("Invalid batches must not contact a provider")
            throw CancellationError()
        }
        let result = await engine.run()
        XCTAssertEqual(result.toolResult.status, .failed)
        XCTAssertTrue(result.report.contains("32 tasks"))
    }

    func testApprovalReviewerRequiresCompleteConsistentEvidenceForAllow() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        let allow = #"{"verdict":"allow","summary":"Reads only","reasons":["No writes"],"risk":"low"}"#
        let call = ToolCall(name: "shell", arguments: ["command": .string("pwd")])
        func check(_ response: String, diff: String? = nil) async throws -> ApprovalReview {
            let reviewer = ApprovalReviewer(model: "fixture", maxSteps: 1, context: context(fixture),
                                            projectInstructions: "project fixture") { messages in
                XCTAssertFalse(messages[0].text.contains("project fixture"))
                XCTAssertTrue(messages[1].text.contains("project fixture"))
                return (response, TokenUsage(prompt: 1, completion: 1, estimated: false))
            }
            return try await reviewer.review(call: call, diff: diff, userRequest: "Show working directory")
        }
        let valid = try await check(allow)
        XCTAssertEqual(valid.verdict, .allow)
        let inconsistent = allow.replacingOccurrences(of: #""low""#, with: #""high""#)
        for malformed in [#"{"verdict":"allow"}"#, "Example: " + allow, inconsistent] {
            let incomplete = try await check(malformed)
            XCTAssertTrue(incomplete.failed)
            XCTAssertEqual(incomplete.verdict, .caution)
        }
        let truncated = try await check(allow, diff: String(repeating: "x", count: 20_001))
        XCTAssertEqual(truncated.verdict, .caution)
        XCTAssertTrue(truncated.failed)
    }
}

extension DelegationTests {
    func testSpecialistSelectionRequiresPersonalRoutingAndAvailableModel() throws {
        let project = try TestWorkspace(), personal = try TestWorkspace()
        defer { project.remove(); personal.remove() }
        let profile = #"{"name":"audit","description":"Audit files","instructions":"Find gaps","tools":["read_file"],"provider":"openAI","model":"alternate"}"#
        try project.write(".talos/agents.json", "[\(profile)]")
        let disallowed = SpecialistCatalog.load(in: project.root, userDirectory: nil)
        XCTAssertThrowsError(try disallowed.resolve("audit"))
        XCTAssertNil(try disallowed.resolve(nil))
        try personal.write("agents.json", "[\(profile)]")
        let catalog = SpecialistCatalog.load(in: project.root, userDirectory: personal.root)
        let agent = try XCTUnwrap(catalog.resolve("audit"))
        let parent = ModelChoice(provider: .local, id: "parent")
        let other = ModelChoice(provider: .openAI, id: "alternate")
        XCTAssertTrue(catalog.prompt.contains("Audit files"))
        XCTAssertFalse(catalog.prompt.contains("Find gaps"))
        XCTAssertEqual(try agent.choice(parent: parent, available: [parent, other]), other)
        XCTAssertThrowsError(try agent.choice(parent: parent, available: [parent]))
        XCTAssertThrowsError(try catalog.resolve("missing"))
    }

    func testSpecialistFanOutEnforcesToolScopeAndWorkspace() async throws {
        let project = try TestWorkspace(), outside = try TestWorkspace()
        defer { project.remove(); outside.remove() }
        try project.write(".talos/agents.json", #"[{"name":"audit","description":"Audit","instructions":"Verify facts","tools":["read_file","web_search"]}]"#)
        try project.write("inside", "visible")
        try outside.write("external", "private")
        try FileManager.default.createSymbolicLink(at: project.root.appendingPathComponent("escape"),
                                                  withDestinationURL: outside.root.appendingPathComponent("external"))
        let catalog = SpecialistCatalog.load(in: project.root, userDirectory: nil)
        let agent = try XCTUnwrap(catalog.resolve("audit"))
        let parent = ModelChoice(provider: .local, id: "parent")
        XCTAssertEqual(try agent.choice(parent: parent, available: [parent]), parent)
        let task = FanOutTask(label: "inspect", task: "Check evidence", specialist: agent)
        let calls = [("read_file", "inside"), ("read_file", "escape"), ("list_files", "."), ("web_search", ".")]
        var round = 0
        let engine = FanOutEngine(tasks: [task], maxConcurrency: 1, maxSteps: 5,
                                  context: context(project), projectInstructions: nil,
                                  specialistComplete: { specialist, messages in
            XCTAssertEqual(specialist.name, "audit")
            XCTAssertTrue(messages[0].text.contains("Verify facts"))
            XCTAssertTrue(messages[0].text.contains("- read_file:"))
            XCTAssertFalse(messages[0].text.contains("- list_files:"))
            XCTAssertFalse(messages[0].text.contains("- web_search:"))
            if round == 1 { XCTAssertTrue(messages.last!.text.contains("visible")) }
            if round >= 2 { XCTAssertEqual(messages.last?.toolStatus, .denied) }
            let usage = TokenUsage(prompt: 1, completion: 1, estimated: false)
            guard round < calls.count else { return ("Checked.", usage) }
            let (tool, path) = calls[round]
            round += 1
            let json = #"{"name":"\#(tool)","arguments":{"path":"\#(path)"}}"#
            return ("```tool\n" + json + "\n```", usage)
        }) { _ in
            XCTFail("Specialist must use its own completion provider")
            throw CancellationError()
        }
        let result = await engine.run()
        XCTAssertEqual(result.succeeded, 1, result.report)
        XCTAssertEqual(round, calls.count)
        XCTAssertFalse(result.report.contains("private"))
    }

    func testSpecialistDiscoveryRejectsSymlinkAndUnknownTools() throws {
        let project = try TestWorkspace()
        defer { project.remove() }
        try project.write(".talos/agents.json", #"[{"name":"audit","description":"Audit","instructions":"Find gaps","tools":["shell"]}]"#)
        XCTAssertThrowsError(try SpecialistCatalog.load(in: project.root, userDirectory: nil).resolve("audit"))
        let location = project.root.appendingPathComponent(".talos/agents.json")
        try FileManager.default.removeItem(at: location)
        try project.write("profiles", #"[{"name":"audit","description":"Audit","instructions":"Find gaps","tools":[]}]"#)
        try FileManager.default.createSymbolicLink(at: location, withDestinationURL: project.root.appendingPathComponent("profiles"))
        XCTAssertThrowsError(try SpecialistCatalog.load(in: project.root, userDirectory: nil).resolve("audit"))
    }
}

extension DelegationTests {
    func testReadOnlyAgentCannotReadDisabledFilesOrOutsideWorkspace() async throws {
        let project = try TestWorkspace(), outside = try TestWorkspace()
        defer { project.remove(); outside.remove() }
        try project.write("hidden", "confidential")
        try outside.write("hidden", "confidential")
        for enabled in [false, true] {
            let scope = ToolContext(workspace: project.root.path, sandbox: .readOnly, network: false,
                                    enabledShell: false, enabledFileEdits: enabled, enabledComputerUse: false,
                                    enabledWeb: false, enabledBrowser: false, enabledPlan: false,
                                    skills: [], mcpTools: [], readOnly: true)
            let path = enabled ? outside.root.appendingPathComponent("hidden").path : "hidden"
            let engine = SubagentEngine(label: "read-only", task: "Inspect", maxSteps: 2,
                                         context: scope, projectInstructions: nil) { history in
                let usage = TokenUsage(prompt: 1, completion: 1, estimated: false)
                if history.last?.role == .tool {
                    XCTAssertEqual(history.last?.toolStatus, .denied)
                    XCTAssertFalse(history.last!.text.contains("confidential"))
                    return ("Blocked.", usage)
                }
                let json = #"{"name":"read_file","arguments":{"path":"\#(path)"}}"#
                return ("```tool\n" + json + "\n```", usage)
            }
            let outcome = try await engine.run()
            XCTAssertEqual(outcome.summary, "Blocked.")
        }
    }
}

@MainActor
final class RunCoordinationTests: XCTestCase {
    func testWorkspaceOverlapUsesPhysicalPaths() throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        let root = fixture.root
        try fixture.write("app/src/test", "")
        try fixture.write("app2/src/test", "")
        let app = root.appendingPathComponent("app")
        let src = app.appendingPathComponent("src")
        let alias = root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: src)
        XCTAssertTrue(ActiveChatRun.overlaps(app, alias))
        XCTAssertTrue(ActiveChatRun.overlaps(alias, app))
        XCTAssertTrue(ActiveChatRun.overlaps(src, src))
        XCTAssertFalse(ActiveChatRun.overlaps(app, root.appendingPathComponent("app2")))
    }

    func testCancelledInteractionWaiterCannotDisplaceCurrentOrNextOwner() async {
        let gate = InteractionGate()
        let first = UUID(), second = UUID(), third = UUID()
        let acquired = await gate.acquire(first)
        XCTAssertTrue(acquired)
        let cancelled = Task { await gate.acquire(second) }
        await Task.yield()
        let next = Task { await gate.acquire(third) }
        cancelled.cancel()
        let entered = await cancelled.value
        XCTAssertFalse(entered)
        gate.release(second)
        XCTAssertEqual(gate.owner, first)
        gate.release(first)
        let advanced = await next.value
        XCTAssertTrue(advanced)
        XCTAssertEqual(gate.owner, third)
        gate.release(third)
        XCTAssertNil(gate.owner)
    }

    func testStopFindsStreamingReplyBeforeCommandOutput() {
        var session = Session(title: "Fixture")
        session.messages = [ChatMessage(role: .assistant, text: "partial", isStreaming: true),
                            ChatMessage(role: .assistant, text: "Status", model: "Command")]
        session.stopStreaming()
        XCTAssertEqual(session.messages.map(\.text), ["partial", "Status"])
        XCTAssertFalse(session.messages.contains(where: \.isStreaming))
    }
}

extension LongRunningStateTests {
    @MainActor
    func testMemoryStoreProtectsUnreadableDataAndOnlyPublishesDurableChanges() throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        let file = fixture.root.appendingPathComponent("memory.json")
        try fixture.write("memory.json", "invalid json")
        let store = MemoryStore(fileURL: file)
        XCTAssertNotNil(store.storageError)
        XCTAssertNil(store.add(kind: .memory, text: "test"))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "invalid json")
        try fixture.write("memory.json", "[]")
        store.reload()
        XCTAssertNil(store.storageError)
        let goal = try XCTUnwrap(store.add(kind: .goal, text: "test"))
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        XCTAssertFalse(store.setGoalStatus(goal, .completed))
        XCTAssertFalse(store.remove(goal))
        XCTAssertNotNil(store.storageError)
        XCTAssertEqual(store.activeGoals.map(\.id), [goal.id])
    }
}

extension LongRunningStateTests {
    func testManagedRestrictionsReplacePermissiveValuesAndExplicitlyClearLists() throws {
        let hook = HookDefinition(name: "fixture", event: .preToolUse, command: "true")
        let base = ManagedPolicy(
            version: 1, name: "Base", message: "Local", provider: .openAI, model: "prior", reasoning: "high",
            sandbox: .fullAccess, approval: .never, network: true, enableShell: true, enableFileEdits: true,
            enableComputerUse: true, enableWeb: true, enableBrowser: true, enablePlan: true,
            autoReview: true, maxToolSteps: 10, hooks: [hook], mcpServers: [MCPServerConfig(name: "fixture")]
        )
        let override = ManagedPolicy(
            version: 2, name: "Offline", message: "Managed", provider: .local, model: "sample", reasoning: "low",
            sandbox: .readOnly, approval: .onRequest, network: false, enableShell: false, enableFileEdits: false,
            enableComputerUse: false, enableWeb: false, enableBrowser: false, enablePlan: false,
            autoReview: false, maxToolSteps: 1, hooks: [], mcpServers: []
        )
        let data = try JSONEncoder().encode(override)
        let merged = try JSONDecoder().decode(ManagedPolicy.self, from: data).merged(over: base)
        XCTAssertEqual(merged, override)
        XCTAssertEqual(merged.title, "Offline")
        XCTAssertEqual(merged.lockedSummary.count, 16)
        XCTAssertTrue(merged.isModelLocked && merged.isReasoningLocked && merged.isHooksLocked && merged.isMCPLocked)
        XCTAssertTrue(merged.allows(choice: ModelChoice(provider: .local, id: "sample")))
        XCTAssertFalse(merged.allows(choice: ModelChoice(provider: .openAI, id: "sample")))
        XCTAssertFalse(merged.allows(choice: ModelChoice(provider: .local, id: "prior")))
        XCTAssertEqual(merged.enforcedReasoning("high"), "low")
        XCTAssertEqual(base.hooks, [hook])
        XCTAssertEqual(base.mcpServers?.count, 1)
    }

    func testPartialPolicyRetainsOmittedControlsAndDoesNotInventLocks() throws {
        let initial = ManagedPolicy(name: "  ", network: false, enableShell: false, maxToolSteps: 3)
        XCTAssertEqual(initial.title, "Managed policy")
        XCTAssertEqual(initial.merged(over: nil), initial)
        let json = Data(#"{"enableBrowser":false}"#.utf8)
        let merged = try JSONDecoder().decode(ManagedPolicy.self, from: json).merged(over: initial)
        XCTAssertEqual(merged, ManagedPolicy(name: "  ", network: false, enableShell: false,
                                             enableBrowser: false, maxToolSteps: 3))
        XCTAssertFalse(merged.isModelLocked || merged.isReasoningLocked || merged.isHooksLocked || merged.isMCPLocked)
        XCTAssertTrue(merged.allows(choice: ModelChoice(provider: .local, id: "fixture")))
        XCTAssertEqual(merged.enforcedReasoning("high"), "high")
        XCTAssertNil(merged.enforcedReasoning(nil))
        XCTAssertThrowsError(try JSONDecoder().decode(ManagedPolicy.self, from: Data(#"{"network":"false"}"#.utf8)))
    }

    func testMalformedSignedPolicyCannotFallBackToUnsignedFields() throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        let url = fixture.root.appendingPathComponent("policy.json")
        for json in [#"{"payload":"AA==","network":true}"#,
                     #"{"signature":"AA==","approval":"never"}"#,
                     #"{"payload":null,"signature":false,"sandbox":"fullAccess"}"#] {
            try fixture.write("policy.json", json)
            let result = ManagedPolicyLoader.load(url: url)
            XCTAssertNil(result.policy)
            XCTAssertNotNil(result.error)
        }
        try fixture.write("policy.json", #"{"network":false}"#)
        let local = ManagedPolicyLoader.load(url: url)
        XCTAssertEqual(local.policy?.network, false)
        XCTAssertFalse(local.verifiedSignature)
    }
}

extension LongRunningStateTests {
    func testPromptRecallUsesOnlyUserTextAndPreservesMultilineDraft() {
        let first = ChatMessage(role: .user, text: "first")
        let latest = ChatMessage(role: .user, text: "second\nline", attachments: ["/fixture/attachment"])
        let messages = [first, ChatMessage(role: .assistant, text: "reply"), latest,
                        ChatMessage(role: .tool, text: "receipt"), ChatMessage(role: .user, text: "  \n")]
        var history = ComposerPromptHistory()
        let draft = "  unfinished\nwork  "
        XCTAssertNil(history.move(.next, draft: draft, messages: messages))
        XCTAssertEqual(history.move(.previous, draft: draft, messages: messages), latest.text)
        XCTAssertEqual(history.unsentDraft(replacing: latest.text), draft)
        XCTAssertNil(history.unsentDraft(replacing: "edited"))
        XCTAssertEqual(history.move(.previous, draft: "edited", messages: messages), first.text)
        XCTAssertNil(history.move(.previous, draft: first.text, messages: messages))
        XCTAssertEqual(history.move(.next, draft: first.text, messages: messages), "edited")
        XCTAssertEqual(history.move(.next, draft: "edited", messages: messages), draft)
        XCTAssertNil(history.move(.next, draft: draft, messages: messages))
        XCTAssertEqual(history.move(.previous, draft: "", messages: messages), latest.text)
        XCTAssertEqual(history.move(.next, draft: latest.text, messages: messages), "")
    }

    func testPromptHistoryTracksDuplicateTurnsAndRestoresDraftIfHistoryChanges() {
        var history = ComposerPromptHistory()
        let messages = [ChatMessage(role: .user, text: "same"), ChatMessage(role: .user, text: "same")]
        XCTAssertNil(history.move(.previous, draft: "draft", messages: []))
        XCTAssertEqual(history.move(.previous, draft: "draft", messages: messages), "same")
        XCTAssertEqual(history.move(.previous, draft: "same", messages: messages), "same")
        XCTAssertNil(history.move(.previous, draft: "same", messages: messages))
        XCTAssertEqual(history.move(.next, draft: "same", messages: []), "draft")
    }
}

extension LongRunningStateTests {
    func testChatShortcutsUseSidebarOrderAndRecentActivityAcrossProjects() {
        let projects = [Project(path: "/a", name: "Alpha"), Project(path: "/b", name: "Beta")]
        func chat(_ title: String, _ path: String, _ time: Double) -> Session {
            Session(title: title, projectPath: path, updatedAt: Date(timeIntervalSince1970: time))
        }
        var pin = chat("pinned", "/b", 2)
        pin.isPinned = true
        var archived = chat("archived", "/a", 20)
        archived.archived = true
        let older = (3...8).map { chat(String($0), "/a", Double($0)) }
        let beta = chat("latest", "/b", 10)
        let other = chat("other", "/unknown", 9)
        let sessions = older + [beta, other, pin, archived]
        let menu = SidebarChats(sessions: sessions, projects: projects, search: "", showArchived: true,
                                expanded: ["/a"], showingAll: []).navigation
        XCTAssertEqual(menu.visible.map(\.title), ["pinned", "8", "7", "6", "5", "4", "other", "archived"])
        XCTAssertEqual(menu.recent.map(\.title), ["latest", "other", "8", "7", "6", "5"])
        XCTAssertEqual(menu.adjacent(to: archived.id, forward: true), pin.id)
        XCTAssertEqual(menu.adjacent(to: pin.id, forward: false), archived.id)
        XCTAssertEqual(menu.adjacent(to: beta.id, forward: true), pin.id)
        XCTAssertEqual(menu.adjacent(to: nil, forward: false), archived.id)

        let expanded = SidebarChats(sessions: sessions, projects: projects, search: "", showArchived: false,
                                    expanded: ["/a", "/b"], showingAll: ["/a"]).navigation
        XCTAssertEqual(expanded.visible.map(\.title), ["pinned", "8", "7", "6", "5", "4", "3", "latest", "other"])
        let search = SidebarChats(sessions: sessions, projects: projects, search: "alpha", showArchived: false,
                                  expanded: [], showingAll: []).navigation
        XCTAssertEqual(search.visible.map(\.title), ["8", "7", "6", "5", "4", "3"])
        let empty = SidebarChats(sessions: sessions, projects: projects, search: "missing", showArchived: true,
                                 expanded: [], showingAll: []).navigation
        XCTAssertNil(empty.adjacent(to: nil, forward: true))
        XCTAssertTrue(empty.recent.isEmpty)
    }
}
