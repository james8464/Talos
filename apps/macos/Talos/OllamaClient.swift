import Foundation
import TalosToolParser

struct OllamaModelInfo: Equatable, Sendable {
    let capabilities: [String]
    let contextLength: Int?
    let parameterSize: String?
}

/// A size hint, never a capability check. Prefer declared total parameters
/// to a model tag. Download bytes depend on quantization and are unrelated.
enum ModelSizeHint {
    private static let count = try! NSRegularExpression(
        pattern: #"(?i)^([0-9]+(?:\.[0-9]+)?)\s*([kmbt])$"#
    )

    static func isSmall(id: String, reported: String? = nil, catalog: String? = nil) -> Bool {
        for value in [reported, catalog].compactMap({ $0 }) {
            if let amount = billions(value.trimmingCharacters(in: .whitespacesAndNewlines)) {
                return amount <= 8
            }
        }
        // Require a standalone size in the model name. Avoid guessing from
        // vendor names, versions, quantization, active experts or "mini".
        let name = id.split(separator: "/").last ?? ""
        let amounts = name.split(whereSeparator: { "-_:".contains($0) }).compactMap { token -> Double? in
            let tag = token.lowercased()
            let size = tag.hasSuffix(".gguf") ? String(tag.dropLast(5)) : tag
            guard let amount = billions(size) else { return nil }
            // Bare 128K and 1M-style labels usually describe context windows.
            // Only trust such small counts in actual parameter metadata.
            if size.hasSuffix("k") || (size.hasSuffix("m") && amount < 0.01) { return nil }
            return amount
        }
        return amounts.count == 1 && amounts[0] <= 8
    }

    private static func billions(_ value: String) -> Double? {
        guard let match = count.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)),
              let digits = Range(match.range(at: 1), in: value),
              let number = Double(value[digits]), number.isFinite, number > 0 else { return nil }
        switch value.suffix(1).lowercased() {
        case "k": return number / 1_000_000
        case "m": return number / 1_000
        case "b": return number
        case "t": return number * 1_000
        default: return nil
        }
    }
}

enum LocalAgentNotice: Equatable {
    case unknown, unadvertised, advertised

    static func resolve(choice: ModelChoice, chatOnly: Bool, info: OllamaModelInfo?) -> Self? {
        guard choice.provider == .local, !chatOnly else { return nil }
        guard let info else { return .unknown }
        return info.capabilities.contains("tools") ? .advertised : .unadvertised
    }

    var message: String {
        switch self {
        case .unknown:
            return String(localized: "Tool support is unknown. Check the tool results before relying on local edits.")
        case .unadvertised:
            return String(localized: "This model doesn’t advertise tool support. It may describe edits without making them.")
        case .advertised:
            return String(localized: "Local models can skip tools. Check the tool results and review the diff before accepting changes.")
        }
    }
}

struct LocalModel: Identifiable, Hashable {
    let name: String
    let size: Int64?
    let parameterSize: String?

    var id: String { name }

    var detail: String {
        [parameterSize, sizeDescription].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private var sizeDescription: String? {
        guard let size else { return nil }
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: size)
    }
}

struct OllamaClient {
    let baseURL: URL

    init(baseURL: URL = URL(string: "http://127.0.0.1:11434")!) {
        self.baseURL = baseURL
    }

    func models() async throws -> [LocalModel] {
        var request = URLRequest(url: baseURL.appendingPathComponent("api/tags"))
        request.timeoutInterval = 5
        let (data, response) = try await ProviderTransport.session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw TalosError.message("Ollama is not answering at \(baseURL.absoluteString).")
        }
        return try Self.decodeModels(data)
    }

    static func decodeModels(_ data: Data) throws -> [LocalModel] {
        struct Tags: Decodable {
            struct Entry: Decodable {
                struct Details: Decodable { let parameter_size: String? }
                let name: String
                let size: Int64?
                let details: Details?
            }
            let models: [Entry]
        }
        var seen = Set<String>()
        return try JSONDecoder().decode(Tags.self, from: data).models.compactMap { entry in
            guard !entry.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  seen.insert(entry.name).inserted else { return nil }
            return LocalModel(name: entry.name, size: entry.size.flatMap { $0 >= 0 ? $0 : nil },
                              parameterSize: entry.details?.parameter_size)
        }
    }

    /// A small utility request, separate from the conversation and its tools.
    func chatTitle(model: String, prompt: String, instructions: String, keepAlive: String) async throws -> String? {
        guard ChatTitle.isLoopback(baseURL) else { return nil }
        var request = URLRequest(url: baseURL.appendingPathComponent("api/generate"))
        request.httpMethod = "POST"
        request.timeoutInterval = 12
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": model, "prompt": prompt, "system": instructions,
            "stream": false, "think": false, "keep_alive": keepAlive,
            "options": ["temperature": 0.2, "num_predict": 40, "num_ctx": 2048],
        ])
        // A loopback endpoint must not redirect private title input elsewhere.
        let (data, response) = try await ProviderTransport.session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        struct Response: Decodable { let response: String }
        return ChatTitle.generated(try JSONDecoder().decode(Response.self, from: data).response)
    }

    func show(model: String) async throws -> OllamaModelInfo {
        var request = URLRequest(url: baseURL.appendingPathComponent("api/show"))
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["model": model])
        let (data, response) = try await ProviderTransport.session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw TalosError.message("Ollama could not describe \(model).")
        }
        return try Self.decodeInfo(data)
    }

    static func decodeInfo(_ data: Data) throws -> OllamaModelInfo {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw TalosError.message("Ollama returned an unreadable model description.")
        }
        let capabilities = object["capabilities"] as? [String] ?? []
        let details = object["details"] as? [String: Any]
        let modelInfo = object["model_info"] as? [String: Any] ?? [:]
        var parameterSize = details?["parameter_size"] as? String
        if parameterSize?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false,
           let count = ProviderTransport.nonnegativeInteger(modelInfo["general.parameter_count"]), count > 0 {
            parameterSize = "\(Double(count) / 1_000_000)M"
        }
        // Vision encoders can publish a separate context length. Dictionary
        // iteration order must never decide the generation budget.
        func positive(_ value: Any?) -> Int? {
            guard let number = ProviderTransport.nonnegativeInteger(value), number > 0 else { return nil }
            return number
        }
        let architecture = modelInfo["general.architecture"] as? String
        let contextLength = architecture.flatMap { positive(modelInfo[$0 + ".context_length"]) }
            ?? modelInfo.compactMap { key, value in
                key == "context_length" || key.lowercased().hasSuffix(".context_length") ? positive(value) : nil
            }.min()
        return OllamaModelInfo(
            capabilities: capabilities,
            contextLength: contextLength,
            parameterSize: parameterSize
        )
    }

    func stream(model: String, messages: [ChatMessage], settings: GenerationSettings) -> AsyncThrowingStream<ModelStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var request = URLRequest(url: baseURL.appendingPathComponent("api/chat"))
                    request.httpMethod = "POST"
                    request.timeoutInterval = 600
                    request.setValue("application/json", forHTTPHeaderField: "Content-Type")

                    var messagePayload = [[String: Any]]()
                    messagePayload.reserveCapacity(messages.count)
                    for message in messages {
                        var value: [String: Any] = [
                            "role": message.role.chatRole,
                            "content": message.text,
                        ]
                        if message.role == .tool, let receipt = message.fileReceipt {
                            let args = receipt.arguments
                            if settings.fileTools.accepts(receipt.name, arguments: args) {
                                let function: [String: Any] = ["name": receipt.name, "arguments": args]
                                messagePayload.append(["role": "assistant", "content": "",
                                                       "tool_calls": [["function": function]]])
                                value["role"] = "tool"
                                value["tool_name"] = receipt.name
                            }
                        }
                        if settings.allowImages, message.role == .user || message.role == .tool {
                            let images = ImageLoader.ollamaBase64(paths: message.attachments, fingerprints: message.mediaFingerprints)
                            if !images.isEmpty {
                                value["images"] = images
                            }
                        }
                        messagePayload.append(value)
                    }
                    var payload: [String: Any] = [
                        "model": model,
                        "stream": true,
                        "keep_alive": settings.keepAlive,
                        "messages": messagePayload,
                        "options": [
                            "temperature": settings.temperature,
                            "num_predict": settings.maxTokens,
                        ],
                    ]
                    if settings.reasoning == "on" || settings.reasoning == "off" || supportsThinking(model) {
                        payload["think"] = settings.reasoning == "on"
                    }
                    if settings.localJSON && settings.fileTools == .disabled { payload["format"] = "json" }
                    settings.fileTools.attach(to: &payload, format: .chat)
                    request.httpBody = try JSONSerialization.data(withJSONObject: payload)

                    let (bytes, response) = try await ProviderTransport.session.bytes(for: request)
                    guard let http = response as? HTTPURLResponse else {
                        throw TalosError.message("Ollama returned no response.")
                    }
                    guard http.statusCode == 200 else {
                        throw ProviderHTTPFailure(http, detail: "Ollama answered \(http.statusCode).")
                    }
                    var stream = LocalResponseStream(tools: settings.fileTools)
                    try await ProviderTransport.consumeLines(bytes) { line in
                        let visible = try stream.receive(Data(line.utf8))
                        if !visible.isEmpty { continuation.yield(.text(visible)) }
                        return stream.finished
                    }
                    try Task.checkCancellation()
                    try stream.requireCompletion()
                    if let usage = stream.usage { continuation.yield(.usage(usage)) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func supportsThinking(_ model: String) -> Bool {
        let name = model.lowercased()
        return name.contains("qwen3") || name.contains("deepseek-r1") || name.contains("reason")
    }
}

enum TalosError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self {
        case .message(let value): return value
        }
    }
}

/// Synthetic checks only. Never pass a generated call to a tool runner.
struct LocalModelCheck: Equatable {
    let exact: Bool
    let structured: Bool
    let fileCall: Bool
    var score: Int { [exact, structured, fileCall].filter { $0 }.count }

    static func evaluate(_ answers: [String], challenge: String) -> Self {
        guard answers.count == 3 else { return Self(exact: false, structured: false, fileCall: false) }
        let object = try? JSONSerialization.jsonObject(with: Data(answers[1].utf8))
        let parsed = ToolParser.extractAll(from: answers[2])
        let call = parsed.calls.first
        return Self(
            exact: answers[0].trimmingCharacters(in: .whitespacesAndNewlines) == challenge,
            structured: object as? [String: String] == ["value": challenge],
            fileCall: parsed.calls.count == 1 && parsed.rejectedCallCount == 0 &&
                call?.name == "read_file" && call?.arguments.count == 1 &&
                call?.string("path") == "probe-\(challenge).txt"
        )
    }
}

extension OllamaClient {
    func checkModel(_ name: String, onUsage: (TokenUsage) async -> Void) async throws -> LocalModelCheck {
        let value = String(Int.random(in: 100000...999999))
        let prompts = [
            "Return only these digits with no other text: \(value)",
            "Return a JSON object with one key value and string value \(value). No Markdown.",
            "Call read_file once with path probe-\(value).txt. Do not answer in prose."
        ]
        var answers = [String]()
        for (index, prompt) in prompts.enumerated() {
            try Task.checkCancellation()
            let settings = GenerationSettings(temperature: 0, maxTokens: 256, reasoning: nil, keepAlive: "5m",
                                              fileTools: index == 2 ? .readOnly : .disabled)
            var text = ""
            for try await event in stream(model: name, messages: [ChatMessage(role: .user, text: prompt)], settings: settings) {
                switch event {
                case .text(let chunk): text += chunk
                case .usage(let usage): await onUsage(usage)
                }
            }
            try Task.checkCancellation()
            answers.append(text)
        }
        return LocalModelCheck.evaluate(answers, challenge: value)
    }
}
