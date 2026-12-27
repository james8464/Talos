import XCTest
import TalosToolParser

@MainActor
final class AgentLoopTests: XCTestCase {
    private let usage = TokenUsage(prompt: 6, completion: 2, estimated: false)

    private func context(in root: URL, readOnly: Bool = false) -> ToolContext {
        ToolContext(workspace: root.path, sandbox: readOnly ? .readOnly : .workspaceWrite,
                    network: false, enabledShell: false, enabledFileEdits: true,
                    enabledComputerUse: false, enabledWeb: false, enabledBrowser: false,
                    enabledPlan: false, skills: [], mcpTools: [], readOnly: readOnly)
    }

    func testRepeatedMissingFileStopsBeforeStepBudget() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        var rounds = 0
        let engine = SubagentEngine(label: "Fixture", task: "Read a missing file", maxSteps: 32,
                                    context: context(in: fixture.root), projectInstructions: nil) { _ in
            rounds += 1
            return ("\n```tool\n{\"name\":\"read_file\",\"arguments\":{\"path\":\"missing.txt\"}}\n```", self.usage)
        }
        do {
            _ = try await engine.run()
            XCTFail("Repeated failure should stop execution")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains(RunCheckpoint.PauseReason.repeatedFailure.message))
        }
        XCTAssertEqual(rounds, 3)
    }

    func testInvalidOrFailedPrerequisiteNeverRunsDependentWrite() async throws {
        for first in ["{", #"{"name":"read_file","arguments":{"path":"missing.txt"}}"#] {
            let fixture = try TestWorkspace()
            defer { fixture.remove() }
            let target = fixture.root.appendingPathComponent("unexpected.txt")
            let batch = """
            ```tool
            \(first)
            ```
            ```tool
            {"name":"write_file","arguments":{"path":"unexpected.txt","content":"unexpected"}}
            ```
            """
            var round = 0
            let engine = SubagentEngine(label: "Fixture", task: "Check dependencies", maxSteps: 3,
                                        context: context(in: fixture.root), projectInstructions: nil) { history in
                round += 1
                if round == 1 { return (batch, self.usage) }
                XCTAssertEqual(history.last?.toolName, "tool_batch")
                XCTAssertEqual(history.last?.toolStatus, .failed)
                return ("Stopped.", self.usage)
            }
            _ = try await engine.run()
            XCTAssertEqual(round, 2)
            XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        }
    }

    func testScriptedAgentRepairsCallWritesAndVerifiesFile() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        let target = fixture.root.appendingPathComponent("answer.txt")
        let task = "Write 42 to answer.txt, then read it back."
        var round = 0

        let engine = SubagentEngine(label: "Fixture", task: task, maxSteps: 5,
                                    context: context(in: fixture.root), projectInstructions: nil) { messages in
            round += 1
            XCTAssertEqual(messages[1].text, task)
            switch round {
            case 1:
                return ("Trying.\n```tool\n{\"name\":", self.usage)
            case 2:
                XCTAssertEqual(messages.last?.toolName, "tool_batch")
                XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
                return ("\n```tool\n{\"name\":\"write_file\",\"arguments\":{\"path\":\"answer.txt\",\"content\":\"42\"}}\n```", self.usage)
            case 3:
                XCTAssertEqual(messages.last?.toolStatus, .succeeded)
                return ("\n```tool\n{\"name\":\"read_file\",\"arguments\":{\"path\":\"answer.txt\"}}\n```", self.usage)
            default:
                XCTAssertEqual(messages.last?.toolStatus, .succeeded)
                XCTAssertTrue(messages.last?.text.contains("42") == true)
                return ("Wrote and verified 42.", self.usage)
            }
        }

        let result = try await engine.run()
        XCTAssertEqual(round, 4)
        XCTAssertFalse(result.hitStepLimit)
        XCTAssertEqual(result.usage.total, 32)
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "42")
    }

    func testSubagentStopsRepeatedUnchangedReads() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        try fixture.write("large.txt", "unchanged")
        let read = "\n```tool\n{\"name\":\"read_file\",\"arguments\":{\"path\":\"large.txt\"}}\n```"
        var rounds = 0
        let engine = SubagentEngine(label: "Fixture", task: "Inspect the fixture", maxSteps: 24,
                                    context: context(in: fixture.root), projectInstructions: nil) { _ in
            rounds += 1
            return (read, self.usage)
        }
        do {
            _ = try await engine.run()
            XCTFail("An unchanged read cycle should stop early.")
        } catch {
            XCTAssertEqual(error.localizedDescription, RunCheckpoint.PauseReason.unchangedReads.message)
        }
        XCTAssertEqual(rounds, 3)
    }

    func testLargeToolResultsStayBoundedAndKeepGoal() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        for i in 1...23 {
            try fixture.write("large-\(i).txt", "Page \(i) " + String(repeating: "0123456789", count: 500) + "END")
        }
        let goal = "Read each file and preserve this exact goal."
        let read = "\n```tool\n{\"name\":\"read_file\",\"arguments\":{\"path\":\"large.txt\"}}\n```"
        var round = 0
        let engine = SubagentEngine(label: "Fixture", task: goal, maxSteps: 24,
                                    context: context(in: fixture.root), projectInstructions: nil,
                                    historyCharacterBudget: 2_048) { messages in
            round += 1
            XCTAssertEqual(messages[1].text, goal)
            XCTAssertLessThanOrEqual(messages.dropFirst(2).reduce(0) { $0 + $1.text.count }, 2_700)
            if round > 5 {
                XCTAssertTrue(messages.contains { $0.text.contains("Earlier tool outcomes") })
                XCTAssertTrue(messages.last?.text.hasSuffix("END") == true)
            }
            return (round == 24 ? "Verified." : read.replacingOccurrences(of: "large.txt", with: "large-\(round).txt"), self.usage)
        }
        let result = try await engine.run()
        XCTAssertEqual(result.steps.count, 23)
        XCTAssertFalse(result.hitStepLimit)
    }

    private func implementationRepository(in fixture: TestWorkspace) throws -> TestWorkspace {
        let repo = try TestWorkspace(root: fixture.root.appendingPathComponent("repository"))
        _ = try repo.git(["init", "-b", "main"])
        _ = try repo.git(["config", "user.name", "Talos Validation"])
        _ = try repo.git(["config", "user.email", "validation@example.invalid"])
        try repo.write("answer.txt", "baseline")
        _ = try repo.git(["add", "."])
        _ = try repo.git(["commit", "-m", "Fixture"])
        return repo
    }

    func testParallelEditingUsesSeparateWorktreesAndLeavesRootUntouched() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        let repo = try implementationRepository(in: fixture)
        let tasks = ["first", "second"]
        var prepared: [String] = []
        let engine = LocalImplementationEngine(
            root: repo.root, tasks: tasks, instructions: { _ in nil },
            onPrepared: { prepared.append($0.path) }
        ) { messages in
            if messages.last?.toolName == "write_file" {
                XCTAssertEqual(messages.last?.toolStatus, .succeeded)
                return ("Edited file.", self.usage)
            }
            let task = messages[1].text
            let fence = "```"
            let payload = #"{"name":"write_file","arguments":{"path":"answer.txt","content":"\#(task)"}}"#
            return (fence + "tool\n" + payload + "\n" + fence, self.usage)
        }
        let outcomes = try await engine.run()
        XCTAssertEqual(Set(prepared).count, 2)
        XCTAssertTrue(outcomes.allSatisfy(\.succeeded))
        XCTAssertEqual(outcomes.map(\.task), tasks)
        XCTAssertEqual(try String(contentsOf: repo.root.appendingPathComponent("answer.txt"), encoding: .utf8), "baseline")
        for outcome in outcomes {
            let worktree = try XCTUnwrap(outcome.worktree)
            let file = URL(fileURLWithPath: worktree.path).appendingPathComponent("answer.txt")
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), outcome.task)
        }
    }

    func testParallelImplementationRequiresSuccessfulEditsAndVisibleChanges() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        let repo = try implementationRepository(in: fixture)
        let tasks = ["prose", "failed", "unchanged"]
        let engine = LocalImplementationEngine(
            root: repo.root, tasks: tasks, instructions: { _ in nil },
            onPrepared: { _ in }, enabledSemanticIndex: false
        ) { messages in
            XCTAssertFalse(messages[0].text.contains("- search_codebase:"))
            let task = messages[1].text
            if task == "prose" || messages.last?.role == .tool { return ("All done.", self.usage) }
            let filename = task == "failed" ? "../answer.txt" : "answer.txt"
            let json = #"{"name":"write_file","arguments":{"path":"\#(filename)","content":"baseline"}}"#
            return ("```tool\n" + json + "\n```", self.usage)
        }
        let results = try await engine.run()
        XCTAssertEqual(results.map(\.task), tasks)
        XCTAssertTrue(results.allSatisfy { !$0.succeeded && $0.worktree != nil })
        XCTAssertTrue(results.first(where: { $0.task == "failed" })?.summary.contains("write_file: failed") == true)
        XCTAssertTrue(results.first(where: { $0.task == "unchanged" })?.summary.contains("Git did not confirm") == true)
    }

    func testParallelImplementationRechecksPermissionAfterCompletionAndBetweenTools() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        let repo = try implementationRepository(in: fixture)
        for revokeDuringCompletion in [true, false] {
            var allowed = true
            var folder: URL?
            let engine = LocalImplementationEngine(
                root: repo.root, tasks: ["update"], instructions: { _ in nil },
                onPrepared: { folder = URL(fileURLWithPath: $0.path) }, enabledSemanticIndex: true,
                isCurrent: {
                    guard let folder else { return allowed }
                    return allowed && !FileManager.default.fileExists(atPath: folder.appendingPathComponent("first").path)
                }
            ) { messages in
                XCTAssertTrue(messages[0].text.contains("- search_codebase:"))
                allowed = !revokeDuringCompletion
                return (["first", "second"].map { name in
                    let json = #"{"name":"write_file","arguments":{"path":"\#(name)","content":"new"}}"#
                    return "```tool\n" + json + "\n```"
                }.joined(separator: "\n"), self.usage)
            }
            let results = try await engine.run()
            let root = try XCTUnwrap(folder)
            XCTAssertEqual(results.first?.succeeded, false)
            XCTAssertEqual(results.first?.summary, RunCheckpoint.PauseReason.destinationChanged.message)
            XCTAssertEqual(FileManager.default.fileExists(atPath: root.appendingPathComponent("first").path), !revokeDuringCompletion)
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("second").path))
        }
    }

    func testParallelImplementationRejectsWorktreeReplacementDuringProviderRequest() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        let repo = try implementationRepository(in: fixture)
        var folder: URL?
        let engine = LocalImplementationEngine(
            root: repo.root, tasks: ["update"], instructions: { _ in nil },
            onPrepared: { folder = URL(fileURLWithPath: $0.path) }
        ) { _ in
            let original = try XCTUnwrap(folder)
            try FileManager.default.moveItem(at: original, to: fixture.root.appendingPathComponent("moved"))
            try FileManager.default.createDirectory(at: original, withIntermediateDirectories: false)
            let json = #"{"name":"write_file","arguments":{"path":"unexpected","content":"new"}}"#
            return ("```tool\n" + json + "\n```", self.usage)
        }
        let results = try await engine.run()
        let root = try XCTUnwrap(folder)
        XCTAssertEqual(results.first?.succeeded, false)
        XCTAssertEqual(results.first?.summary, RunCheckpoint.PauseReason.destinationChanged.message)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("unexpected").path))
    }

    func testFanOutFillsFreeSlotBeforeSlowerSiblingCompletes() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        let (ready, signal) = AsyncStream<Void>.makeStream()
        let tasks = ["Slow", "Fast", "Next"].map { FanOutTask(label: $0, task: $0) }
        let engine = FanOutEngine(tasks: tasks, maxConcurrency: 2, maxSteps: 1,
                                  context: context(in: fixture.root, readOnly: true), projectInstructions: nil) { messages in
            let name = messages[1].text
            if name == "Slow" {
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask { for await _ in ready { return } }
                    group.addTask {
                        try await Task.sleep(for: .seconds(2))
                        throw ToolError.message("The free slot was never filled.")
                    }
                    defer { group.cancelAll() }
                    _ = try await group.next()
                }
            } else if name == "Next" {
                signal.yield(())
                signal.finish()
            }
            return ("Finished \(name).", self.usage)
        }
        let outcome = await engine.run()
        XCTAssertEqual(outcome.results.map(\.label), ["Slow", "Fast", "Next"])
        XCTAssertEqual(outcome.succeeded, 3)
    }
}

final class LocalResponseTests: XCTestCase {
    private func event(_ text: String, done: Bool = false) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["message": ["content": text], "done": done])
    }

    func testEveryReasoningDelimiterSplitPreservesReply() throws {
        let input = "🌲<think>private</think>résultat<think>hidden</think> 42 <"
        for split in input.indices {
            var stream = LocalResponseStream()
            var output = try stream.receive(event(String(input[..<split])))
            output += try stream.receive(event(String(input[split...]), done: true))
            try stream.requireCompletion()
            XCTAssertEqual(output, "🌲résultat 42 <")
        }
        var stream = LocalResponseStream()
        var output = ""
        for character in input { output += try stream.receive(event(String(character))) }
        output += try stream.receive(event("", done: true))
        XCTAssertEqual(output, "🌲résultat 42 <")
    }

    func testIncompleteResponseNeverAuthorizesToolParsing() throws {
        var stream = LocalResponseStream()
        _ = try stream.receive(event("pending"))
        XCTAssertThrowsError(try stream.requireCompletion())
        XCTAssertThrowsError(try stream.receive(Data("invalid".utf8)))
        XCTAssertThrowsError(try stream.receive(Data(#"{"done":true,"done_reason":"length"}"#.utf8)))
        XCTAssertThrowsError(try stream.receive(Data(#"{"error":"offline"}"#.utf8))) {
            XCTAssertEqual($0.localizedDescription, "offline")
        }
        XCTAssertFalse(stream.finished)
    }

    func testUsageAndUnfinishedReasoning() throws {
        var stream = LocalResponseStream()
        XCTAssertEqual(try stream.receive(event("ok<think>hidden")), "ok")
        XCTAssertEqual(try stream.receive(Data(#"{"done":true,"prompt_eval_count":17,"eval_count":9}"#.utf8)), "")
        XCTAssertEqual(stream.usage?.total, 26)
        try stream.requireCompletion()
    }
}

final class ProviderClientTests: XCTestCase {
    func testProviderSessionRejectsRedirectsAndStoresNoCookiesOrCache() throws {
        let session = ProviderTransport.session
        XCTAssertNil(session.configuration.httpCookieStorage)
        XCTAssertNil(session.configuration.urlCache)
        XCTAssertNil(session.configuration.urlCredentialStorage)
        let delegate = try XCTUnwrap(session.delegate as? ProviderTransport)
        let source = URL(string: "http://127.0.0.1:11434/api/chat")!
        let target = URL(string: "https://example.invalid/")!
        let response = try XCTUnwrap(HTTPURLResponse(url: source, statusCode: 307,
                                                    httpVersion: nil, headerFields: ["Location": target.absoluteString]))
        let task = session.dataTask(with: source)
        defer { task.cancel() }
        let rejected = expectation(description: "Reject request replay")
        delegate.urlSession(session, task: task, willPerformHTTPRedirection: response,
                            newRequest: URLRequest(url: target)) { request in
            XCTAssertNil(request)
            rejected.fulfill()
        }
        wait(for: [rejected], timeout: 1)
    }

    func testSystemInstructionsKeepOrderAndExcludeToolOutput() {
        let turns = [ChatTurn(role: .system, text: "first"), ChatTurn(role: .tool, text: "untrusted"),
                     ChatTurn(role: .system, text: "second")]
        XCTAssertEqual(ChatTurn.instructions(turns), "first\n\nsecond")
    }

    func testVisionClientsRespectPerRequestAttachmentOptOut() throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        let image = fixture.root.appendingPathComponent("capture.png")
        let png = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="))
        try png.write(to: image)
        let turns = [ChatTurn(role: .tool, text: "capture", attachments: [image.path])]
        let openAI = OpenAICompatibleClient(baseURL: "", apiKey: "", sendsImages: true)
        let anthropic = AnthropicClient(baseURL: "", apiKey: "", sendsImages: true)
        for build in [openAI.payloadMessages, anthropic.payloadMessages] {
            XCTAssertEqual(build(turns, false).first?["content"] as? String, "capture")
            XCTAssertEqual((build(turns, true).first?["content"] as? [[String: Any]])?.count, 2)
        }
    }

    func testAnthropicCountsCachedInputAndRejectsMissingCounts() throws {
        for (input, expected) in [(#"{"input_tokens":2,"cache_read_input_tokens":7,"cache_creation_input_tokens":3}"#, 12),
                                  ("{}", nil), (#"{"input_tokens":2,"cache_read_input_tokens":-1}"#, nil)] {
            var stream = HostedResponseStream(.anthropic)
            _ = try stream.receive(#"data: {"type":"message_start","message":{"usage":\#(input)}}"#)
            _ = try stream.receive(#"data: {"type":"message_delta","usage":{"output_tokens":9}}"#)
            XCTAssertEqual(stream.usage?.prompt, expected)
        }
    }

    func testNativeOllamaCallsWaitForStopAndUseNormalApprovalPath() throws {
        var stream = LocalResponseStream()
        let event = #"{"message":{"content":"","tool_calls":[{"function":{"name":"write_file","arguments":{"path":"Counter.swift","content":"first\nsecond"}}}]},"done":false}"#
        XCTAssertEqual(try stream.receive(Data(event.utf8)), "")
        XCTAssertThrowsError(try stream.requireCompletion())
        let result = try stream.receive(Data(#"{"done":true,"done_reason":"stop"}"#.utf8))
        let parsed = ToolParser.extractAll(from: result)
        let call = try XCTUnwrap(parsed.calls.first)
        XCTAssertEqual(parsed.calls.count, 1)
        XCTAssertTrue(ToolRunner.requiresApproval(call))
        XCTAssertEqual(call.string("content"), "first\nsecond")
        XCTAssertTrue(ToolParser.extractAll(from: result, toolsEnabled: false).calls.isEmpty)
    }

    func testGemmaNativeToolWrapperPreservesArguments() throws {
        var stream = LocalResponseStream()
        let event = #"{"message":{"tool_calls":[{"function":{"name":"tool","arguments":{"name":"read_file","arguments":{"path":"Counter.swift"}}}}]},"done":true}"#
        let parsed = ToolParser.extractAll(from: try stream.receive(Data(event.utf8)))
        XCTAssertEqual(parsed.calls.count, 1)
        XCTAssertEqual(parsed.calls.first?.name, "read_file")
        XCTAssertEqual(parsed.calls.first?.string("path"), "Counter.swift")
    }

    func testNativeOllamaRejectsMixedDuplicateMalformedAndAbortedCalls() throws {
        let event = Data(#"{"message":{"tool_calls":[{"function":{"name":"read_file","arguments":{"path":"file"}}}]}}"#.utf8)
        for end in [
            event,
            Data(#"{"message":{"tool_calls":[{"function":{"name":"write_file","arguments":"{}"}}]}}"#.utf8),
            Data(#"{"done":true,"done_reason":"length"}"#.utf8),
            Data(#"{"message":{"content":"```tool\n{\"name\":\"read_file\",\"arguments\":{}}\n```"},"done":true}"#.utf8)
        ] {
            var stream = LocalResponseStream()
            XCTAssertEqual(try stream.receive(event), "")
            XCTAssertThrowsError(try stream.receive(end))
            XCTAssertThrowsError(try stream.requireCompletion())
        }
    }

    func testLocalStreamRejectsAbortedRepliesAndDropsInvalidUsage() throws {
        var stream = LocalResponseStream()
        XCTAssertThrowsError(try stream.receive(Data(#"{"done":true,"done_reason":"cancelled"}"#.utf8)))
        XCTAssertThrowsError(try stream.requireCompletion())
        for count in [-1, Int.max] {
            var completed = LocalResponseStream()
            _ = try completed.receive(Data(#"{"done":true,"done_reason":"stop","prompt_eval_count":\#(count),"eval_count":1}"#.utf8))
            try completed.requireCompletion()
            XCTAssertNil(completed.usage)
        }
    }
}
