import Foundation
import Network
import XCTest

/// Real HTTP discovery and WebSocket framing, with scripted browser replies.
/// Each instance binds two ephemeral IPv4 loopback ports. No Chrome process,
/// user profile, DNS lookup or shared URLSession interception is involved.
private final class CDPFixture: @unchecked Sendable {
    static let page = "https://example.invalid/form"
    typealias Object = [String: Any]
    private let queue = DispatchQueue(label: "Talos.CDPFixture")
    private let http: NWListener
    private let socket: NWListener
    private let respond: (String, Object) -> Object?
    private var connections: [NWConnection] = []

    init(respond: @escaping (String, Object) -> Object?) throws {
        func parameters() -> NWParameters {
            let config = NWParameters.tcp
            config.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            return config
        }
        let config = parameters()
        let options = NWProtocolWebSocket.Options()
        options.autoReplyPing = true
        config.defaultProtocolStack.applicationProtocols.insert(options, at: 0)
        socket = try NWListener(using: config)
        http = try NWListener(using: parameters())
        self.respond = respond
    }

    private func start(_ listener: NWListener, webSocket: Bool) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            listener.newConnectionHandler = { [weak self] connection in
                guard let self else { connection.cancel(); return }
                self.connections.append(connection)
                connection.start(queue: self.queue)
                if webSocket { self.receive(connection) }
                else { self.discover(connection) }
            }
            listener.stateUpdateHandler = { [weak listener] state in
                switch state {
                case .ready:
                    listener?.stateUpdateHandler = nil
                    guard let port = listener?.port else {
                        continuation.resume(throwing: URLError(.cannotConnectToHost))
                        return
                    }
                    continuation.resume(returning: "127.0.0.1:\(port.rawValue)")
                case .failed(let error):
                    listener?.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    func start() async throws -> String {
        _ = try await start(socket, webSocket: true)
        return "http://" + (try await start(http, webSocket: false))
    }

    func stop() {
        socket.cancel()
        http.cancel()
        queue.sync {
            for connection in connections { connection.cancel() }
            connections.removeAll()
        }
    }

    private func discover(_ connection: NWConnection, _ buffer: Data = Data()) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, _, _ in
            guard let self, let data, let port = self.socket.port, buffer.count < 8192 else {
                connection.cancel()
                return
            }
            let request = buffer + data
            guard request.range(of: Data("\r\n\r\n".utf8)) != nil else {
                self.discover(connection, request)
                return
            }
            let line = String(decoding: request.prefix(80), as: UTF8.self)
            let ws = "ws://127.0.0.1:\(port.rawValue)/page"
            let status = line.hasPrefix("GET /unavailable/json/list ") ? 503 : 200
            let rows = [
                ["id": "missing-socket"],
                ["id": "worker", "type": "worker", "title": "Ignore me", "webSocketDebuggerUrl": ws],
                ["id": "tab", "type": "page", "title": "Fixture", "url": Self.page, "webSocketDebuggerUrl": ws]
            ]
            let body = line.hasPrefix("GET /malformed/json/list ") ? Data("{}".utf8)
                : try! JSONSerialization.data(withJSONObject: rows)
            let head = "HTTP/1.1 \(status) Fixture\r\nContent-Type: application/json\r\n"
                + "Content-Length: \(body.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in connection.cancel() })
        }
    }

    private func receive(_ connection: NWConnection, delayedID: Int? = nil) {
        connection.receiveMessage { [weak self] data, context, _, _ in
            guard let self, let data,
                  let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition)
                    as? NWProtocolWebSocket.Metadata,
                  metadata.opcode == .text else { connection.cancel(); return }
            guard let message = try? JSONSerialization.jsonObject(with: data) as? Object,
                  let id = message["id"] as? Int,
                  let method = message["method"] as? String,
                  let params = message["params"] as? Object else {
                XCTFail("Invalid CDP request")
                connection.cancel()
                return
            }
            guard var result = self.respond(method, params) else { connection.cancel(); return }
            if let delayedID {
                self.send(["id": delayedID, "result": ["result": ["value": "late"]]], on: connection, binary: false)
            }
            // An empty fixture response holds this reply until the next request.
            if result.isEmpty {
                self.receive(connection, delayedID: id)
                return
            }
            result["id"] = id
            // Unsolicited events must not satisfy pending requests. Exercise
            // both text and binary replies through URLSession's receive loop.
            self.send(["method": "Page.loadEventFired"], on: connection, binary: false)
            if id == 1 {
                self.send(["id": true, "error": ["message": "Boolean ID"]], on: connection, binary: false)
                self.send(["id": 1.5, "error": ["message": "Fractional ID"]], on: connection, binary: false)
            }
            self.send(result, on: connection, binary: id.isMultiple(of: 2))
            self.receive(connection)
        }
    }

    private func send(_ object: Object, on connection: NWConnection, binary: Bool) {
        let metadata = NWProtocolWebSocket.Metadata(opcode: binary ? .binary : .text)
        let context = NWConnection.ContentContext(identifier: UUID().uuidString, metadata: [metadata])
        let data = try! JSONSerialization.data(withJSONObject: object)
        connection.send(content: data, contentContext: context, isComplete: true,
                        completion: .contentProcessed { _ in })
    }

    static func value(_ value: Any) -> Object { ["result": ["result": ["value": value]]] }
}

final class CDPClientTests: XCTestCase {
    private func fails<T>(_ message: String, file: StaticString = #filePath, line: UInt = #line,
                          _ body: () async throws -> T) async {
        do {
            _ = try await body()
            XCTFail("Expected \(message)", file: file, line: line)
        } catch {
            XCTAssertTrue(error.localizedDescription.contains(message), error.localizedDescription, file: file, line: line)
        }
    }

    func testDiscoveryValidationAndTargetSelection() async throws {
        let fixture = try CDPFixture { _, _ in XCTFail("Unexpected action"); return nil }
        defer { fixture.stop() }
        let endpoint = try await fixture.start()
        let controller = CDPController()
        let status = try await controller.perform(action: "status", endpoint: " \(endpoint.dropFirst(7))/// ")
        XCTAssertEqual(status.output, "Chrome debugging endpoint \(endpoint)\n- page: Fixture — \(CDPFixture.page)")
        let targets = try await CDPController.targets(endpoint: endpoint)
        XCTAssertEqual(targets.map(\.id), ["worker", "tab"])
        await fails("not exposing") { try await CDPController.targets(endpoint: endpoint + "/unavailable") }
        await fails("unreadable target list") { try await CDPController.targets(endpoint: endpoint + "/malformed") }
        for (action, error) in [("missing", "Unknown browser_cdp"), ("navigate", "requires a url"),
                                ("eval", "requires an expression"), ("type", "requires selector and text")] {
            await fails(error) { try await controller.perform(action: action, endpoint: endpoint) }
        }
        await fails("exactly one Chrome page") {
            try await controller.perform(action: "read", endpoint: endpoint, expectedURL: "https://example.invalid/other")
        }
    }

    func testGuardedActionsSnapshotRenderingAndNavigation() async throws {
        let page = CDPFixture.page
        let fixture = try CDPFixture { method, params in
            if method == "Page.navigate" {
                XCTAssertEqual(params["url"] as? String, page)
                return ["result": ["frameId": "main"]]
            }
            XCTAssertEqual(method, "Runtime.evaluate")
            XCTAssertEqual(params["awaitPromise"] as? Bool, true)
            XCTAssertEqual(params["returnByValue"] as? Bool, true)
            let script = params["expression"] as? String ?? ""
            if script == "location.href" { return CDPFixture.value(page) }
            if script == "document.readyState" { return CDPFixture.value("complete") }
            if script.contains("el.click()") {
                XCTAssertTrue(script.contains("The active page changed."))
                XCTAssertTrue(script.contains(#"const wanted = "Tap \"here\"";"#))
                return CDPFixture.value(["ok": true, "label": "Save"])
            }
            if script.contains("el.dispatchEvent") {
                XCTAssertTrue(script.contains("The active page changed."))
                XCTAssertTrue(script.contains(#"const wanted = "A\n🍎";"#))
                return CDPFixture.value(["ok": true, "tag": "input"])
            }
            XCTAssertTrue(script.contains("function cssPath"))
            let snapshot: CDPFixture.Object = [
                "title": "Form", "url": page, "text": String(repeating: "x", count: 18_010),
                "elements": [["tag": "button", "text": "Save", "selector": "#save"],
                             ["tag": "input", "type": "Password", "text": "redact-me", "selector": "#password"]]
            ]
            return CDPFixture.value(snapshot)
        }
        defer { fixture.stop() }
        let endpoint = try await fixture.start()
        let controller = CDPController()
        let read = try await controller.perform(action: "read", endpoint: endpoint, expectedURL: page)
        XCTAssertTrue(read.output.contains(#"[0] button "Save" selector=#save"#))
        XCTAssertFalse(read.output.contains("redact-me"))
        XCTAssertTrue(read.output.hasSuffix(String(repeating: "x", count: 18_000) + "\n…"))
        let click = try await controller.perform(action: "click", endpoint: endpoint, expectedURL: page, text: "Tap \"here\"")
        XCTAssertEqual(click.output, "Clicked Save. Read the current page to verify the result.")
        let typed = try await controller.perform(action: "type", endpoint: endpoint, expectedURL: page,
                                                 selector: "#name", text: "A\n🍎")
        XCTAssertEqual(typed.output, "Typed 3 characters into input.")
        let navigated = try await controller.perform(action: "navigate", endpoint: endpoint, url: page)
        XCTAssertTrue(navigated.output.hasPrefix("Navigated to \(page)\n\nChrome page"))
    }
}

extension CDPClientTests {
    func testEvaluationResultFormattingAndScreenshotAttachment() async throws {
        let png = Data([137, 80, 78, 71, 13, 10, 26, 10])
        let fixture = try CDPFixture { method, params in
            if method == "Page.captureScreenshot" {
                XCTAssertEqual(params["format"] as? String, "png")
                XCTAssertEqual(params["captureBeyondViewport"] as? Bool, false)
                return ["result": ["data": png.base64EncodedString()]]
            }
            let expression = params["expression"] as? String ?? ""
            switch expression {
            case "undefined": return ["result": [:]]
            case "describe": return ["result": ["result": ["description": "Function"]]]
            case "scalar": return CDPFixture.value(42)
            case "array": return CDPFixture.value(["first", "second"])
            default:
                if expression.contains("el.click()") { return CDPFixture.value(["ok": true]) }
                XCTAssertTrue(expression.contains("function cssPath"))
                return CDPFixture.value([String: String]())
            }
        }
        defer { fixture.stop() }
        let endpoint = try await fixture.start()
        let controller = CDPController()
        for (expression, expected) in [("undefined", "undefined"), ("describe", "Function"), ("scalar", "42")] {
            let result = try await controller.perform(action: "eval", endpoint: endpoint, expression: expression)
            XCTAssertEqual(result.output, expected)
        }
        let array = try await controller.perform(action: "eval", endpoint: endpoint, expression: "array")
        XCTAssertEqual(try JSONDecoder().decode([String].self, from: Data(array.output.utf8)), ["first", "second"])
        let clicked = try await controller.perform(action: "click", endpoint: endpoint, selector: "#next")
        XCTAssertTrue(clicked.output.hasPrefix("Clicked element.\n\nChrome page"))
        XCTAssertTrue(clicked.output.contains("None found.") && clicked.output.contains("No page text."))
        let shot = try await controller.perform(action: "screenshot", endpoint: endpoint)
        let path = try XCTUnwrap(shot.attachment)
        let file = URL(fileURLWithPath: path)
        defer { try? FileManager.default.removeItem(at: file) }
        XCTAssertEqual(file.pathExtension, "png")
        XCTAssertEqual(try Data(contentsOf: file), png)
        XCTAssertTrue(shot.output.contains(path))
    }

    func testChangedPageAndBrowserFailuresAreReported() async throws {
        let fixture = try CDPFixture { method, params in
            if method == "Page.captureScreenshot" { return ["result": ["data": "!!invalid!!"]] }
            if method == "Page.navigate" { return ["result": ["errorText": "blocked"]] }
            let script = params["expression"] as? String ?? ""
            switch script {
            case "location.href": return CDPFixture.value("https://example.invalid/different")
            case "protocol": return ["error": ["message": "Protocol failure"]]
            case "throw": return ["result": ["exceptionDetails": ["exception": ["description": "JS exception"]]]]
            case "syntax": return ["result": ["exceptionDetails": ["text": "JS syntax"]]]
            default:
                if script.contains("function cssPath") { return CDPFixture.value("wrong shape") }
                XCTAssertFalse(script.contains("The active page changed."), "A stale page received an action")
                return CDPFixture.value(["ok": false, "error": "No matching element."])
            }
        }
        defer { fixture.stop() }
        let endpoint = try await fixture.start()
        let controller = CDPController()
        await fails("Chrome page changed") {
            try await controller.perform(action: "click", endpoint: endpoint, expectedURL: CDPFixture.page, selector: "#save")
        }
        for (expression, message) in [("protocol", "Protocol failure"), ("throw", "JS exception"), ("syntax", "JS syntax")] {
            await fails(message) { try await controller.perform(action: "eval", endpoint: endpoint, expression: expression) }
        }
        for (action, message) in [("navigate", "could not navigate: blocked"), ("read", "unreadable page snapshot"),
                                  ("click", "No matching element"), ("type", "No matching element"),
                                  ("screenshot", "no screenshot data")] {
            await fails(message) {
                try await controller.perform(action: action, endpoint: endpoint, url: CDPFixture.page,
                                             selector: "#absent", text: "test")
            }
        }
    }

    func testDisconnectFailsOutstandingRequestAndCloseIsIdempotent() async throws {
        let fixture = try CDPFixture { _, _ in nil }
        defer { fixture.stop() }
        let endpoint = try await fixture.start()
        let targets = try await CDPController.targets(endpoint: endpoint)
        let tab = try CDPController.pageTarget(in: targets, expectedURL: nil)
        let client = CDPClient(webSocketURL: tab.webSocketURL)
        await fails("Not connected") { try await client.evaluate("before") }
        try await client.connect()
        await fails("closed the CDP connection") { try await client.evaluate("disconnect") }
        await client.close()
        await client.close()
        await fails("Not connected") { try await client.evaluate("after") }
    }

    func testCancellationRemovesOnlyThatRequestAndIgnoresLateReplies() async throws {
        let received = expectation(description: "Request reached the socket")
        let cancelled = expectation(description: "Cancellation resumed the caller before a reply")
        let fixture = try CDPFixture { _, params in
            let expression = params["expression"] as? String
            XCTAssertNotEqual(expression, "pre-cancelled")
            if expression == "pending" { received.fulfill(); return [:] }
            return CDPFixture.value("still connected")
        }
        defer { fixture.stop() }
        let endpoint = try await fixture.start()
        let targets = try await CDPController.targets(endpoint: endpoint)
        let client = CDPClient(webSocketURL: try CDPController.pageTarget(in: targets, expectedURL: nil).webSocketURL)
        try await client.connect()
        let preCancelled = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            do { _ = try await client.evaluate("pre-cancelled"); return false }
            catch { return error is CancellationError }
        }.value
        XCTAssertTrue(preCancelled)
        let pending = Task {
            defer { cancelled.fulfill() }
            do { _ = try await client.evaluate("pending"); XCTFail("Cancelled request returned a result") }
            catch { XCTAssertTrue(error is CancellationError, error.localizedDescription) }
        }
        await fulfillment(of: [received], timeout: 3)
        pending.cancel()
        await fulfillment(of: [cancelled], timeout: 3)
        let result = try await client.evaluate("follow-up") as? String
        XCTAssertEqual(result, "still connected")
        await client.close()
        await pending.value
    }

    func testSuccessfulReplyCancelsTimeoutImmediately() async throws {
        let stopped = expectation(description: "Thirty-second timeout was cancelled")
        let fixture = try CDPFixture { _, _ in CDPFixture.value("ok") }
        defer { fixture.stop() }
        let endpoint = try await fixture.start()
        let targets = try await CDPController.targets(endpoint: endpoint)
        let tab = try CDPController.pageTarget(in: targets, expectedURL: nil)
        let client = CDPClient(webSocketURL: tab.webSocketURL) {
            do { try await Task.sleep(for: .seconds(30)) }
            catch { XCTAssertTrue(Task.isCancelled); stopped.fulfill(); throw error }
        }
        try await client.connect()
        let result = try await client.evaluate("fixture") as? String
        XCTAssertEqual(result, "ok")
        await fulfillment(of: [stopped], timeout: 3)
        await client.close()
    }

    func testReconnectFailsOldRequestsWithoutClosingTheNewSocket() async throws {
        let received = expectation(description: "First connection is waiting for a response")
        let fixture = try CDPFixture { _, params in
            if params["expression"] as? String == "pending" { received.fulfill(); return [:] }
            return CDPFixture.value("new socket")
        }
        defer { fixture.stop() }
        let endpoint = try await fixture.start()
        let targets = try await CDPController.targets(endpoint: endpoint)
        let tab = try CDPController.pageTarget(in: targets, expectedURL: nil)
        let client = CDPClient(webSocketURL: tab.webSocketURL)
        try await client.connect()
        let old = Task { try await client.evaluate("pending") as? String }
        await fulfillment(of: [received], timeout: 3)
        try await client.connect()
        let result = try await client.evaluate("next") as? String
        XCTAssertEqual(result, "new socket")
        await fails("CDP connection closed") { try await old.value }
        await client.close()
        try await client.connect()
        let reopened = try await client.evaluate("reopened") as? String
        XCTAssertEqual(reopened, "new socket")
        await client.close()
    }
}
