import XCTest

private actor MCPFixtureTransport: MCPTransport {
    let config = MCPServerConfig(name: "Fixture")
    let elicit: MCPElicitationBroker? = MCPElicitationBroker()
    let sampling: MCPSamplingBroker? = MCPSamplingBroker()
    private var reply = [String: Any]()

    func request(_ method: String, params: [String: Any]?) async throws -> [String: Any] {
        switch method {
        case "tools/list": return ["result": ["tools": [], "nextCursor": UUID().uuidString]]
        case "resources/list": return ["result": ["resources": Array(repeating: ["uri": "data:fixture"], count: 50_001)]]
        case "resources/templates/list": return ["result": [:]]
        case "resources/read":
            switch params?["uri"] as? String {
            case "data:binary": return ["result": ["contents": [["blob": "/wA="]]]]
            case "data:html": return ["result": ["contents": [["blob": "aGk=", "mimeType": "text/HTML"]]]]
            default: return ["result": ["contents": []]]
            }
        case "tools/call":
            switch params?["name"] as? String {
            case "content":
                let content: [[String: Any]] = [["text": "text"], ["resource": ["text": "body"]],
                    ["resource": ["uri": "a"]], ["type": "resource_link", "uri": "b"], ["type": "image"]]
                return ["result": ["content": content]]
            case "failed": return ["result": ["isError": true, "content": [["text": "failure"]]]]
            case "empty": return ["result": [:]]
            default: return [:]
            }
        default: throw MCPError.message("Unexpected method")
        }
    }

    func respond(_ object: [String: Any]) throws { reply = object }

    func invoke(_ method: String, _ params: [String: Any] = [:]) async -> [String: Any] {
        reply = [:]
        await handleServerRequest(id: "request", method: method, params: params)
        XCTAssertEqual(reply["id"] as? String, "request")
        XCTAssertEqual(reply["jsonrpc"] as? String, "2.0")
        return reply
    }
}

final class MCPTransportTests: XCTestCase {
    func testSamplingMessageContentApprovalAndHandlerReplacement() async throws {
        let transport = MCPFixtureTransport()
        let broker = try XCTUnwrap(transport.sampling)
        let method = "sampling/createMessage"
        let messages: [[String: Any]] = [
            ["role": "user", "content": "first"],
            ["role": "assistant", "content": ["type": "text", "text": "second"]],
            ["role": "user", "content": [
                ["type": "text", "text": "third"], ["type": "text", "text": "line"],
                ["type": "image", "mimeType": "image/png", "data": "YQ=="]
            ]]
        ]
        let params: [String: Any] = ["messages": messages, "systemPrompt": "fixture", "maxTokens": 50,
                                     "temperature": 0.25, "modelPreferences": ["hints": [["name": "a"], ["name": "b"]]]]
        let request = try XCTUnwrap(MCPSamplingRequest.make(serverName: "Fixture", params: params))
        XCTAssertEqual(request.promptPreview, "user: first\n\nassistant: second\n\nuser: third\nline")
        XCTAssertEqual(request.messages.last?.images.first?.mediaType, "image/png")
        XCTAssertEqual(request.messages.last?.images.first?.base64, "YQ==")
        XCTAssertEqual(request.systemPrompt, "fixture")
        XCTAssertEqual(request.modelHints, "a, b")
        XCTAssertEqual(request.maxTokens, 50)
        XCTAssertEqual(request.temperature, 0.25)
        let declined = await transport.invoke(method, params)
        XCTAssertTrue((declined["error"] as? [String: Any])?["message"] as? String == "The user declined the sampling request.")
        await broker.set { request in .accept(text: request.promptPreview, model: "approved") }
        let reply = await transport.invoke(method, params)
        let result = try XCTUnwrap(reply["result"] as? [String: Any])
        XCTAssertEqual(result["model"] as? String, "approved")
        XCTAssertEqual(result["role"] as? String, "assistant")
        XCTAssertEqual(result["stopReason"] as? String, "endTurn")
        XCTAssertEqual(result["content"] as? [String: String], ["type": "text", "text": request.promptPreview])
        await broker.set { _ in .cancel }
        let cancelled = await transport.invoke(method, params)
        XCTAssertEqual((cancelled["error"] as? [String: Any])?["code"] as? Int, -1)
        await broker.set { _ in .failure("unavailable") }
        let failure = await transport.invoke(method, params)
        XCTAssertEqual((failure["error"] as? [String: Any])?["message"] as? String, "unavailable")
    }

    func testMalformedSamplingNeverReachesHandler() async {
        let transport = MCPFixtureTransport()
        await transport.sampling?.set { _ in XCTFail("Malformed input reached the model bridge"); return .decline }
        let messages = [["role": "user", "content": "fixture"]]
        let invalid: [[String: Any]] = [
            [:], ["messages": []], ["messages": [["content": "no role"]]],
            ["messages": [["role": "system", "content": "wrong role"]]],
            ["messages": [["role": "user", "content": ["type": "unsupported"]]]],
            ["messages": messages, "maxTokens": Int.min], ["messages": messages, "maxTokens": false],
            ["messages": messages, "maxTokens": 1.5], ["messages": messages, "temperature": Double.infinity]
        ]
        for params in invalid {
            let reply = await transport.invoke("sampling/createMessage", params)
            XCTAssertEqual((reply["error"] as? [String: Any])?["code"] as? Int, -32602)
        }
    }

    func testUnsupportedFormsAndInvalidAnswersAreDeclined() async throws {
        let transport = MCPFixtureTransport()
        let method = "elicitation/create"
        await transport.elicit?.set { _ in
            XCTFail("Invalid form reached the user")
            return .cancel
        }
        let schemas: [[String: Any]] = [
            [:], ["properties": [:], "required": ["missing"]],
            ["properties": [:], "required": true],
            ["type": "array", "properties": [:]],
            ["properties": ["x": 1]], ["properties": ["x": ["type": "object"]]],
            ["properties": ["x": ["type": "string", "enum": ["a", "a"]]]],
            ["properties": ["x": ["type": "integer", "enum": [1, 2]]]]
        ]
        for schema in schemas {
            let reply = await transport.invoke(method, ["requestedSchema": schema])
            XCTAssertEqual((reply["result"] as? [String: Any])?["action"] as? String, "decline")
        }
        let schema: [String: Any] = ["properties": ["x": ["type": "integer"]], "required": ["x"]]
        for value in ["", "1.2", "NaN"] {
            await transport.elicit?.set { _ in .init(action: .accept, content: ["x": value]) }
            let reply = await transport.invoke(method, ["requestedSchema": schema])
            let result = try XCTUnwrap(reply["result"] as? [String: Any])
            XCTAssertEqual(result["action"] as? String, "decline")
            XCTAssertTrue((result["content"] as? [String: Any])?.isEmpty == true)
        }
    }

    func testElicitationUsesCurrentHandlerAndSendsOnlyTypedSchemaFields() async throws {
        let transport = MCPFixtureTransport()
        let schema: [String: Any] = ["properties": [
            "rate": ["type": "number"], "count": ["type": "integer"], "ready": ["type": "boolean"],
            "mode": ["type": "string", "enum": ["a", "b"]], "label": ["type": "string"]
        ], "required": ["count"]]
        let method = "elicitation/create"
        let declined = await transport.invoke(method)
        XCTAssertEqual((declined["result"] as? [String: Any])?["action"] as? String, "decline")
        await transport.elicit?.set { request in
            XCTAssertEqual(request.fields.map(\.name), ["count", "label", "mode", "rate", "ready"])
            XCTAssertEqual(request.fields.first?.required, true)
            return .init(action: .accept, content: ["rate": "1.25", "count": "4", "ready": "true",
                                                   "mode": "b", "label": "text", "extra": "ignore"])
        }
        let response = await transport.invoke(method, ["requestedSchema": schema])
        let result = try XCTUnwrap(response["result"] as? [String: Any])
        let content = try XCTUnwrap(result["content"] as? [String: Any])
        XCTAssertEqual(result["action"] as? String, "accept")
        XCTAssertEqual(content["rate"] as? Double, 1.25)
        XCTAssertEqual(content["count"] as? Int, 4)
        XCTAssertEqual(content["ready"] as? Bool, true)
        XCTAssertEqual(content["mode"] as? String, "b")
        XCTAssertEqual(content["label"] as? String, "text")
        XCTAssertNil(content["extra"])
        let roots = await transport.invoke("roots/list")
        XCTAssertEqual((roots["result"] as? [String: [String]])?["roots"], [])
        let unsupported = await transport.invoke("unknown")
        XCTAssertEqual((unsupported["error"] as? [String: Any])?["code"] as? Int, -32601)
    }

    func testPaginationBoundsContentFallbackAndToolErrors() async throws {
        let transport = MCPFixtureTransport()
        let text = try await transport.callTool(name: "content", arguments: [:])
        XCTAssertEqual(text, "text\nbody\na\nb")
        let empty = try await transport.callTool(name: "empty", arguments: [:])
        XCTAssertEqual(empty, "No text or structured content.")
        let binary = try await transport.readResource(uri: "data:binary")
        XCTAssertNil(binary.text)
        XCTAssertEqual(binary.byteCount, 2)
        let html = try await transport.readResource(uri: "data:html")
        XCTAssertTrue(html.isHTML)
        XCTAssertEqual(html.text, "hi")
        XCTAssertEqual(html.byteCount, 2)
        do { _ = try await transport.listTools(); XCTFail() }
        catch { XCTAssertTrue(error.localizedDescription.contains("page limit")) }
        do { _ = try await transport.listResources(); XCTFail() }
        catch { XCTAssertTrue(error.localizedDescription.contains("too many")) }
        do { _ = try await transport.listResourceTemplates(); XCTFail() }
        catch { XCTAssertTrue(error.localizedDescription.contains("invalid")) }
        do { _ = try await transport.readResource(uri: "missing"); XCTFail() }
        catch { XCTAssertTrue(error.localizedDescription.contains("no resource content")) }
        do { _ = try await transport.callTool(name: "failed", arguments: [:]); XCTFail() }
        catch { XCTAssertEqual(error.localizedDescription, "failure") }
        do { _ = try await transport.callTool(name: "absent", arguments: [:]); XCTFail() }
        catch { XCTAssertTrue(error.localizedDescription.contains("No result")) }
    }

    func testHTTPRejectsInvalidRepliesAndStoppedConnections() async throws {
        let session = MockHTTPProtocol.session()
        defer { session.invalidateAndCancel() }
        let endpoint = try XCTUnwrap(URL(string: "https://mcp.invalid"))
        for (status, body, reason) in [
            (200, #"{"id":true,"result":{}}"#, "no matching"),
            (200, #"{"id":1.5,"result":{}}"#, "no matching"),
            (200, #"{"id":"1","result":{}}"#, "no matching"),
            (200, #"{"id":1,"error":{"message":"unavailable"}}"#, "unavailable"),
            (200, #"{"id":1,"result":[]}"#, "handshake"),
            (503, "", "503"),
            (204, "", "no matching")
        ] {
            let client = MCPHTTPClient(config: .init(name: "Fixture"), endpoint: endpoint, session: session)
            MockHTTPProtocol.registry.set { _ in MockHTTPResponse(status, data: Data(body.utf8)) }
            do {
                try await client.start()
                XCTFail("Invalid initialize response was accepted")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains(reason), error.localizedDescription)
            }
            await client.stop()
            do {
                _ = try await client.listTools()
                XCTFail("Stopped client sent another request")
            } catch is CancellationError {}
        }
    }

    func testEventStreamDispatchesServerRequestAndMatchesMultilineReply() async throws {
        let session = MockHTTPProtocol.session()
        defer { session.invalidateAndCancel() }
        let client = MCPHTTPClient(config: .init(name: "Fixture"), endpoint: URL(string: "https://mcp.invalid")!, session: session)
        let acknowledgement = expectation(description: "server ping answered")
        MockHTTPProtocol.registry.set { request in
            let body = try MockHTTPProtocol.body(request)
            if body["id"] as? String == "ping" {
                XCTAssertEqual(request.value(forHTTPHeaderField: "Mcp-Session-Id"), "fixture")
                XCTAssertNotNil(body["result"])
                acknowledgement.fulfill()
                return MockHTTPResponse(202, data: Data())
            }
            let id = try XCTUnwrap(body["id"] as? Int)
            let events = """
            : keepalive

            data: {"id":true,"result":{"tools":[{"name":"unrelated"}]}}

            data: {"method":"ping","id":"ping"}

            data: {"id":\(id + 1),"result":{}}

            event: message
            data: {"jsonrpc":"2.0","id":\(id),
            data: "result":{"tools":[{"name":"streamed"}]}}

            """
            return MockHTTPResponse(data: Data(events.utf8), headers: [
                "Content-Type": "text/event-stream; charset=utf-8", "Mcp-Session-Id": "fixture"
            ])
        }
        let tools = try await client.listTools()
        XCTAssertEqual(tools.map(\.name), ["streamed"])
        await fulfillment(of: [acknowledgement], timeout: 1)
    }
}
