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
    private let openCode: Bool
    private let checkPayload: (([String: Any]) -> Void)?

    init(_ path: String, body: String, wireBody: Data? = nil, status: Int = 200, headers: String = "",
         expectedModel: String = "fixture-model", openCode: Bool = false,
         disconnected: XCTestExpectation? = nil, checkPayload: (([String: Any]) -> Void)? = nil) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        self.path = path
        self.expectedModel = expectedModel
        self.openCode = openCode
        self.disconnected = disconnected
        self.checkPayload = checkPayload
        let type: String
        switch path {
        case "/api/chat": type = "application/x-ndjson"
        case "/api/generate", "/api/show", "/api/tags", "/models", "/v1/models": type = "application/json"
        default: type = "text/event-stream"
        }
        response = Data(("HTTP/1.1 \(status) Fixture\r\nContent-Type: \(type)\r\n"
                         + headers + "Connection: close\r\n\r\n").utf8) + (wireBody ?? Data(body.utf8))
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
            let catalog = ["/api/tags", "/models", "/v1/models"].contains(self.path)
            let method = catalog ? "get" : "post"
            XCTAssertTrue(head.hasPrefix("\(method) \(self.path) http/1.1"))
            if self.path.hasPrefix("/api/") {
                XCTAssertFalse(head.contains("authorization:"))
                XCTAssertFalse(head.contains("x-api-key:"))
            } else if self.path.hasPrefix("/v1/") {
                XCTAssertTrue(head.contains("x-api-key: fixture"))
                XCTAssertTrue(head.contains("anthropic-version: 2023-06-01"))
            } else {
                XCTAssertTrue(head.contains("authorization: bearer fixture"))
            }
            if self.path == "/responses" {
                XCTAssertEqual(head.contains("origin: https://opencode.ai"), self.openCode)
                XCTAssertEqual(head.contains("referer: https://opencode.ai/"), self.openCode)
                XCTAssertEqual(head.contains("x-opencode-session:"), self.openCode)
            }
            if catalog {
                XCTAssertTrue(body.isEmpty)
            } else {
                let payload = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
                XCTAssertEqual(payload?["model"] as? String, self.expectedModel)
                if self.path != "/api/generate" && self.path != "/api/show" {
                    XCTAssertEqual(payload?["stream"] as? Bool, true)
                    XCTAssertNotNil(payload?[self.path == "/responses" ? "input" : "messages"])
                }
                if let payload { self.checkPayload?(payload) }
            }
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
    func testExpressionOnlyGuidanceLeavesModelOutputUntouched() {
        for prompt in ["Output only an expression.", "Return only the JavaScript expression for the predicate.",
                       "Respond with a SQL expression only.", "Reply with only the C++ expression."] {
            XCTAssertEqual(LocalReplyFormat.requested(in: prompt), .expression, prompt)
        }
        for prompt in ["Return only the regular expression.", "Describe an expression.", "Return an expression and explain."] {
            XCTAssertNil(LocalReplyFormat.requested(in: prompt))
        }
        XCTAssertNil(LocalReplyFormat.expression.validated("return value"))
    }

    func testExplicitLocalOutputConstraintsPreserveAmbiguousReplies() {
        XCTAssertEqual(LocalReplyFormat.requested(in: "Read it. Return only its six digits."), .digits(6))
        XCTAssertEqual(LocalReplyFormat.requested(in: "Output exactly 10 digits"), .digits(10))
        XCTAssertNil(LocalReplyFormat.requested(in: "Never return only JSON."))
        XCTAssertNil(LocalReplyFormat.requested(in: "Output only 0 digits"))
        XCTAssertEqual(LocalReplyFormat.requested(in: "Please respond with JSON only."), .json)
        XCTAssertEqual(LocalReplyFormat.json.validated("```json\n[1]\n```"), "[1]")
        XCTAssertNil(LocalReplyFormat.json.validated("No: [1]"))
        XCTAssertNil(LocalReplyFormat.json.validated("{} {}"))
        XCTAssertEqual(LocalReplyFormat.digits(4).validated("`0012`"), "0012")
        XCTAssertEqual(LocalReplyFormat.digits(4).validated("Answer: 0012"), "0012")
        for invalid in ["Answer: Not 0012", "Not 0012", "-1234", "١٢٣٤", "123", "1234 or 5678"] {
            XCTAssertNil(LocalReplyFormat.digits(4).validated(invalid))
        }
    }

    func testCalibrationRequiresExactResponsesAndUnambiguousRead() {
        let call = #"<tool>{"name":"read_file","path":"probe-123456.txt"}</tool>"#
        let valid = ["123456\n", #"{"value":"123456"}"#, call]
        func check(_ answers: [String]) -> Int {
            LocalModelCheck.evaluate(answers, challenge: "123456").score
        }
        XCTAssertEqual(check(valid), 3)
        XCTAssertEqual(check([]), 0)
        XCTAssertEqual(check(["Answer 123456", #"{"value":123456}"#, call + call]), 0)
        XCTAssertEqual(check(["", "", call.replacingOccurrences(of: "read_file", with: "write_file")]), 0)
        XCTAssertEqual(check(["", "", call.replacingOccurrences(of: "123456", with: "654321")]), 0)
    }

    func testSmallModelHintPrefersMetadataAndRequiresAnExplicitSize() {
        XCTAssertTrue(ModelSizeHint.isSmall(id: "private", reported: "  8000 M "))
        XCTAssertTrue(ModelSizeHint.isSmall(id: "private", reported: "", catalog: "1.9B"))
        XCTAssertFalse(ModelSizeHint.isSmall(id: "test:4b", reported: "8.1B", catalog: "4B"))
        XCTAssertFalse(ModelSizeHint.isSmall(id: "test:4b", catalog: "0.12T"))
        XCTAssertTrue(ModelSizeHint.isSmall(id: "opaque", reported: "128K"))
        for id in ["test:4b-q4_K_M", "org/model-8B-instruct", "model_350M", "test:0.5b",
                   "test:4b-128k", "model-4b.gguf", "model-8B-1M-context"] {
            XCTAssertTrue(ModelSizeHint.isSmall(id: id), id)
        }
        for id in ["", "4b/large", "mini-4", "7B-12B", "test:0B", "model-12b", "q4_K_M",
                   "model-8x7B", "model-30B-A3B", "model-4bit", "v3.4b", "foo-4GB",
                   "model-128k", "model-1M-context", "model-2m", "model-32k-instruct"] {
            XCTAssertFalse(ModelSizeHint.isSmall(id: id), id)
        }
    }

    func testOllamaMetadataUsesLanguageContextAndParameterCountWithoutAnExplicitTag() throws {
        let data = Data(#"""
        {"details":{"parameter_size":""},"model_info":{
          "general.architecture":"model","general.parameter_count":4200000000,
          "clip.vision.context_length":768,"model.context_length":65536
        }}
        """#.utf8)
        let info = try OllamaClient.decodeInfo(data)
        XCTAssertEqual(info.contextLength, 65_536)
        XCTAssertTrue(ModelSizeHint.isSmall(id: "opaque", reported: info.parameterSize))
        let malformed = try OllamaClient.decodeInfo(Data(#"""
        {"model_info":{"general.parameter_count":true,"model.context_length":true,
                      "other.context_length":-1,"foo_context_length":4096}}
        """#.utf8))
        XCTAssertNil(malformed.contextLength)
        XCTAssertNil(malformed.parameterSize)
        let boundary = try OllamaClient.decodeInfo(Data(#"""
        {"model_info":{"general.parameter_count":8000000001,"model.context_length":2048}}
        """#.utf8))
        XCTAssertEqual(boundary.contextLength, 2048)
        XCTAssertFalse(ModelSizeHint.isSmall(id: "model-4B", reported: boundary.parameterSize))
    }

    func testOllamaCatalogOmitsDuplicateAndBlankModelChoices() throws {
        let models = try OllamaClient.decodeModels(Data(#"""
        {"models":[{"name":"a","size":99},{"name":"a","size":1},{"name":"  "},{"name":"b","size":-1}]}
        """#.utf8))
        XCTAssertEqual(models.map(\.id), ["a", "b"])
        XCTAssertEqual(models.first?.size, 99)
        XCTAssertNil(models.last?.size)
    }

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

    func testStreamFramingPreservesUnicodeAndRejectsCorruptBytes() async throws {
        let content = "hello \u{85}\u{2028}\u{2029} 🌲"
        for api in API.allCases {
            let body = api.delta.replacingOccurrences(of: "hello 🌲", with: content)
                .replacingOccurrences(of: "\n", with: "\r\n")
                + api.end.trimmingCharacters(in: .newlines)
            let fixture = try ProviderFixture(api.rawValue, body: body)
            defer { fixture.stop() }
            let url = try await fixture.start()
            var reply = ""
            for try await event in api.stream(url) {
                if case .text(let delta) = event { reply += delta }
            }
            XCTAssertEqual(Array(reply.utf8), Array(content.utf8), "\(api) changed the text")

            var invalid = Data(body.utf8)
            let tree = try XCTUnwrap(invalid.range(of: Data("🌲".utf8)))
            invalid[tree.lowerBound] = 0xff
            let broken = try ProviderFixture(api.rawValue, body: "", wireBody: invalid)
            defer { broken.stop() }
            let brokenURL = try await broken.start()
            do {
                for try await _ in api.stream(brokenURL) { XCTFail("Corrupt event became a visible reply") }
                XCTFail("Accepted malformed UTF-8 from \(api)")
            } catch {
                XCTAssertTrue(error is ToolError, "\(error)")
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

    func testPlanReplacementAndClarificationBudgetAreAllOrNothing() throws {
        let valid = ["title": "Inspect"]
        XCTAssertEqual(PlanStep.replacement([valid])?.first?.status, .pending)
        XCTAssertNil(PlanStep.replacement([valid, ["title": " "]]))
        XCTAssertNil(PlanStep.replacement([valid, ["title": "Implement", "status": "typo"]]))
        let answer = ChatMessage(role: .tool, text: String(repeating: "a", count: 2_400), toolName: "ask_user")
        let output = ChatMessage(role: .tool, text: String(repeating: "b", count: 8_000), toolName: "read_file")
        let budget = ConversationBudget(window: 1_200, requestedOutput: 80)
        let messages = try budget.request([answer, output])
        XCTAssertEqual(messages.first?.text, answer.text)
        XCTAssertNotEqual(messages.last?.text, output.text)
        XCTAssertThrowsError(try budget.request([answer, answer]))
    }

    func testOllamaWrappedQuestionIsBoundedAndCannotReinterpretAWritingTool() throws {
        func parse(_ name: String, _ fields: [String: String]) throws -> [ToolCall] {
            var stream = LocalResponseStream(tools: .readWrite.interactive(enablePlan: true))
            let function: [String: Any] = ["name": name, "arguments": fields]
            let event: [String: Any] = ["message": ["tool_calls": [["function": function]]], "done": true]
            let data = try JSONSerialization.data(withJSONObject: event)
            return ToolParser.extractAll(from: try stream.receive(data)).calls
        }
        let question = #"{"question":"Which?","options":["One","Two"]}"#
        let calls = try parse("ask_user", ["arguments": question])
        XCTAssertEqual(calls.first?.string("question"), "Which?")
        XCTAssertEqual(calls.first?.array("options")?.count, 2)
        XCTAssertThrowsError(try parse("ask_user", ["arguments": question, "question": "Conflict"]))
        XCTAssertThrowsError(try parse("ask_user", ["arguments": #"{"question":1}"#]))
        XCTAssertThrowsError(try parse("ask_user", ["arguments": String(repeating: " ", count: 65_537) + question]))
        XCTAssertThrowsError(try parse("write_file", ["arguments": #"{"path":"a","content":"b"}"#]))
    }

    func testOllamaSingleWrappedReadStillRequiresAnAdvertisedValidSchema() throws {
        func decode(_ name: String, _ object: String, tools: NativeFileTools = .readOnly,
                    extra: [String: String] = [:]) throws -> ToolCall {
            var stream = LocalResponseStream(tools: tools)
            var fields = extra
            fields["arguments"] = object
            let function: [String: Any] = ["name": name, "arguments": fields]
            let event: [String: Any] = ["message": ["tool_calls": [["function": function]]], "done": false]
            let partial = try stream.receive(JSONSerialization.data(withJSONObject: event))
            XCTAssertEqual(partial, "")
            let result = try stream.receive(Data(#"{"done":true,"done_reason":"stop"}"#.utf8))
            let parsed = ToolParser.extractAll(from: result)
            XCTAssertEqual(parsed.calls.count, 1)
            return try XCTUnwrap(parsed.calls.first)
        }
        let path = #"{"path":"sample.txt"}"#
        XCTAssertEqual(try decode("read_file", path).string("path"), "sample.txt")
        XCTAssertEqual(try decode("list_files", #"{"depth":2}"#).int("depth"), 2)
        XCTAssertEqual(try decode("search_files", #"{"query":"example","literal":true}"#).string("query"), "example")
        XCTAssertThrowsError(try decode("read_file", path, tools: .disabled.interactive(enablePlan: false)))
        XCTAssertThrowsError(try decode("read_file", path, extra: ["path": "other.txt"]))
        for malformed in ["[]", "{", "{}", #"{"path":false}"#, #"{"path":"a","start_line":true}"#,
                          #"{"arguments":"{\"path\":\"a\"}"}"#, String(repeating: " ", count: 65_537) + path] {
            XCTAssertThrowsError(try decode("read_file", malformed))
        }
        XCTAssertThrowsError(try decode("apply_patch", #"{"patch":"example"}"#, tools: .readWrite))
        XCTAssertThrowsError(try decode("write_file", #"{"path":"a","content":"b"}"#, tools: .readWrite))
    }

    func testInteractiveSchemasAndOllamaPlanRoundTrip() throws {
        let plan = NativeFileTools.readOnly.interactive(enablePlan: true)
        let questions = NativeFileTools.disabled.interactive(enablePlan: false)
        XCTAssertTrue(questions.accepts("ask_user", arguments: ["question": "Which?", "options": ["One", "Two"]]))
        XCTAssertFalse(questions.accepts("read_file", arguments: ["path": "a"]))
        XCTAssertFalse(questions.accepts("update_plan", arguments: ["steps": [["title": "Inspect"]]]))
        XCTAssertFalse(plan.accepts("write_file", arguments: ["path": "a", "content": "b"]))
        XCTAssertFalse(plan.accepts("ask_user", arguments: ["question": "Which?", "options": [42]]))
        XCTAssertFalse(plan.accepts("update_plan", arguments: ["steps": [["title": "Bad", "status": "invalid"]]]))
        XCTAssertFalse(plan.accepts("update_plan", arguments: ["steps": [["title": "Bad", "extra": "invalid"]]]))
        for format in [HostedResponseStream.Format.chat, .responses, .anthropic] {
            var payload: [String: Any] = [:]
            plan.attach(to: &payload, format: format)
            XCTAssertTrue(JSONSerialization.isValidJSONObject(payload))
            let schemas = try XCTUnwrap(payload["tools"] as? [[String: Any]])
            let functions = schemas.map { $0["function"] as? [String: Any] ?? $0 }
            XCTAssertEqual(functions.compactMap { $0["name"] as? String },
                           ["read_file", "list_files", "search_files", "ask_user", "update_plan"])
        }
        let event = Data(#"{"message":{"role":"assistant","tool_calls":[{"function":{"name":"update_plan","arguments":{"steps":[{"title":"Review","status":"pending"}]}}}]},"done":true}"#.utf8)
        var stream = LocalResponseStream(tools: plan)
        let calls = ToolParser.extractAll(from: try stream.receive(event)).calls
        XCTAssertEqual(calls.map(\.name), ["update_plan"])
        let receipt = try XCTUnwrap(NativeFileReceipt(id: UUID(), call: XCTUnwrap(calls.first), failed: false))
        XCTAssertTrue(plan.accepts(receipt.name, arguments: receipt.arguments))
        var restricted = LocalResponseStream(tools: questions)
        XCTAssertThrowsError(try restricted.receive(event))
    }

    func testNativeFileToolsUseProviderSchemasAndNormalApprovals() async throws {
        for api in API.allCases {
            let fixture = try ProviderFixture(api.rawValue, body: api.writeCall + api.writeEnd) { payload in
                let schemas = payload["tools"] as? [[String: Any]] ?? []
                let functions = schemas.map { $0["function"] as? [String: Any] ?? $0 }
                XCTAssertEqual(functions.compactMap { $0["name"] as? String },
                               ["read_file", "list_files", "search_files", "write_file", "apply_patch"])
                let read = functions.first { $0["name"] as? String == "read_file" }
                let readSchema = read?[api == .anthropic ? "input_schema" : "parameters"] as? [String: Any]
                let readFields = readSchema?["properties"] as? [String: [String: String]]
                XCTAssertEqual(readFields?["start_byte"]?["type"], "integer")
                XCTAssertEqual(readSchema?["required"] as? [String], ["path"])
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

    func testChatRejectsMixedChoicesBooleanIndexesAndUnexpectedRoles() {
        for line in [
            #"data: {"choices":[{"index":0,"delta":{}},{"index":1,"delta":{}}]}"#,
            #"data: {"choices":[{"index":1,"delta":{"content":"different reply"}}]}"#,
            #"data: {"choices":[{"index":false,"delta":{}}]}"#,
            #"data: {"choices":[{"delta":{"role":"user"}}]}"#,
            #"data: {"choices":[{"delta":{"tool_calls":[{"index":false,"type":"function","id":"a","function":{"name":"list_files","arguments":"{}"}}]}}]}"#
        ] {
            var stream = HostedResponseStream(.chat, tools: .readOnly)
            XCTAssertThrowsError(try stream.receive(line))
            XCTAssertThrowsError(try stream.validateEnd())
        }
    }

    func testChatAllowsNullMetadataOnContinuationAndPreservesStartByte() throws {
        var stream = HostedResponseStream(.chat, tools: .readOnly)
        _ = try stream.receive(#"data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"type":"function","id":"a","function":{"name":"read_file","arguments":"{\"path\":\"A\","}}]}}]}"#)
        _ = try stream.receive(#"data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"type":null,"id":null,"function":{"name":null,"arguments":"\"start_line\":7,\"start_byte\":5}"}}]},"finish_reason":"tool_calls"}]}"#)
        let text = try XCTUnwrap(stream.receive("data: [DONE]"))
        let parsed = ToolParser.extractAll(from: text)
        XCTAssertEqual(parsed.calls.count, 1)
        XCTAssertEqual(parsed.calls.first?.int("start_byte"), 5)
        XCTAssertEqual(parsed.calls.first?.int("start_line"), 7)
    }

    func testResponsesBindItemIdentityAndRequireConsistentFinalArguments() throws {
        let start = #"data: {"type":"response.output_item.added","output_index":0,"item":{"id":"fc-a","type":"function_call","call_id":"a","name":"read_file","arguments":""}}"#
        let delta = #"data: {"type":"response.function_call_arguments.delta","item_id":"fc-a","output_index":0,"delta":"{\"path\":\"A\"}"}"#
        let argumentsDone = #"data: {"type":"response.function_call_arguments.done","item_id":"fc-a","output_index":0,"arguments":"{\"path\":\"A\"}"}"#
        let itemDone = #"data: {"type":"response.output_item.done","output_index":0,"item":{"id":"fc-a","type":"function_call","call_id":"a","name":"read_file","status":"completed","arguments":"{\"path\":\"A\"}"}}"#
        let complete = #"data: {"type":"response.completed","response":{"output":[{"id":"fc-a","type":"function_call","call_id":"a","name":"read_file","status":"completed","arguments":"{\"path\":\"A\"}"}]}}"#
        var ok = HostedResponseStream(.responses, tools: .readOnly)
        for line in [start, delta, argumentsDone, itemDone] { XCTAssertNil(try ok.receive(line)) }
        XCTAssertThrowsError(try ok.validateEnd())
        let text = try XCTUnwrap(ok.receive(complete))
        XCTAssertEqual(ToolParser.extractAll(from: text).calls.map(\.name), ["read_file"])

        for bad in [delta.replacingOccurrences(of: "fc-a", with: "fc-b"),
                    argumentsDone.replacingOccurrences(of: "A", with: "B"),
                    itemDone.replacingOccurrences(of: "A", with: "B"),
                    complete.replacingOccurrences(of: "fc-a", with: "fc-b")] {
            var stream = HostedResponseStream(.responses, tools: .readOnly)
            _ = try stream.receive(start)
            _ = try stream.receive(delta)
            XCTAssertThrowsError(try stream.receive(bad))
            XCTAssertThrowsError(try stream.validateEnd())
        }
        var late = HostedResponseStream(.responses, tools: .readOnly)
        _ = try late.receive(start)
        _ = try late.receive(argumentsDone)
        XCTAssertThrowsError(try late.receive(delta))
    }

    func testAnthropicRejectsInterruptedCallsAndContentAfterStop() throws {
        let start = #"data: {"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"a","name":"list_files","input":{}}}"#
        let stop = #"data: {"type":"message_delta","delta":{"stop_reason":"end_turn"}}"#
        let text = #"data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"late"}}"#
        for bad in [stop, text, #"data: {"type":"content_block_stop","index":1}"#,
                    #"data: {"type":"content_block_stop","index":false}"#] {
            var stream = HostedResponseStream(.anthropic, tools: .readOnly)
            _ = try stream.receive(start)
            XCTAssertThrowsError(try stream.receive(bad))
            XCTAssertThrowsError(try stream.validateEnd())
        }
        var stopped = HostedResponseStream(.anthropic)
        _ = try stopped.receive(stop)
        XCTAssertThrowsError(try stopped.receive(text))
    }

    func testLocalReasoningCannotRewriteFileArgumentsOrJoinCalls() throws {
        func event(_ text: String, done: Bool) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["message": ["content": text], "done": done])
        }
        let call = """

        ```tool
        {"name":"write_file","arguments":{"path":"A","content":"beforeafter"}}
        ```
        """
        for key in ["write_file", "beforeafter"] {
            let split = String(key.prefix(3)) + "<think>hidden</think>" + String(key.dropFirst(3))
            let interrupted = call.replacingOccurrences(of: key, with: split)
            var stream = LocalResponseStream(tools: .readWrite)
            for character in interrupted {
                _ = try stream.receive(event(String(character), done: false))
            }
            XCTAssertThrowsError(try stream.receive(event("", done: true)))
            XCTAssertThrowsError(try stream.requireCompletion())
        }
        var safe = LocalResponseStream(tools: .readWrite)
        let output = try safe.receive(event("Checking.<think>hidden</think>" + call, done: true))
        XCTAssertEqual(ToolParser.extractAll(from: output).calls.first?.string("content"), "beforeafter")
        var invalid = LocalResponseStream(tools: .readWrite)
        XCTAssertThrowsError(try invalid.receive(Data(#"{"message":{"role":"user","content":"wrong"},"done":true}"#.utf8)))
    }

    func testProviderCountsDoNotTreatJSONBooleansAsTokens() throws {
        var chat = HostedResponseStream(.chat)
        _ = try chat.receive(#"data: {"choices":[],"usage":{"prompt_tokens":false,"completion_tokens":3}}"#)
        XCTAssertNil(chat.usage)
        var anthropic = HostedResponseStream(.anthropic)
        _ = try anthropic.receive(#"data: {"type":"message_start","message":{"usage":{"input_tokens":1,"cache_read_input_tokens":true}}}"#)
        _ = try anthropic.receive(#"data: {"type":"message_delta","usage":{"output_tokens":3}}"#)
        XCTAssertNil(anthropic.usage)
        XCTAssertNil(ProviderTransport.nonnegativeInteger(-1))
        XCTAssertEqual(ProviderTransport.nonnegativeInteger(0), 0)
    }

    func testGeminiCountsUseOnePayloadAndPreserveInstructionAndCodeWhitespace() throws {
        let system = ChatMessage(role: .system, text: "Follow project guidance")
        let turns = [ChatMessage(role: .user, text: "  indented\n"),
                     ChatMessage(role: .assistant, text: "ok"),
                     ChatMessage(role: .tool, text: "first"), ChatMessage(role: .tool, text: "second")]
        XCTAssertNil(GeminiCountRequest.payload(messages: [system], model: "fixture"))
        let plain = try XCTUnwrap(GeminiCountRequest.payload(messages: turns, model: "fixture"))
        XCTAssertEqual(Set(plain.keys), ["contents"])
        let configured = NativeFileTools.readOnly.interactive(enablePlan: true)
        XCTAssertNotEqual(configured.cacheKey, NativeFileTools.readOnly.cacheKey)
        let counted = try XCTUnwrap(GeminiCountRequest.payload(messages: turns, model: "fixture", tools: configured))
        let countedRequest = try XCTUnwrap(counted["generateContentRequest"] as? [String: Any])
        let schemas = try XCTUnwrap(countedRequest["tools"] as? [[String: Any]])
        let declarations = try XCTUnwrap(schemas.first?["functionDeclarations"] as? [[String: Any]])
        XCTAssertEqual(declarations.compactMap { $0["name"] as? String },
                       ["read_file", "list_files", "search_files", "ask_user", "update_plan"])
        XCTAssertTrue(declarations.allSatisfy { $0["parametersJsonSchema"] is [String: Any] })
        XCTAssertNil(countedRequest["systemInstruction"])
        let body = try XCTUnwrap(GeminiCountRequest.payload(messages: [system] + turns, model: "fixture"))
        XCTAssertEqual(Set(body.keys), ["generateContentRequest"])
        let request = try XCTUnwrap(body["generateContentRequest"] as? [String: Any])
        XCTAssertEqual(request["model"] as? String, "models/fixture")
        let instruction = try XCTUnwrap(request["systemInstruction"] as? [String: [[String: String]]])
        XCTAssertEqual(instruction["parts"]?.first?["text"], system.text)
        let contents = try XCTUnwrap(request["contents"] as? [[String: Any]])
        XCTAssertEqual(contents.compactMap { $0["role"] as? String }, ["user", "model", "user"])
        XCTAssertEqual(contents.compactMap { $0["parts"] as? [[String: String]] }.flatMap { $0 }.compactMap { $0["text"] },
                       turns.map(\.text))
        XCTAssertTrue(JSONSerialization.isValidJSONObject(body))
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
            let fixture = try ProviderFixture(api.rawValue, body: api.delta + api.end, openCode: true) { payload in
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
                stream = OpenAIResponsesClient(baseURL: base, apiKey: "fixture", openCodeSession: "test")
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

    func testHostedStreamsRejectMalformedCompletionFieldsAndDuplicateStarts() throws {
        let malformed: [(HostedResponseStream.Format, String)] = [
            (.chat, #"{"choices":[{"delta":[],"finish_reason":"stop"}]}"#),
            (.responses, #"{"type":"response.completed","response":{"status":true}}"#),
            (.responses, #"{"type":"response.completed","response":{"output":[{"type":"message","role":"assistant","status":[],"content":[]}]}}"#),
            (.anthropic, #"{"type":"message_start","message":{"role":"user"}}"#),
            (.anthropic, #"{"type":"message_delta","delta":false}"#)
        ]
        for (format, event) in malformed {
            var stream = HostedResponseStream(format)
            XCTAssertThrowsError(try stream.receive("data: " + event))
            XCTAssertThrowsError(try stream.validateEnd())
        }
        let start = #"data: {"type":"message_start","message":{"role":"assistant"}}"#
        var stream = HostedResponseStream(.anthropic)
        XCTAssertNil(try stream.receive(start))
        XCTAssertThrowsError(try stream.receive(start))
        var implicit = HostedResponseStream(.anthropic)
        _ = try implicit.receive(API.anthropic.delta.trimmingCharacters(in: .newlines))
        XCTAssertThrowsError(try implicit.receive(start))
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

extension ProviderIntegrationTests {
    func testHostedModelCatalogsUseProviderAuthPathsAndRejectUnavailableLists() async throws {
        for anthropic in [false, true] {
            func models(_ body: String, status: Int = 200) async throws -> [String] {
                let fixture = try ProviderFixture(anthropic ? "/v1/models" : "/models", body: body, status: status)
                defer { fixture.stop() }
                let url = try await fixture.start().absoluteString
                if anthropic {
                    return try await AnthropicClient(baseURL: url + "/v1/", apiKey: "fixture").models()
                }
                return try await OpenAICompatibleClient(baseURL: url + "/", apiKey: "fixture").models()
            }
            let catalog = try await models(#"{"data":[{"id":"one"},{"id":"two"}]}"#)
            XCTAssertEqual(catalog, ["one", "two"])
            do { _ = try await models("private body", status: 401); XCTFail("Authentication failure accepted") }
            catch let error as ProviderError {
                XCTAssertTrue(error.localizedDescription.contains("401"))
                XCTAssertFalse(error.localizedDescription.contains("private body"))
            }
            do { _ = try await models(#"{"data":[{}]}"#); XCTFail("Malformed list accepted") }
            catch is DecodingError {}
        }
    }

    func testOllamaTagsWarningsAndMetadataFailureHandling() async throws {
        let data = #"{"models":[{"name":"small","size":2048,"details":{"parameter_size":" 3B "}},{"name":"unknown"}]}"#
        let tags = try ProviderFixture("/api/tags", body: data)
        defer { tags.stop() }
        let client = OllamaClient(baseURL: try await tags.start())
        let models = try await client.models()
        XCTAssertEqual(models.map(\.id), ["small", "unknown"])
        XCTAssertTrue(models.first?.detail.hasPrefix("3B · ") == true)
        XCTAssertEqual(models.last?.detail, "")
        let choice = ModelChoice(provider: .local, id: "small")
        let unsupported = OllamaModelInfo(capabilities: [], contextLength: nil, parameterSize: "3B")
        let supported = OllamaModelInfo(capabilities: ["tools"], contextLength: nil, parameterSize: "3B")
        let notices = [nil, unsupported, supported].compactMap { LocalAgentNotice.resolve(choice: choice, chatOnly: false, info: $0) }
        XCTAssertEqual(notices, [.unknown, .unadvertised, .advertised])
        XCTAssertEqual(Set(notices.map(\.message)).count, 3)
        XCTAssertNil(LocalAgentNotice.resolve(choice: choice, chatOnly: true, info: supported))
        for path in ["/api/tags", "/api/show"] {
            let fixture = try ProviderFixture(path, body: "private body", status: 503)
            defer { fixture.stop() }
            let client = OllamaClient(baseURL: try await fixture.start())
            do {
                if path == "/api/tags" { _ = try await client.models() }
                else { _ = try await client.show(model: "fixture-model") }
                XCTFail("Ollama service error ignored")
            } catch let error as TalosError {
                XCTAssertFalse(error.localizedDescription.contains("private body"))
                XCTAssertTrue(error.localizedDescription.contains("Ollama"))
            }
        }
        XCTAssertThrowsError(try OllamaClient.decodeInfo(Data("[]".utf8)))
    }

    func testOllamaChatTitlesAreLoopbackOnlyAndUseBoundedNonStreamingGeneration() async throws {
        let remote = OllamaClient(baseURL: try XCTUnwrap(URL(string: "https://fixture.invalid")))
        let skipped = try await remote.chatTitle(model: "fixture-model", prompt: "fixture", instructions: "label", keepAlive: "1m")
        XCTAssertNil(skipped)
        for status in [200, 503] {
            let fixture = try ProviderFixture("/api/generate", body: #"{"response":"Title: Fixture summary"}"#, status: status) { body in
                XCTAssertEqual(body["prompt"] as? String, "fixture")
                XCTAssertEqual(body["system"] as? String, "label")
                XCTAssertEqual(body["keep_alive"] as? String, "1m")
                XCTAssertEqual(body["stream"] as? Bool, false)
                XCTAssertEqual(body["think"] as? Bool, false)
                XCTAssertNil(body["tools"])
                XCTAssertEqual((body["options"] as? [String: Any])?["num_predict"] as? Int, 40)
            }
            defer { fixture.stop() }
            let client = OllamaClient(baseURL: try await fixture.start())
            let title = try await client.chatTitle(model: "fixture-model", prompt: "fixture", instructions: "label", keepAlive: "1m")
            XCTAssertEqual(title, status == 200 ? "Fixture summary" : nil)
        }
    }

    func testResponsesAndOllamaSendApprovedUserImageOnly() async throws {
        let workspace = try TestWorkspace()
        defer { workspace.remove() }
        let encoded = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
        let image = workspace.root.appendingPathComponent("pixel.png")
        try XCTUnwrap(Data(base64Encoded: encoded)).write(to: image)
        let manifest = ImageLoader.fingerprints([image.path])
        let settings = GenerationSettings(temperature: 0, maxTokens: 64, reasoning: nil, keepAlive: "1m", allowImages: true)
        for api in [API.responses, .ollama] {
            let fixture = try ProviderFixture(api.rawValue, body: api.delta + api.end) { payload in
                if api == .responses {
                    let input = payload["input"] as? [[String: Any]]
                    let user = input?.first?["content"] as? [[String: String]]
                    XCTAssertEqual(user?.last?["type"], "input_image")
                    XCTAssertEqual(user?.last?["image_url"], "data:image/png;base64," + encoded)
                    let assistant = input?.last?["content"] as? [[String: String]]
                    XCTAssertEqual(assistant, [["type": "output_text", "text": " "]])
                } else {
                    let messages = payload["messages"] as? [[String: Any]]
                    XCTAssertEqual(messages?.first?["images"] as? [String], [encoded])
                    XCTAssertNil(messages?.last?["images"])
                }
            }
            defer { fixture.stop() }
            let url = try await fixture.start()
            let turns = [Role.user, .assistant].map {
                ChatTurn(role: $0, text: "", attachments: [image.path], mediaFingerprints: manifest)
            }
            let stream: AsyncThrowingStream<ModelStreamEvent, Error>
            if api == .responses {
                stream = OpenAIResponsesClient(baseURL: url.absoluteString, apiKey: "fixture")
                    .stream(model: "fixture-model", messages: turns, settings: settings)
            } else {
                let messages = turns.map { turn -> ChatMessage in
                    var message = ChatMessage(role: turn.role, text: turn.text)
                    message.attachments = turn.attachments
                    message.mediaFingerprints = turn.mediaFingerprints
                    return message
                }
                stream = OllamaClient(baseURL: url).stream(model: "fixture-model", messages: messages, settings: settings)
            }
            for try await _ in stream {}
        }
    }

    func testProviderNotesAccountsAndMalformedBaseURLErrors() async throws {
        XCTAssertTrue(Provider.allCases.allSatisfy { !$0.providerNote.isEmpty })
        XCTAssertNil(Provider.local.keyAccount)
        XCTAssertEqual(Set(Provider.allCases.compactMap(\.keyAccount)).count, 4)
        let bad = "http://["
        let settings = GenerationSettings(temperature: 0, maxTokens: 64, reasoning: nil, keepAlive: "1m")
        let chat = OpenAICompatibleClient(baseURL: bad, apiKey: "fixture")
        let anthropic = AnthropicClient(baseURL: bad, apiKey: "fixture")
        let responses = OpenAIResponsesClient(baseURL: bad, apiKey: "fixture")
        do { _ = try await chat.models(); XCTFail() } catch is ProviderError {}
        do { _ = try await anthropic.models(); XCTFail() } catch is ProviderError {}
        for stream in [chat.stream(model: "fixture", messages: [], settings: settings),
                       anthropic.stream(model: "fixture", messages: [], settings: settings),
                       responses.stream(model: "fixture", messages: [], settings: settings)] {
            do { for try await _ in stream {}; XCTFail("Invalid URL accepted") }
            catch let error as ProviderError { XCTAssertTrue(error.localizedDescription.contains("invalid")) }
        }
    }
}
