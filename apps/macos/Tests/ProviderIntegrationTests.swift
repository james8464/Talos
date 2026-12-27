import Foundation
import Network
import XCTest

/// Single-use HTTP server on an ephemeral loopback port. No provider account required.
private final class ProviderFixture {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "Talos.ProviderFixture")
    private var connection: NWConnection?
    private let response: Data
    private let disconnected: XCTestExpectation?
    private let path: String
    private let checkPayload: (([String: Any]) -> Void)?

    init(_ path: String, body: String, status: Int = 200, headers: String = "",
         disconnected: XCTestExpectation? = nil, checkPayload: (([String: Any]) -> Void)? = nil) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        self.path = path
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
            XCTAssertEqual(payload?["model"] as? String, "fixture-model")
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

        func stream(_ url: URL) -> AsyncThrowingStream<ModelStreamEvent, Error> {
            let settings = GenerationSettings(temperature: 0, maxTokens: 64, reasoning: nil, keepAlive: "1m")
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
            let fixture = try ProviderFixture(api.rawValue, body: api.delta + api.end)
            defer { fixture.stop() }
            let url = try await fixture.start()
            var reply = ""
            for try await event in api.stream(url) {
                if case .text(let text) = event { reply += text }
            }
            XCTAssertEqual(reply, "hello 🌲")
        }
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
