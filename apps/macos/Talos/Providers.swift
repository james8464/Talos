import Foundation

enum Provider: String, Codable, CaseIterable, Identifiable {
    case local
    case openCode
    case openAI
    case anthropic
    case gemini

    var id: String { rawValue }

    var title: String {
        switch self {
        case .local: return "Local"
        case .openCode: return "OpenCode Go"
        case .openAI: return "OpenAI"
        case .anthropic: return "Anthropic"
        case .gemini: return "Google Gemini"
        }
    }

    var symbol: String {
        switch self {
        case .local: return "cpu"
        case .openCode: return "chevron.left.forwardslash.chevron.right"
        case .openAI: return "sparkle"
        case .anthropic: return "text.book.closed"
        case .gemini: return "diamond"
        }
    }

    var keyAccount: String? {
        switch self {
        case .local: return nil
        case .openCode: return "opencode-go"
        case .openAI: return "openai"
        case .anthropic: return "anthropic"
        case .gemini: return "gemini"
        }
    }

    var defaultBaseURL: String {
        switch self {
        case .local: return "http://127.0.0.1:11434"
        case .openCode: return "https://opencode.ai/inference/go/openai/v1"
        case .openAI: return "https://api.openai.com/v1"
        case .anthropic: return "https://api.anthropic.com"
        case .gemini: return "https://generativelanguage.googleapis.com/v1beta/openai"
        }
    }

    var defaultModel: String {
        switch self {
        case .local: return "qwen3:8b-16k"
        case .openCode: return "deepseek-v4.1-flash"
        case .openAI: return "gpt-5"
        case .anthropic: return "claude-sonnet-4-5"
        case .gemini: return "gemini-2.5-pro"
        }
    }

    var apiKeyURL: URL? {
        switch self {
        case .local: return nil
        case .openCode: return URL(string: "https://opencode.ai/auth")
        case .openAI: return URL(string: "https://platform.openai.com/api-keys")
        case .anthropic: return URL(string: "https://console.anthropic.com/settings/keys")
        case .gemini: return URL(string: "https://aistudio.google.com/app/apikey")
        }
    }

    var providerNote: String {
        switch self {
        case .local:
            return "Ollama runs the model on this Mac. Talos only talks to the server address above."
        case .openCode:
            return "OpenCode Go is a subscription gateway. Import the key from your local OpenCode login or paste it from opencode.ai/auth."
        case .openAI:
            return "The base URL can point at OpenAI or any OpenAI-compatible service, including a local gateway."
        case .anthropic:
            return "Anthropic requests use the Messages API and your own API key."
        case .gemini:
            return "Gemini uses Google's OpenAI-compatible endpoint."
        }
    }

    var privacyNote: String {
        self == .local
            ? String(localized: "Requests go to your configured Ollama server. Conversation history is stored on this Mac.")
            : String(localized: "Requests go to your configured provider endpoint. Conversation history is stored on this Mac; credentials are kept in Keychain.")
    }

}

struct ModelChoice: Identifiable, Hashable {
    let provider: Provider
    let id: String

    var display: String { "\(provider.title) · \(id)" }
}

/// Prompts, attachments and provider keys must stay at the configured endpoint.
final class ProviderTransport: NSObject, URLSessionTaskDelegate {
    /// Only the OpenCode catalog can supply an inference route. Never forward a
    /// subscription key to a different origin supplied by a catalog entry.
    static func openCodeRoute(_ raw: String?) -> String? {
        guard let raw, let components = URLComponents(string: raw),
              components.scheme?.lowercased() == "https",
              components.host?.lowercased() == "opencode.ai",
              components.user == nil, components.password == nil,
              components.port == nil || components.port == 443,
              components.query == nil, components.fragment == nil else { return nil }
        let path = components.percentEncodedPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !path.isEmpty, !path.contains("%"),
              !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else { return nil }
        return "https://opencode.ai/" + path
    }

    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        return URLSession(configuration: configuration, delegate: ProviderTransport(), delegateQueue: nil)
    }()

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct ChatTurn {
    let role: Role
    let text: String
    var attachments: [String] = []
    var mediaFingerprints: [String: Data]? = nil
    var fileReceipt: NativeFileReceipt? = nil

    static func instructions(_ messages: [ChatTurn]) -> String {
        messages.filter { $0.role == .system && !$0.text.isEmpty }.map(\.text).joined(separator: "\n\n")
    }
}

enum ProviderError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self {
        case .message(let value): return value
        }
    }
}

/// Native calls use the same names, argument keys and approval path as fenced
/// calls. Only agent requests opt in, and a read-only run never advertises edits.
enum NativeFileTools: Sendable {
    case disabled, readOnly, readWrite

    private struct Function {
        let name: String
        let description: String
        let fields: [String: String]
        let required: [String]

        func schema(_ format: HostedResponseStream.Format) -> [String: Any] {
            let parameters: [String: Any] = [
                "type": "object", "properties": fields.mapValues { ["type": $0] },
                "required": required, "additionalProperties": false,
            ]
            switch format {
            case .chat:
                return ["type": "function", "function": [
                    "name": name, "description": description, "parameters": parameters,
                ] as [String: Any]]
            case .responses:
                return ["type": "function", "name": name, "description": description,
                        "parameters": parameters, "strict": false]
            case .anthropic:
                return ["name": name, "description": description, "input_schema": parameters]
            }
        }
    }

    private static let readers = [
        Function(name: "read_file", description: "Read a workspace text file, optionally by inclusive line range.",
                 fields: ["path": "string", "start_line": "integer", "end_line": "integer"], required: ["path"]),
        Function(name: "list_files", description: "List workspace files. The default path is the project root.",
                 fields: ["path": "string", "depth": "integer", "limit": "integer"], required: []),
        Function(name: "search_files", description: "Search workspace text files. Use literal=true for plain text.",
                 fields: ["query": "string", "path": "string", "glob": "string", "limit": "integer",
                          "literal": "boolean", "ignore_case": "boolean"], required: ["query"]),
    ]
    private static let editors = [
        Function(name: "write_file", description: "Write the full file, or supply old_text to replace one exact match with content.",
                 fields: ["path": "string", "content": "string", "old_text": "string"], required: ["path", "content"]),
        Function(name: "apply_patch", description: "Apply a unified diff inside the workspace.",
                 fields: ["patch": "string"], required: ["patch"]),
    ]

    private var functions: [Function] {
        switch self {
        case .disabled: return []
        case .readOnly: return Self.readers
        case .readWrite: return Self.readers + Self.editors
        }
    }

    func attach(to payload: inout [String: Any], format: HostedResponseStream.Format) {
        guard self != .disabled else { return }
        payload["tools"] = functions.map { $0.schema(format) }
    }

    func accepts(_ name: String, arguments: [String: Any]) -> Bool {
        guard let function = functions.first(where: { $0.name == name }),
              function.required.allSatisfy(arguments.keys.contains) else { return false }
        return arguments.allSatisfy { key, value in
            switch function.fields[key] {
            case "string": return value is String
            case "integer": return value is Int && CFGetTypeID(value as CFTypeRef) != CFBooleanGetTypeID()
            case "boolean": return CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID()
            default: return false
            }
        }
    }
}

/// OpenAI-compatible streaming chat. Covers OpenAI and Gemini's compatible API.
struct OpenAICompatibleClient {
    let baseURL: String
    let apiKey: String
    var usesCompletionTokens = false
    var sendsTemperature = false
    var sendsReasoningEffort = false
    var sendsImages = false
    var isOpenCode = false
    var openCodeSession: String? = nil

    func models() async throws -> [String] {
        guard let url = URL(string: root + "/models") else {
            throw ProviderError.message("The base URL is invalid.")
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        applyHeaders(to: &request, accept: "application/json")
        let (data, response) = try await ProviderTransport.session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw ProviderError.message("The provider returned no response.")
        }
        guard http.statusCode == 200 else {
            throw ProviderError.message("The provider answered \(http.statusCode). Check the API key.")
        }
        struct List: Decodable {
            struct Entry: Decodable { let id: String }
            let data: [Entry]
        }
        return try JSONDecoder().decode(List.self, from: data).data.map(\.id)
    }

    func stream(model: String, messages: [ChatTurn], settings: GenerationSettings) -> AsyncThrowingStream<ModelStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    guard let url = URL(string: root + "/chat/completions") else {
                        throw ProviderError.message("The base URL is invalid.")
                    }
                    var request = URLRequest(url: url)
                    request.httpMethod = "POST"
                    request.timeoutInterval = 600
                    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    applyHeaders(to: &request, accept: "application/json, text/event-stream")

                    var payload: [String: Any] = [
                        "model": model,
                        "stream": true,
                        "messages": chatMessages(messages, allowImages: settings.allowImages,
                                                 tools: usesCompletionTokens && !isOpenCode ? settings.fileTools : .disabled),
                    ]
                    let reasoningModel = supportsReasoning(model)
                    let tokenKey = usesCompletionTokens && reasoningModel ? "max_completion_tokens" : "max_tokens"
                    payload[tokenKey] = settings.maxTokens
                    if sendsTemperature {
                        payload["temperature"] = settings.temperature
                    }
                    if sendsReasoningEffort, reasoningModel,
                       let effort = settings.reasoning,
                       !effort.isEmpty, isOpenCode || ["low", "medium", "high"].contains(effort) {
                        payload["reasoning_effort"] = effort
                    }
                    if usesCompletionTokens {
                        payload["stream_options"] = ["include_usage": true]
                    }
                    settings.fileTools.attach(to: &payload, format: .chat)
                    request.httpBody = try JSONSerialization.data(withJSONObject: payload)

                    let (bytes, response) = try await ProviderTransport.session.bytes(for: request)
                    guard let http = response as? HTTPURLResponse else {
                        throw ProviderError.message("The provider returned no response.")
                    }
                    guard http.statusCode == 200 else {
                        throw ProviderHTTPFailure(http, detail: "The provider answered \(http.statusCode). Check the API key and model.")
                    }
                    try await consumeHostedStream(bytes, format: .chat, tools: settings.fileTools, into: continuation)
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func supportsReasoning(_ model: String) -> Bool {
        if isOpenCode { return true }
        let id = model.lowercased()
        return id.hasPrefix("gpt-5")
            || id.hasPrefix("gpt-6")
            || id.hasPrefix("o1")
            || id.hasPrefix("o3")
            || id.hasPrefix("o4")
    }

    func payloadMessages(_ messages: [ChatTurn], allowImages: Bool) -> [[String: Any]] {
        chatMessages(messages, allowImages: allowImages, tools: .disabled)
    }

    private func chatMessages(_ messages: [ChatTurn], allowImages: Bool, tools: NativeFileTools) -> [[String: Any]] {
        messages.flatMap { message -> [[String: Any]] in
            let role = message.role.chatRole
            if allowImages, sendsImages,
               message.role == .user || message.role == .tool,
               !message.attachments.isEmpty {
                let images = ImageLoader.load(paths: message.attachments, fingerprints: message.mediaFingerprints)
                if !images.isEmpty {
                    var parts: [[String: Any]] = [
                        ["type": "text", "text": message.text.isEmpty ? " " : message.text],
                    ]
                    for image in images {
                        parts.append([
                            "type": "image_url",
                            "image_url": ["url": "data:\(image.mediaType);base64,\(image.base64)"],
                        ])
                    }
                    return [["role": role, "content": parts]]
                }
            }
            if message.role == .tool, tools != .disabled, let receipt = message.fileReceipt,
               tools.accepts(receipt.name, arguments: receipt.arguments) {
                let call: [String: Any] = [
                    "type": "function", "id": receipt.id,
                    "function": ["name": receipt.name, "arguments": receipt.argumentsJSON],
                ]
                return [
                    ["role": "assistant", "tool_calls": [call]],
                    ["role": "tool", "tool_call_id": receipt.id, "content": message.text],
                ]
            }
            return [["role": role, "content": message.text]]
        }
    }

    private func applyHeaders(to request: inout URLRequest, accept: String) {
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue(accept, forHTTPHeaderField: "Accept")
        if isOpenCode {
            request.setValue("opencode/2.4.0", forHTTPHeaderField: "User-Agent")
            request.setValue("https://opencode.ai", forHTTPHeaderField: "Origin")
            request.setValue("https://opencode.ai/", forHTTPHeaderField: "Referer")
            request.setValue(openCodeSession ?? UUID().uuidString, forHTTPHeaderField: "x-opencode-session")
        }
    }

    private var root: String {
        baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }
}

/// OpenAI Responses API streaming, used by OpenCode's responses-only models.
struct OpenAIResponsesClient {
    let baseURL: String
    let apiKey: String
    var session: String? = nil

    func stream(model: String, messages: [ChatTurn], settings: GenerationSettings) -> AsyncThrowingStream<ModelStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    guard let url = URL(string: root + "/responses") else {
                        throw ProviderError.message("The base URL is invalid.")
                    }
                    var request = URLRequest(url: url)
                    request.httpMethod = "POST"
                    request.timeoutInterval = 600
                    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                    request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
                    request.setValue("opencode/2.4.0", forHTTPHeaderField: "User-Agent")
                    request.setValue("https://opencode.ai", forHTTPHeaderField: "Origin")
                    request.setValue("https://opencode.ai/", forHTTPHeaderField: "Referer")
                    request.setValue(session ?? UUID().uuidString, forHTTPHeaderField: "x-opencode-session")

                    let instructions = ChatTurn.instructions(messages)
                    var input: [[String: Any]] = []
                    for message in messages where message.role != .system {
                        let role = message.role == .assistant ? "assistant" : "user"
                        var content: [[String: Any]] = []
                        if !message.text.isEmpty {
                            content.append([
                                "type": role == "assistant" ? "output_text" : "input_text",
                                "text": message.text,
                            ])
                        }
                        if settings.allowImages, message.role != .assistant {
                            for image in ImageLoader.load(paths: message.attachments, fingerprints: message.mediaFingerprints) {
                                content.append([
                                    "type": "input_image",
                                    "image_url": "data:\(image.mediaType);base64,\(image.base64)",
                                ])
                            }
                        }
                        if content.isEmpty {
                            content.append(["type": role == "assistant" ? "output_text" : "input_text", "text": " "])
                        }
                        input.append(["role": role, "content": content])
                    }

                    var payload: [String: Any] = [
                        "model": model,
                        "input": input,
                        "stream": true,
                        "max_output_tokens": settings.maxTokens,
                    ]
                    if !instructions.isEmpty {
                        payload["instructions"] = instructions
                    }
                    if let effort = settings.reasoning, !effort.isEmpty {
                        payload["reasoning"] = ["effort": effort]
                    }
                    settings.fileTools.attach(to: &payload, format: .responses)
                    request.httpBody = try JSONSerialization.data(withJSONObject: payload)

                    let (bytes, response) = try await ProviderTransport.session.bytes(for: request)
                    guard let http = response as? HTTPURLResponse else {
                        throw ProviderError.message("OpenCode returned no response.")
                    }
                    guard http.statusCode == 200 else {
                        throw ProviderHTTPFailure(http, detail: "OpenCode answered \(http.statusCode).")
                    }

                    try await consumeHostedStream(bytes, format: .responses, tools: settings.fileTools, into: continuation)
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private var root: String {
        baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }
}

/// Anthropic Messages API streaming.
struct AnthropicClient {
    let baseURL: String
    let apiKey: String
    var sendsImages = false
    var isOpenCode = false
    var openCodeSession: String? = nil

    func models() async throws -> [String] {
        guard let url = URL(string: root + "/v1/models") else {
            throw ProviderError.message("The base URL is invalid.")
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        let (data, response) = try await ProviderTransport.session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw ProviderError.message("Anthropic returned no response.")
        }
        guard http.statusCode == 200 else {
            throw ProviderError.message("Anthropic answered \(http.statusCode). Check the API key.")
        }
        struct List: Decodable {
            struct Entry: Decodable { let id: String }
            let data: [Entry]
        }
        return try JSONDecoder().decode(List.self, from: data).data.map(\.id)
    }

    func stream(model: String, messages: [ChatTurn], settings: GenerationSettings) -> AsyncThrowingStream<ModelStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    guard let url = URL(string: root + "/v1/messages") else {
                        throw ProviderError.message("The base URL is invalid.")
                    }
                    var request = URLRequest(url: url)
                    request.httpMethod = "POST"
                    request.timeoutInterval = 600
                    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
                    request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
                    if isOpenCode {
                        request.setValue("opencode/2.4.0", forHTTPHeaderField: "User-Agent")
                        request.setValue("https://opencode.ai", forHTTPHeaderField: "Origin")
                        request.setValue("https://opencode.ai/", forHTTPHeaderField: "Referer")
                        request.setValue(openCodeSession ?? UUID().uuidString, forHTTPHeaderField: "x-opencode-session")
                    }

                    let system = ChatTurn.instructions(messages)
                    var payload: [String: Any] = [
                        "model": model,
                        "max_tokens": settings.maxTokens,
                        "stream": true,
                    ]
                    if !system.isEmpty {
                        payload["system"] = system
                    }
                    if isOpenCode {
                        if let effort = settings.reasoning, !effort.isEmpty {
                            payload["thinking"] = ["type": "adaptive"]
                            payload["output_config"] = ["effort": effort]
                        }
                    } else if let budget = settings.reasoning.flatMap(Int.init),
                              budget >= 1024, budget <= Int.max - 1024, supportsThinking(model) {
                        payload["thinking"] = ["type": "enabled", "budget_tokens": budget]
                        payload["max_tokens"] = max(settings.maxTokens, budget + 1024)
                    } else {
                        payload["temperature"] = settings.temperature
                    }
                    // Extended thinking needs the original signed thinking blocks.
                    // Keep textual feedback if the call cannot be replayed faithfully.
                    let tools: NativeFileTools = isOpenCode || payload["thinking"] != nil ? .disabled : settings.fileTools
                    payload["messages"] = anthropicMessages(messages, allowImages: settings.allowImages, tools: tools)
                    settings.fileTools.attach(to: &payload, format: .anthropic)
                    request.httpBody = try JSONSerialization.data(withJSONObject: payload)

                    let (bytes, response) = try await ProviderTransport.session.bytes(for: request)
                    guard let http = response as? HTTPURLResponse else {
                        throw ProviderError.message("Anthropic returned no response.")
                    }
                    guard http.statusCode == 200 else {
                        throw ProviderHTTPFailure(http, detail: "Anthropic answered \(http.statusCode). Check the API key and model.")
                    }
                    try await consumeHostedStream(bytes, format: .anthropic, tools: settings.fileTools, into: continuation)
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func payloadMessages(_ messages: [ChatTurn], allowImages: Bool) -> [[String: Any]] {
        anthropicMessages(messages, allowImages: allowImages, tools: .disabled)
    }

    private func anthropicMessages(_ messages: [ChatTurn], allowImages: Bool, tools: NativeFileTools) -> [[String: Any]] {
        messages.filter { $0.role != .system }.flatMap { message -> [[String: Any]] in
            let role = message.role == .assistant ? "assistant" : "user"
            if allowImages, sendsImages, message.role != .assistant, !message.attachments.isEmpty {
                let images = ImageLoader.load(paths: message.attachments, fingerprints: message.mediaFingerprints)
                if !images.isEmpty {
                    var blocks: [[String: Any]] = [
                        ["type": "text", "text": message.text.isEmpty ? " " : message.text],
                    ]
                    for image in images {
                        blocks.append([
                            "type": "image",
                            "source": [
                                "type": "base64",
                                "media_type": image.mediaType,
                                "data": image.base64,
                            ],
                        ])
                    }
                    return [["role": role, "content": blocks]]
                }
            }
            if message.role == .tool, tools != .disabled, let receipt = message.fileReceipt {
                let arguments = receipt.arguments
                if tools.accepts(receipt.name, arguments: arguments) {
                    let call: [String: Any] = [
                        "type": "tool_use", "id": receipt.id, "name": receipt.name, "input": arguments,
                    ]
                    let result: [String: Any] = [
                        "type": "tool_result", "tool_use_id": receipt.id, "content": message.text, "is_error": receipt.failed,
                    ]
                    return [["role": "assistant", "content": [call]], ["role": "user", "content": [result]]]
                }
            }
            return [["role": role, "content": message.text]]
        }
    }

    private func supportsThinking(_ model: String) -> Bool {
        return model.contains("claude-sonnet-4") || model.contains("claude-opus-4") || model.contains("claude-3-7")
    }

    private var root: String {
        let base = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return base.hasSuffix("/v1") ? String(base.dropLast(3)) : base
    }
}

private func consumeHostedStream(
    _ bytes: URLSession.AsyncBytes, format: HostedResponseStream.Format, tools: NativeFileTools,
    into continuation: AsyncThrowingStream<ModelStreamEvent, Error>.Continuation
) async throws {
    var stream = HostedResponseStream(format, tools: tools)
    for try await line in bytes.lines {
        try Task.checkCancellation()
        if let text = try stream.receive(line), !text.isEmpty { continuation.yield(.text(text)) }
        if stream.finished { break }
    }
    try Task.checkCancellation()
    try stream.validateEnd()
    if let usage = stream.usage { continuation.yield(.usage(usage)) }
}
