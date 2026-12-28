import Foundation

struct CDPTarget: Sendable {
    let id: String
    let title: String
    let url: String
    let type: String
    let webSocketURL: URL
}

struct CDPElementInfo: Sendable {
    let tag: String
    let type: String
    let text: String
    let selector: String
}

struct CDPPageSnapshot: Sendable {
    let title: String
    let url: String
    let text: String
    let elements: [CDPElementInfo]
}

struct CDPResult: Sendable {
    let output: String
    var attachment: String? = nil
}

enum CDPError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self {
        case .message(let value): return value
        }
    }
}

/// One Chrome DevTools Protocol connection to a browser tab. The debugging
/// endpoint advertises a WebSocket URL per target. Keep request IDs unique
/// across reconnects so a delayed reply cannot complete a newer command.
actor CDPClient {
    private struct Request {
        let continuation: CheckedContinuation<[String: Any], Error>
        let timeout: Task<Void, Never>
    }

    private let webSocketURL: URL
    private let session: URLSession
    private let waitForTimeout: @Sendable () async throws -> Void
    private var task: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var pending: [Int: Request] = [:]
    private var nextID = 1

    init(webSocketURL: URL, session: URLSession = .shared,
         waitForTimeout: @escaping @Sendable () async throws -> Void = { try await Task.sleep(for: .seconds(30)) }) {
        self.webSocketURL = webSocketURL
        self.session = session
        self.waitForTimeout = waitForTimeout
    }

    func connect() async throws {
        try Task.checkCancellation()
        close()
        let task = session.webSocketTask(with: webSocketURL)
        self.task = task
        task.resume()
        receiveTask = Task { [weak self] in
            await self?.readLoop(task)
        }
    }

    func close() {
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        receiveTask?.cancel()
        receiveTask = nil
        failPending(CDPError.message("CDP connection closed."))
    }

    func send(_ method: String, _ params: [String: Any] = [:]) async throws -> [String: Any] {
        try Task.checkCancellation()
        guard let task else {
            throw CDPError.message("Not connected to Chrome.")
        }
        let id = nextID
        nextID += 1
        let payload: [String: Any] = [
            "id": id,
            "method": method,
            "params": params,
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        guard let text = String(data: data, encoding: .utf8) else {
            throw CDPError.message("Could not encode a CDP message.")
        }

        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                let timeout = Task { [weak self, waitForTimeout] in
                    do { try await waitForTimeout() } catch { return }
                    await self?.resolve(id, .failure(CDPError.message("Chrome did not answer \(method) in time.")))
                }
                pending[id] = Request(continuation: continuation, timeout: timeout)
                Task { [weak self] in await self?.write(text, id: id, to: task) }
            }
        } onCancel: {
            Task { await self.resolve(id, .failure(CancellationError())) }
        }
    }

    private func write(_ text: String, id: Int, to socket: URLSessionWebSocketTask) async {
        guard pending[id] != nil, task === socket else { return }
        do { try await socket.send(.string(text)) }
        catch { resolve(id, .failure(error)) }
    }

    func evaluate(_ expression: String) async throws -> Any? {
        let response = try await send("Runtime.evaluate", [
            "expression": expression,
            "returnByValue": true,
            "awaitPromise": true,
        ])
        if let exception = response["exceptionDetails"] as? [String: Any] {
            let message = (exception["exception"] as? [String: Any])?["description"] as? String
                ?? (exception["text"] as? String)
                ?? "JavaScript failed."
            throw CDPError.message(message)
        }
        guard let result = response["result"] as? [String: Any] else { return nil }
        if let value = result["value"] { return value }
        return result["description"]
    }

    // Never read a password or hidden input value into a model-visible label.
    private static let labelScript = """
    function label(el) {
      if (el.type === "password" || el.type === "hidden") { return ""; }
      return String(el.innerText || el.value || el.getAttribute("aria-label") ||
        el.getAttribute("placeholder") || "").trim().slice(0, 200);
    }
    """

    private func pageGuard(_ expectedURL: String?) -> String {
        guard let expectedURL else { return "" }
        return "if (location.href !== \(jsonString(expectedURL))) { throw new Error('The active page changed.'); }"
    }

    func snapshot(expectedURL: String? = nil) async throws -> CDPPageSnapshot {
        let script = """
        (() => {
          \(pageGuard(expectedURL))
          \(Self.labelScript)
          function cssPath(node) {
            if (!node || node.nodeType !== 1) { return ""; }
            if (node.id) { return "#" + CSS.escape(node.id); }
            const parts = [];
            let el = node;
            while (el && el.nodeType === 1 && parts.length < 6) {
              let part = el.tagName.toLowerCase();
              if (typeof el.className === "string" && el.className.trim()) {
                part += "." + CSS.escape(el.className.trim().split(/\\s+/)[0]);
              }
              const parent = el.parentElement;
              if (parent) {
                const same = Array.from(parent.children).filter(c => c.tagName === el.tagName);
                if (same.length > 1) { part += ":nth-of-type(" + (same.indexOf(el) + 1) + ")"; }
              }
              parts.unshift(part);
              el = parent;
            }
            return parts.join(" > ");
          }
          const nodes = Array.from(document.querySelectorAll(
            'a,button,input,textarea,select,[role="button"],[contenteditable="true"]'
          )).slice(0, 250);
          const elements = nodes.map((el) => ({
            tag: el.tagName.toLowerCase(),
            type: el.getAttribute("type") || "",
            text: label(el),
            selector: cssPath(el)
          }));
          return {
            title: document.title || "",
            url: location.href,
            text: (document.body ? document.body.innerText : "").slice(0, 18000),
            elements: elements
          };
        })()
        """
        let value = try await evaluate(script)
        guard let object = value as? [String: Any] else {
            throw CDPError.message("Chrome returned an unreadable page snapshot.")
        }
        return Self.decodeSnapshot(object)
    }

    static func decodeSnapshot(_ object: [String: Any]) -> CDPPageSnapshot {
        let elements = (object["elements"] as? [[String: Any]] ?? []).map { item in
            let type = item["type"] as? String ?? ""
            let sensitive = ["password", "hidden"].contains(type.lowercased())
            return CDPElementInfo(
                tag: item["tag"] as? String ?? "",
                type: type,
                text: sensitive ? "" : (item["text"] as? String ?? ""),
                selector: item["selector"] as? String ?? ""
            )
        }
        return CDPPageSnapshot(
            title: object["title"] as? String ?? "",
            url: object["url"] as? String ?? "",
            text: object["text"] as? String ?? "",
            elements: elements
        )
    }

    func navigate(to url: String) async throws -> CDPPageSnapshot {
        let navigation = try await send("Page.navigate", ["url": url])
        if let error = navigation["errorText"] as? String, !error.isEmpty {
            throw CDPError.message("Chrome could not navigate: \(error)")
        }
        for _ in 0..<60 {
            try await Task.sleep(nanoseconds: 200_000_000)
            if let state = try? await evaluate("document.readyState") as? String,
               state == "complete" {
                break
            }
        }
        try await Task.sleep(nanoseconds: 200_000_000)
        return try await snapshot()
    }

    func click(selector: String?, text: String?, expectedURL: String? = nil) async throws -> String {
        let encodedSelector = selector.map(jsonString) ?? "null"
        let encodedText = text.map(jsonString) ?? "null"
        let script = """
        (() => {
          \(pageGuard(expectedURL))
          \(Self.labelScript)
          const selector = \(encodedSelector);
          const wanted = \(encodedText);
          let el = selector ? document.querySelector(selector) : null;
          if (!el && wanted) {
            const candidates = Array.from(document.querySelectorAll(
              'a,button,[role="button"],input[type="submit"],input[type="button"]'
            ));
            el = candidates.find((candidate) =>
              label(candidate).includes(wanted)
            ) || null;
          }
          if (!el) { return { ok: false, error: "No matching element." }; }
          if (el.matches(":disabled")) { return { ok: false, error: "The element is disabled." }; }
          const name = label(el) || el.tagName;
          el.scrollIntoView({ block: "center" });
          el.click();
          return { ok: true, label: name };
        })()
        """
        let value = try await evaluate(script)
        guard let object = value as? [String: Any], object["ok"] as? Bool == true else {
            let message = (value as? [String: Any])?["error"] as? String ?? "Click failed."
            throw CDPError.message(message)
        }
        return "Clicked \(object["label"] as? String ?? "element")."
    }

    func type(selector: String, text: String, expectedURL: String? = nil) async throws -> String {
        let script = """
        (() => {
          \(pageGuard(expectedURL))
          const el = document.querySelector(\(jsonString(selector)));
          if (!el) { return { ok: false, error: "No matching element." }; }
          const input = el instanceof HTMLInputElement;
          const textarea = el instanceof HTMLTextAreaElement;
          const types = ["text", "email", "url", "tel", "search", "password", "number"];
          if (el.matches(":disabled") || el.readOnly || (input && !types.includes(el.type)) ||
              (!input && !textarea && !el.isContentEditable)) {
            return { ok: false, error: "The selected element is not editable." };
          }
          const wanted = \(jsonString(text));
          el.focus();
          if (input || textarea) {
            const proto = input ? HTMLInputElement.prototype : HTMLTextAreaElement.prototype;
            Object.getOwnPropertyDescriptor(proto, "value").set.call(el, wanted);
          } else {
            el.textContent = wanted;
          }
          el.dispatchEvent(new Event("input", { bubbles: true }));
          el.dispatchEvent(new Event("change", { bubbles: true }));
          const actual = input || textarea ? el.value : el.textContent;
          if (!el.isConnected || actual !== wanted) {
            return { ok: false, error: "Could not verify the field value after typing." };
          }
          return { ok: true, tag: el.tagName.toLowerCase() };
        })()
        """
        let value = try await evaluate(script)
        guard let object = value as? [String: Any], object["ok"] as? Bool == true else {
            let message = (value as? [String: Any])?["error"] as? String ?? "Typing failed."
            throw CDPError.message(message)
        }
        return "Typed \(text.count) characters into \(object["tag"] as? String ?? "element")."
    }

    func screenshot() async throws -> String {
        let response = try await send("Page.captureScreenshot", [
            "format": "png",
            "captureBeyondViewport": false,
        ])
        guard let base64 = response["data"] as? String,
              let data = Data(base64Encoded: base64) else {
            throw CDPError.message("Chrome returned no screenshot data.")
        }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("talos-cdp-\(UUID().uuidString).png")
        try data.write(to: url)
        return url.path
    }

    private func readLoop(_ socket: URLSessionWebSocketTask) async {
        while !Task.isCancelled, task === socket {
            do {
                let message = try await socket.receive()
                guard task === socket else { return }
                switch message {
                case .string(let text):
                    handle(text)
                case .data(let data):
                    if let text = String(data: data, encoding: .utf8) {
                        handle(text)
                    }
                @unknown default:
                    break
                }
            } catch {
                break
            }
        }
        // A receive suspended on an old socket may finish after reconnect.
        guard task === socket else { return }
        task = nil
        receiveTask = nil
        failPending(CDPError.message("Chrome closed the CDP connection."))
    }

    private func handle(_ text: String) {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawID = object["id"] as? NSNumber,
              CFGetTypeID(rawID) != CFBooleanGetTypeID(),
              let id = rawID as? Int else {
            return
        }
        if let error = object["error"] as? [String: Any] {
            let message = error["message"] as? String ?? "CDP error."
            resolve(id, .failure(CDPError.message(message)))
            return
        }
        resolve(id, .success(object["result"] as? [String: Any] ?? [:]))
    }

    // Only the first reply, cancellation, timeout or disconnect wins.
    private func resolve(_ id: Int, _ result: Result<[String: Any], Error>) {
        guard let request = pending.removeValue(forKey: id) else { return }
        request.timeout.cancel()
        request.continuation.resume(with: result)
    }

    private func failPending(_ error: Error) {
        for id in pending.keys { resolve(id, .failure(error)) }
    }

    private func jsonString(_ value: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: [value])) ?? Data("[\"\"]".utf8)
        let text = String(decoding: data, as: UTF8.self)
        return String(text.dropFirst().dropLast())
    }
}

actor CDPController {
    static let shared = CDPController()

    func perform(
        action: String,
        endpoint: String,
        expectedURL: String? = nil,
        url: String? = nil,
        expression: String? = nil,
        selector: String? = nil,
        text: String? = nil
    ) async throws -> CDPResult {
        let endpoint = normalized(endpoint)
        switch action {
        case "status":
            let targets = try await Self.targets(endpoint: endpoint).filter { $0.type == "page" }
            let lines = targets.map { "- \($0.type): \($0.title) — \($0.url)" }
            return CDPResult(output: "Chrome debugging endpoint \(endpoint)\n" + lines.joined(separator: "\n"))
        case "read":
            return try await withClient(endpoint: endpoint, expectedURL: expectedURL) { client, page in
                let snapshot = try await client.snapshot(expectedURL: page)
                return CDPResult(output: Self.render(snapshot))
            }
        case "navigate":
            guard let url, !url.isEmpty else { throw CDPError.message("navigate requires a url.") }
            return try await withClient(endpoint: endpoint, expectedURL: expectedURL) { client, _ in
                let snapshot = try await client.navigate(to: url)
                return CDPResult(output: "Navigated to \(snapshot.url)\n\n" + Self.render(snapshot))
            }
        case "eval":
            guard let expression, !expression.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw CDPError.message("eval requires an expression.")
            }
            return try await withClient(endpoint: endpoint, expectedURL: expectedURL) { client, _ in
                let value = try await client.evaluate(expression)
                let text = Self.describe(value)
                return CDPResult(output: text)
            }
        case "click":
            return try await withClient(endpoint: endpoint, expectedURL: expectedURL) { client, page in
                let message = try await client.click(selector: selector, text: text, expectedURL: page)
                if page != nil { return CDPResult(output: message + " Read the current page to verify the result.") }
                let snapshot = try await client.snapshot(expectedURL: page)
                return CDPResult(output: message + "\n\n" + Self.render(snapshot))
            }
        case "type":
            guard let selector, !selector.isEmpty, let text else {
                throw CDPError.message("type requires selector and text.")
            }
            return try await withClient(endpoint: endpoint, expectedURL: expectedURL) { client, page in
                let message = try await client.type(selector: selector, text: text, expectedURL: page)
                return CDPResult(output: message)
            }
        case "screenshot":
            return try await withClient(endpoint: endpoint, expectedURL: expectedURL) { client, _ in
                let path = try await client.screenshot()
                return CDPResult(output: "Chrome screenshot saved to \(path).", attachment: path)
            }
        default:
            throw CDPError.message("Unknown browser_cdp action \(action).")
        }
    }

    static func pageTarget(in targets: [CDPTarget], expectedURL: String?) throws -> CDPTarget {
        let pages = targets.filter { $0.type == "page" }
        guard let first = pages.first else {
            throw CDPError.message("Chrome has no page target. Open a tab or start Chrome with --remote-debugging-port.")
        }
        guard let expectedURL else { return first }
        let matches = pages.filter { BrowserController.matchesPage($0.url, expected: expectedURL) }
        guard matches.count == 1, let match = matches.first else {
            throw CDPError.message("Expected exactly one Chrome page matching expected_url. Check browser_cdp status.")
        }
        return match
    }

    private func withClient<T>(
        endpoint: String,
        expectedURL: String?,
        _ body: (CDPClient, String?) async throws -> T
    ) async throws -> T {
        let targets = try await Self.targets(endpoint: endpoint)
        let target = try Self.pageTarget(in: targets, expectedURL: expectedURL)
        let client = CDPClient(webSocketURL: target.webSocketURL)
        try await client.connect()
        defer { Task { await client.close() } }
        var verifiedURL: String?
        if let expectedURL {
            guard let current = try await client.evaluate("location.href") as? String,
                  BrowserController.matchesPage(current, expected: expectedURL) else {
                throw CDPError.message("The Chrome page changed before the action. Check browser_cdp status.")
            }
            verifiedURL = current
        }
        try Task.checkCancellation()
        return try await body(client, verifiedURL)
    }

    private func normalized(_ endpoint: String) -> String {
        var value = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty { value = "http://127.0.0.1:9222" }
        if !value.hasPrefix("http://") && !value.hasPrefix("https://") {
            value = "http://" + value
        }
        while value.hasSuffix("/") { value.removeLast() }
        return value
    }

    static func targets(endpoint: String) async throws -> [CDPTarget] {
        guard let url = URL(string: endpoint + "/json/list") else {
            throw CDPError.message("The CDP endpoint is invalid.")
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 5
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw CDPError.message("Chrome is not exposing a debugging endpoint at \(endpoint). Start Chrome with --remote-debugging-port=9222.")
        }
        guard let rows = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw CDPError.message("Chrome returned an unreadable target list.")
        }
        return rows.compactMap { row in
            guard let id = row["id"] as? String,
                  let ws = row["webSocketDebuggerUrl"] as? String,
                  let url = URL(string: ws) else { return nil }
            return CDPTarget(
                id: id,
                title: row["title"] as? String ?? "",
                url: row["url"] as? String ?? "",
                type: row["type"] as? String ?? "",
                webSocketURL: url
            )
        }
    }

    private static func render(_ snapshot: CDPPageSnapshot) -> String {
        let elements = snapshot.elements.enumerated().map { index, element in
            let type = element.type.isEmpty ? "" : " type=\(element.type)"
            return "[\(index)] \(element.tag)\(type) \"\(element.text)\" selector=\(element.selector)"
        }
        .joined(separator: "\n")
        let clipped = snapshot.text.count > 18_000
            ? String(snapshot.text.prefix(18_000)) + "\n…"
            : snapshot.text
        return """
        Chrome page
        Title: \(snapshot.title)
        URL: \(snapshot.url)

        Interactive elements (use click with selector or text, or type with selector):
        \(elements.isEmpty ? "None found." : elements)

        Page text:
        \(clipped.isEmpty ? "No page text." : clipped)
        """
    }

    private static func describe(_ value: Any?) -> String {
        guard let value else { return "undefined" }
        if let string = value as? String { return string }
        if JSONSerialization.isValidJSONObject(value),
           let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys]) {
            return String(decoding: data, as: UTF8.self)
        }
        return String(describing: value)
    }
}
