import Foundation

enum TokenCounterProvider: String, Sendable {
    case anthropic
    case gemini
    case ollama

    var method: String {
        switch self {
        case .anthropic: return "Anthropic count_tokens"
        case .gemini: return "Gemini countTokens"
        case .ollama: return "Ollama prompt_eval"
        }
    }
}

struct ProviderTokenCount: Sendable {
    let count: Int
    let method: String
}

enum ProviderTokenCounter {
    static func count(
        messages: [ChatMessage],
        provider: TokenCounterProvider,
        model: String,
        baseURL: String,
        apiKey: String,
        tools: NativeFileTools = .disabled,
        isOpenCode: Bool = false,
        openCodeSession: String? = nil,
        session: URLSession = ProviderTransport.session
    ) async -> ProviderTokenCount? {
        guard !Task.isCancelled, messages.contains(where: { $0.role != .system }),
              messages.allSatisfy({
            $0.attachments.isEmpty && $0.attachmentPath == nil && $0.fileReceipt == nil
        }) else {
            return nil
        }
        switch provider {
        case .anthropic:
            return await anthropicCount(
                messages: messages,
                tools: tools,
                model: model,
                baseURL: baseURL,
                apiKey: apiKey,
                isOpenCode: isOpenCode,
                openCodeSession: openCodeSession,
                session: session
            )
        case .gemini:
            return await geminiCount(
                messages: messages,
                tools: tools,
                model: model,
                baseURL: baseURL,
                apiKey: apiKey,
                session: session
            )
        case .ollama:
            return await ollamaCount(messages: messages, tools: tools, model: model, baseURL: baseURL, session: session)
        }
    }

    private static func anthropicCount(
        messages: [ChatMessage],
        tools: NativeFileTools,
        model: String,
        baseURL: String,
        apiKey: String,
        isOpenCode: Bool,
        openCodeSession: String?,
        session: URLSession
    ) async -> ProviderTokenCount? {
        guard !apiKey.isEmpty else { return nil }
        var root = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if root.hasSuffix("/v1") { root.removeLast(3) }
        guard let url = URL(string: root + "/v1/messages/count_tokens") else { return nil }

        let turns = messages.map { ChatTurn(role: $0.role, text: $0.text) }
        let system = ChatTurn.instructions(turns)
        let client = AnthropicClient(baseURL: baseURL, apiKey: apiKey)
        var payload: [String: Any] = [
            "model": model,
            "messages": client.payloadMessages(turns, allowImages: false),
        ]
        if !system.isEmpty { payload["system"] = system }
        tools.attach(to: &payload, format: .anthropic)

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        if isOpenCode {
            request.setValue("opencode/2.4.0", forHTTPHeaderField: "User-Agent")
            request.setValue("https://opencode.ai", forHTTPHeaderField: "Origin")
            request.setValue("https://opencode.ai/", forHTTPHeaderField: "Referer")
            request.setValue(openCodeSession ?? UUID().uuidString, forHTTPHeaderField: "x-opencode-session")
        }
        request.httpBody = try? JSONSerialization.data(withJSONObject: payload)

        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              http.statusCode == 200,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let count = ProviderTransport.nonnegativeInteger(object["input_tokens"]) else {
            return nil
        }
        return ProviderTokenCount(count: count, method: TokenCounterProvider.anthropic.method)
    }

    private static func geminiCount(
        messages: [ChatMessage],
        tools: NativeFileTools,
        model: String,
        baseURL: String,
        apiKey: String,
        session: URLSession
    ) async -> ProviderTokenCount? {
        guard !apiKey.isEmpty else { return nil }
        var root = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if root.hasSuffix("/openai") { root.removeLast(7) }
        if !root.hasSuffix("/v1beta") && !root.hasSuffix("/v1") {
            root += "/v1beta"
        }
        let cleanModel = model.hasPrefix("models/") ? String(model.dropFirst(7)) : model
        guard !cleanModel.isEmpty,
              cleanModel.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\?#%")) == nil,
              let url = URL(string: root + "/models/" + cleanModel + ":countTokens"),
              let payload = GeminiCountRequest.payload(messages: messages, model: cleanModel, tools: tools)
        else { return nil }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        request.httpBody = try? JSONSerialization.data(withJSONObject: payload)

        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              http.statusCode == 200,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let count = ProviderTransport.nonnegativeInteger(object["totalTokens"]) else {
            return nil
        }
        return ProviderTokenCount(count: count, method: TokenCounterProvider.gemini.method)
    }

    private static func ollamaCount(
        messages: [ChatMessage],
        tools: NativeFileTools,
        model: String,
        baseURL: String,
        session: URLSession
    ) async -> ProviderTokenCount? {
        let root = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: root + "/api/chat") else { return nil }
        let payloadMessages = messages.map { message -> [String: Any] in
            [
                "role": message.role.chatRole,
                "content": message.text,
            ]
        }
        var payload: [String: Any] = [
            "model": model,
            "stream": false,
            "messages": payloadMessages,
            "options": ["num_predict": 1],
        ]
        tools.attach(to: &payload, format: .chat)
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 120
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: payload)

        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              http.statusCode == 200,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let count = ProviderTransport.nonnegativeInteger(object["prompt_eval_count"]) else {
            return nil
        }
        return ProviderTokenCount(count: count, method: TokenCounterProvider.ollama.method)
    }
}
