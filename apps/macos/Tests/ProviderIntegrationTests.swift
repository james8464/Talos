import Foundation
import Network
import XCTest
import TalosToolParser

/// Single-use HTTP server on an ephemeral loopback port. No provider account required.
private final class ProviderFixture {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "Talos.ProviderFixture")
    private var connection: NWConnection?
    private let response: Data
    private let disconnected: XCTestExpectation?
    private let path: String
    private let expectedModel: String
    private let checkPayload: (([String: Any]) -> Void)?

    init(_ path: String, body: String, status: Int = 200, headers: String = "",
         expectedModel: String = "fixture-model",
         disconnected: XCTestExpectation? = nil, checkPayload: (([String: Any]) -> Void)? = nil) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        self.path = path
        self.expectedModel = expectedModel
        self.disconnected = disconnected
        self.checkPayload = checkPayload
        let type = path == "/api/chat" ? "application/x-ndjson" : "text/event-stream"
        response = Data(("HTTP/1.1 \(status) Fixture\r\nContent-Type: \(type)\r\n"
                         + headers + "Connection: close\r\n\r\n" + body).utf8)
    }

    func start() async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            listener.newConnectionHandler = { [weak self] connection in
                guard let self, self.connection == nil else { connection.cancel(); return }
                self.connection = connection
                connection.start(queue: self.queue)
                self.receive(connection, Data())
            }
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    self.listener.stateUpdateHandler = nil
                    continuation.resume(returning: URL(string: "http://127.0.0.1:\(self.listener.port!.rawValue)")!)
                case .failed(let error):
                    self.listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        listener.cancel()
        queue.async { self.connection?.cancel() }
    }

    private func receive(_ connection: NWConnection, _ buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, _, _ in
            guard let self, let data, buffer.count < 65536 else { connection.cancel(); return }
            let request = buffer + data
            guard let boundary = request.range(of: Data("\r\n\r\n".utf8)) else {
                self.receive(connection, request)
                return
            }
            let head = String(decoding: request[..<boundary.lowerBound], as: UTF8.self).lowercased()
            let length = head.components(separatedBy: "\r\n").first { $0.hasPrefix("content-length:") }
                .flatMap { Int($0.dropFirst(15).trimmingCharacters(in: .whitespaces)) } ?? 0
            let body = request[boundary.upperBound...]
            guard body.count >= length else { self.receive(connection, request); return }
            XCTAssertTrue(head.hasPrefix("post \(self.path) http/1.1"))
            if self.path == "/api/chat" {
                XCTAssertFalse(head.contains("authorization:"))
            } else {
                XCTAssertTrue(head.contains(self.path == "/v1/messages" ? "x-api-key: fixture" : "authorization: bearer fixture"))
            }
            let payload = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
            XCTAssertEqual(payload?["model"] as? String, self.expectedModel)
            XCTAssertEqual(payload?["stream"] as? Bool, true)
            XCTAssertNotNil(payload?[self.path == "/responses" ? "input" : "messages"])
            if let payload { self.checkPayload?(payload) }
            connection.send(content: self.response, completion: .contentProcessed { [weak self] _ in
                guard let expectation = self?.disconnected else { connection.cancel(); return }
                connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, complete, error in
                    if complete || error != nil { expectation.fulfill() }
                    connection.cancel()
                }
            })
        }
    }
}

final class ProviderIntegrationTests: XCTestCase {
    private enum API: String, CaseIterable {
        case chat = "/chat/completions"
        case responses = "/responses"
        case anthropic = "/v1/messages"
        case ollama = "/api/chat"

        var delta: String {
            switch self {
            case .chat: return #"data: {"choices":[{"delta":{"content":"hello 🌲"}}]}"# + "\n\n"
            case .responses: return #"data: {"type":"response.output_text.delta","delta":"hello 🌲"}"# + "\n\n"
            case .anthropic: return #"data: {"type":"content_block_delta","delta":{"type":"text_delta","text":"hello 🌲"}}"# + "\n\n"
            case .ollama: return #"{"message":{"content":"hello 🌲"},"done":false}"# + "\n"
            }
        }

        var end: String {
            switch self {
            case .chat: return "data: [DONE]\n\n"
            case .responses: return #"data: {"type":"response.completed","response":{"status":"completed"}}"# + "\n\n"
            case .anthropic: return #"data: {"type":"message_stop"}"# + "\n\n"
            case .ollama: return #"{"done":true,"done_reason":"stop"}"# + "\n"
            }
        }

        var writeCall: String {
            switch self {
            case .chat:
                return #"""
                data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"a","type":"function","function":{"name":"write_file","arguments":"{\"path\":\"A.swift\","}}]}}]}
                data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\"content\":\"🌲\",\"old_text\":\"tree\"}"}}]}}]}
                data: {"choices":[{"delta":{},"finish_reason":"tool_calls"}]}
                data: {"choices":[],"usage":{"prompt_tokens":20,"completion_tokens":30}}
                """# + "\n\n"
            case .anthropic:
                return #"""
                data: {"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"a","name":"write_file","input":{}}}
                data: {"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{\"path\":\"A.swift\","}}
                data: {"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"\"content\":\"🌲\",\"old_text\":\"tree\"}"}}
                data: {"type":"content_block_stop","index":1}
                data: {"type":"message_delta","delta":{"stop_reason":"tool_use"}}
                """# + "\n\n"
            case .responses:
                return #"""
                data: {"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","call_id":"a","name":"write_file"}}
                data: {"type":"response.function_call_arguments.delta","output_index":0,"delta":"{\"path\":\"A.swift\","}
                data: {"type":"response.function_call_arguments.delta","output_index":0,"delta":"\"content\":\"🌲\",\"old_text\":\"tree\"}"}
                """# + "\n\n"
            case .ollama:
                return #"{"message":{"tool_calls":[{"function":{"name":"write_file","arguments":{"path":"A.swift","content":"🌲","old_text":"tree"}}}]},"done":false}"# + "\n"
            }
        }

        var writeEnd: String {
            guard self == .responses else { return end }
            return #"data: {"type":"response.completed","response":{"status":"completed","output":[{"type":"function_call","call_id":"a","status":"completed","name":"write_file","arguments":"{\"path\":\"A.swift\",\"content\":\"🌲\",\"old_text\":\"tree\"}"}]}}"# + "\n\n"
        }

        func stream(_ url: URL, tools: NativeFileTools = .disabled) -> AsyncThrowingStream<ModelStreamEvent, Error> {
            let settings = GenerationSettings(temperature: 0, maxTokens: 64, reasoning: nil, keepAlive: "1m", fileTools: tools)
            let turns = [ChatTurn(role: .user, text: "test")]
            switch self {
            case .chat:
                return OpenAICompatibleClient(baseURL: url.absoluteString, apiKey: "fixture")
                    .stream(model: "fixture-model", messages: turns, settings: settings)
            case .responses:
                return OpenAIResponsesClient(baseURL: url.absoluteString, apiKey: "fixture")
                    .stream(model: "fixture-model", messages: turns, settings: settings)
            case .anthropic:
                return AnthropicClient(baseURL: url.absoluteString, apiKey: "fixture")
                    .stream(model: "fixture-model", messages: turns, settings: settings)
            case .ollama:
                return OllamaClient(baseURL: url)
                    .stream(model: "fixture-model", messages: [ChatMessage(role: .user, text: "test")], settings: settings)
            }
        }
    }

    func testStreamingRequestsAndReplies() async throws {
        for api in API.allCases {
            let fixture = try ProviderFixture(api.rawValue, body: api.delta + api.end) { XCTAssertNil($0["tools"]) }
            defer { fixture.stop() }
            let url = try await fixture.start()
            var reply = ""
            for try await event in api.stream(url) {
                if case .text(let text) = event { reply += text }
            }
            XCTAssertEqual(reply, "hello 🌲")
        }
    }

    func testNativeFileToolsUseProviderSchemasAndNormalApprovals() async throws {
        for api in API.allCases {
            let fixture = try ProviderFixture(api.rawValue, body: api.writeCall + api.writeEnd) { payload in
                let schemas = payload["tools"] as? [[String: Any]] ?? []
                let functions = schemas.map { $0["function"] as? [String: Any] ?? $0 }
                XCTAssertEqual(functions.compactMap { $0["name"] as? String },
                               ["read_file", "list_files", "search_files", "write_file", "apply_patch"])
                let write = functions.first { $0["name"] as? String == "write_file" }
                let schema = write?[api == .anthropic ? "input_schema" : "parameters"] as? [String: Any]
                XCTAssertEqual(schema?["required"] as? [String], ["path", "content"])
                let fields = schema?["properties"] as? [String: [String: String]]
                XCTAssertEqual(fields?["old_text"]?["type"], "string")
            }
            defer { fixture.stop() }
            let url = try await fixture.start()
            var reply = ""
            for try await event in api.stream(url, tools: .readWrite) {
                if case .text(let text) = event { reply += text }
            }
            let parsed = ToolParser.extractAll(from: reply)
            XCTAssertEqual(parsed.calls.count, 1)
            let call = try XCTUnwrap(parsed.calls.first)
            XCTAssertTrue(ToolRunner.requiresApproval(call))
            XCTAssertEqual(call.name, "write_file")
            XCTAssertEqual(call.string("path"), "A.swift")
            XCTAssertEqual(call.string("content"), "🌲")
            XCTAssertEqual(call.string("old_text"), "tree")
            XCTAssertTrue(ToolParser.extractAll(from: reply, toolsEnabled: false).calls.isEmpty)
        }
    }

    func testHostedFileFeedbackPairsCallsAndResultsAndPreservesFallbacks() async throws {
        let read = ToolCall(name: "read_file", arguments: ["path": .string("A.swift")])
        let receipt = try XCTUnwrap(NativeFileReceipt(id: UUID(), call: read, failed: true))
        let turns = [
            ChatTurn(role: .user, text: "Inspect A.swift"),
            ChatTurn(role: .tool, text: "File missing", fileReceipt: receipt),
            ChatTurn(role: .tool, text: "Other feedback"),
        ]
        for api in [API.chat, .anthropic] {
            for paired in [true, false] {
                let model = api == .anthropic ? "claude-sonnet-4" : "fixture-model"
                let fixture = try ProviderFixture(api.rawValue, body: api.delta + api.end, expectedModel: model) { payload in
                    guard let messages = payload["messages"] as? [[String: Any]] else { return XCTFail("Missing messages") }
                    XCTAssertEqual(messages.last?["content"] as? String, "Other feedback")
                    guard paired else {
                        XCTAssertEqual(messages.compactMap { $0["role"] as? String }, ["user", "user", "user"])
                        XCTAssertEqual(messages.dropFirst().first?["content"] as? String, "File missing")
                        if api == .anthropic { XCTAssertNotNil(payload["thinking"]) }
                        return
                    }
                    guard messages.count == 4 else { return XCTFail("Missing paired result") }
                    XCTAssertEqual(messages[1]["role"] as? String, "assistant")
                    if api == .chat {
                        let call = (messages[1]["tool_calls"] as? [[String: Any]])?.first
                        let function = call?["function"] as? [String: String]
                        XCTAssertEqual(call?["type"] as? String, "function")
                        XCTAssertEqual(call?["id"] as? String, receipt.id)
                        XCTAssertEqual(function?["name"], "read_file")
                        XCTAssertEqual(function?["arguments"], receipt.argumentsJSON)
                        XCTAssertEqual(messages[2]["role"] as? String, "tool")
                        XCTAssertEqual(messages[2]["tool_call_id"] as? String, receipt.id)
                        XCTAssertEqual(messages[2]["content"] as? String, "File missing")
                    } else {
                        let call = (messages[1]["content"] as? [[String: Any]])?.first
                        let result = (messages[2]["content"] as? [[String: Any]])?.first
                        XCTAssertEqual(call?["type"] as? String, "tool_use")
                        XCTAssertEqual(call?["id"] as? String, receipt.id)
                        XCTAssertEqual(call?["name"] as? String, "read_file")
                        XCTAssertEqual(call?["input"] as? [String: String], ["path": "A.swift"])
                        XCTAssertEqual(messages[2]["role"] as? String, "user")
                        XCTAssertEqual(result?["type"] as? String, "tool_result")
                        XCTAssertEqual(result?["tool_use_id"] as? String, receipt.id)
                        XCTAssertEqual(result?["content"] as? String, "File missing")
                        XCTAssertEqual(result?["is_error"] as? Bool, true)
                    }
                }
                defer { fixture.stop() }
                let endpoint = try await fixture.start().absoluteString
                let settings = GenerationSettings(temperature: 0, maxTokens: 2048,
                    reasoning: api == .anthropic && !paired ? "1024" : nil, keepAlive: "1m", fileTools: .readOnly)
                let stream: AsyncThrowingStream<ModelStreamEvent, Error>
                if api == .chat {
                    stream = OpenAICompatibleClient(baseURL: endpoint, apiKey: "fixture", usesCompletionTokens: paired)
                        .stream(model: model, messages: turns, settings: settings)
                } else {
                    stream = AnthropicClient(baseURL: endpoint, apiKey: "fixture")
                        .stream(model: model, messages: turns, settings: settings)
                }
                for try await _ in stream {}
            }
        }
    }

    func testAnthropicNoArgumentCallStillChecksRequiredFields() throws {
        func finish(_ name: String) throws -> String? {
            var stream = HostedResponseStream(.anthropic, tools: .readOnly)
            _ = try stream.receive(#"data: {"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"a","name":"\#(name)","input":{}}}"#)
            _ = try stream.receive(#"data: {"type":"content_block_stop","index":0}"#)
            _ = try stream.receive(#"data: {"type":"message_delta","delta":{"stop_reason":"tool_use"}}"#)
            return try stream.receive(#"data: {"type":"message_stop"}"#)
        }
        let parsed = ToolParser.extractAll(from: try XCTUnwrap(finish("list_files")))
        XCTAssertEqual(parsed.calls.map(\.name), ["list_files"])
        XCTAssertTrue(try XCTUnwrap(parsed.calls.first).arguments.isEmpty)
        XCTAssertThrowsError(try finish("read_file"))
    }

    func testHostedToolsWaitForCompletionAndRejectUnadvertisedOrAmbiguousCalls() throws {
        for (api, format) in [(API.chat, HostedResponseStream.Format.chat), (.anthropic, .anthropic), (.responses, .responses)] {
            func receive(_ text: String, _ stream: inout HostedResponseStream) throws {
                for line in text.split(separator: "\n") {
                    let chunk = try stream.receive(String(line))
                    XCTAssertNil(chunk)
                }
            }
            var stream = HostedResponseStream(format, tools: .readWrite)
            try receive(api.writeCall, &stream)
            XCTAssertThrowsError(try stream.validateEnd())
            for tools in [NativeFileTools.disabled, .readOnly] {
                var limited = HostedResponseStream(format, tools: tools)
                XCTAssertThrowsError(try receive(api.writeCall + api.writeEnd, &limited))
                XCTAssertThrowsError(try limited.validateEnd())
            }
            var invalid = HostedResponseStream(format, tools: .readWrite)
            let malformed = (api.writeCall + api.writeEnd).replacingOccurrences(of: "old_text", with: "typo")
            XCTAssertThrowsError(try receive(malformed, &invalid))
            XCTAssertThrowsError(try invalid.validateEnd())
        }
    }

    func testChatInterleavedFunctionsRunInIndexOrderAndRejectDuplicates() throws {
        let first = #"data: {"choices":[{"delta":{"tool_calls":[{"index":1,"type":"function","id":"b","function":{"name":"read_file","arguments":"{\"path\":"}},{"index":0,"type":"function","id":"a","function":{"name":"list_files","arguments":"{}"}}]}}]}"#
        let last = #"data: {"choices":[{"delta":{"tool_calls":[{"index":1,"function":{"arguments":"\"A.swift\"}"}}]},"finish_reason":"tool_calls"}]}"#
        var stream = HostedResponseStream(.chat, tools: .readOnly)
        XCTAssertNil(try stream.receive(first))
        XCTAssertNil(try stream.receive(last))
        let result = try XCTUnwrap(stream.receive("data: [DONE]"))
        XCTAssertEqual(ToolParser.extractAll(from: result).calls.map(\.name), ["list_files", "read_file"])
        var repeated = HostedResponseStream(.chat, tools: .readOnly)
        XCTAssertThrowsError(try repeated.receive(first.replacingOccurrences(of: #""id":"b""#, with: #""id":"a""#)))
        var mixed = HostedResponseStream(.chat, tools: .readOnly)
        _ = try mixed.receive(#"data: {"choices":[{"delta":{"content":"```tool\n{\"name\":\"list_files\",\"arguments\":{}}\n```"}}]}"#)
        _ = try mixed.receive(first)
        _ = try mixed.receive(last)
        XCTAssertThrowsError(try mixed.receive("data: [DONE]"))
        XCTAssertThrowsError(try mixed.validateEnd())
    }

    func testOpenCodeCatalogRoutesStayOnTheCatalogOrigin() {
        let route = "https://opencode.ai/inference/go/anthropic/v1"
        XCTAssertEqual(ProviderTransport.openCodeRoute(route + "/"), route)
        XCTAssertEqual(ProviderTransport.openCodeRoute("https://OPENCODE.AI:443/inference/go/anthropic/v1"), route)
        for other in ["http://opencode.ai/v1", "https://opencode.ai:444/v1", "https://opencode.ai.invalid/v1",
                      "https://opencode.ai@other.invalid/v1", "https://user@opencode.ai/v1",
                      "https://opencode.ai/v1/../other", "https://opencode.ai/v1/%2e%2e",
                      "https://opencode.ai/v1?redirect=other", "https://opencode.ai/v1#fragment", "/v1"] {
            XCTAssertNil(ProviderTransport.openCodeRoute(other), other)
        }
    }

    func testOpenCodeReasoningEffortAcrossAllCatalogRoutes() async throws {
        let settings = GenerationSettings(temperature: 0, maxTokens: 128, reasoning: "xhigh", keepAlive: "1m")
        let turns = [ChatTurn(role: .system, text: "instructions"), ChatTurn(role: .user, text: "test")]
        for api in [API.chat, .responses, .anthropic] {
            let fixture = try ProviderFixture(api.rawValue, body: api.delta + api.end) { payload in
                switch api {
                case .chat:
                    XCTAssertEqual(payload["reasoning_effort"] as? String, "xhigh")
                    XCTAssertEqual(payload["max_tokens"] as? Int, 128)
                case .responses:
                    XCTAssertEqual((payload["reasoning"] as? [String: String])?["effort"], "xhigh")
                    XCTAssertEqual(payload["instructions"] as? String, "instructions")
                case .anthropic:
                    XCTAssertEqual((payload["output_config"] as? [String: String])?["effort"], "xhigh")
                    XCTAssertEqual((payload["thinking"] as? [String: String])?["type"], "adaptive")
                    XCTAssertEqual(payload["system"] as? String, "instructions")
                case .ollama: XCTFail("Unexpected local request")
                }
            }
            defer { fixture.stop() }
            let base = try await fixture.start().absoluteString
            let stream: AsyncThrowingStream<ModelStreamEvent, Error>
            switch api {
            case .chat:
                stream = OpenAICompatibleClient(baseURL: base, apiKey: "fixture",
                                                sendsReasoningEffort: true, isOpenCode: true,
                                                openCodeSession: "test")
                    .stream(model: "fixture-model", messages: turns, settings: settings)
            case .responses:
                stream = OpenAIResponsesClient(baseURL: base, apiKey: "fixture", session: "test")
                    .stream(model: "fixture-model", messages: turns, settings: settings)
            case .anthropic:
                stream = AnthropicClient(baseURL: base + "/v1/", apiKey: "fixture", isOpenCode: true, openCodeSession: "test")
                    .stream(model: "fixture-model", messages: turns, settings: settings)
            case .ollama: return XCTFail("Unexpected local request")
            }
            for try await _ in stream {}
        }
    }

    func testResponsesSnapshotIsDeliveredExactlyOnceAndMustMatchDeltas() async throws {
        let completed = #"data: {"type":"response.completed","response":{"status":"completed","output":[{"type":"reasoning","summary":[]},{"type":"message","role":"assistant","status":"completed","content":[{"type":"output_text","text":"hello 🌲"}]}]}}"# + "\n\n"
        for prefix in ["", API.responses.delta] {
            let fixture = try ProviderFixture(API.responses.rawValue, body: prefix + completed)
            defer { fixture.stop() }
            let url = try await fixture.start()
            var reply = ""
            for try await event in API.responses.stream(url) {
                if case .text(let text) = event { reply += text }
            }
            XCTAssertEqual(reply, "hello 🌲")
        }
        for mismatch in [completed.replacingOccurrences(of: "hello 🌲", with: "other"),
                         completed.replacingOccurrences(of: "assistant", with: "user"),
                         completed.replacingOccurrences(of: #""status":"completed""#, with: #""status":"incomplete""#),
                         #"data: {"type":"response.completed","response":{"error":{"message":"private"}}}"#] {
            var stream = HostedResponseStream(.responses)
            _ = try stream.receive(API.responses.delta.trimmingCharacters(in: .newlines))
            XCTAssertThrowsError(try stream.receive(mismatch.trimmingCharacters(in: .newlines)))
            XCTAssertThrowsError(try stream.validateEnd())
        }
    }

    func testAnthropicStartsWithInitialTextAndSkipsThinking() throws {
        var stream = HostedResponseStream(.anthropic)
        XCTAssertNil(try stream.receive(#"data: {"type":"content_block_start","content_block":{"type":"thinking","thinking":"internal"}}"#))
        XCTAssertEqual(try stream.receive(#"data: {"type":"content_block_start","content_block":{"type":"text","text":"first"}}"#), "first")
        XCTAssertEqual(try stream.receive(API.anthropic.delta.trimmingCharacters(in: .newlines)), "hello 🌲")
        XCTAssertNil(try stream.receive(API.anthropic.end.trimmingCharacters(in: .newlines)))
        try stream.validateEnd()
    }

    func testMalformedAndTruncatedStreamsNeverFinishSuccessfully() async throws {
        for api in API.allCases {
            for body in [api.delta, api.delta + "data: {\n\n" + api.end] {
                let fixture = try ProviderFixture(api.rawValue, body: body)
                defer { fixture.stop() }
                let url = try await fixture.start()
                do {
                    for try await _ in api.stream(url) {}
                    XCTFail("Accepted incomplete \(api) reply")
                } catch {
                    XCTAssertTrue(error is ToolError || (error as? URLError)?.code == .networkConnectionLost)
                }
            }
        }
    }

    func testRateLimitPreservesRetryAfterWithoutEchoingBody() async throws {
        for api in API.allCases {
            let fixture = try ProviderFixture(api.rawValue, body: "private", status: 429, headers: "Retry-After: 7\r\n")
            defer { fixture.stop() }
            let url = try await fixture.start()
            do {
                for try await _ in api.stream(url) {}
                XCTFail("Accepted HTTP error")
            } catch let failure as ProviderHTTPFailure {
                XCTAssertEqual(failure.status, 429)
                XCTAssertEqual(ProviderRetry.delay(for: failure, attempt: 0), 7)
                XCTAssertFalse(failure.localizedDescription.contains("private"))
            }
        }
    }

    func testCancellationClosesUnfinishedTransfers() async throws {
        for api in API.allCases {
            let disconnected = expectation(description: "\(api) closed")
            let received = expectation(description: "\(api) streamed before EOF")
            let fixture = try ProviderFixture(api.rawValue, body: api.delta, disconnected: disconnected)
            defer { fixture.stop() }
            let url = try await fixture.start()
            let task = Task {
                for try await event in api.stream(url) {
                    if case .text = event { received.fulfill() }
                }
            }
            await fulfillment(of: [received], timeout: 3)
            task.cancel()
            await fulfillment(of: [disconnected], timeout: 3)
            _ = await task.result
        }
    }
}

extension ProviderIntegrationTests {
    func testMCPArgumentsPreserveLiteralPathsAndRejectUnclosedQuotes() {
        XCTAssertEqual(MCPServerConfig.parseArguments(#"--path "/my files/🌲" --name='two words' "" x\ y '$HOME'"#),
                       ["--path", "/my files/🌲", "--name=two words", "", "x y", "$HOME"])
        XCTAssertEqual(MCPServerConfig.parseArguments(#"--pattern "\d+" "a\"b""#), ["--pattern", #"\d+"#, #"a"b"#])
        XCTAssertNil(MCPServerConfig.parseArguments("anything 'unclosed"))
        XCTAssertNil(MCPServerConfig.parseArguments("anything \\"))
        XCTAssertEqual(MCPServerConfig.parseArguments("   "), [])
    }
}
