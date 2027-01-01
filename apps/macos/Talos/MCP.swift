import Foundation
import Darwin
import AppKit
import CryptoKit
import Network

struct MCPTool: Identifiable, Hashable, Sendable {
    let serverID: UUID
    let serverName: String
    let name: String
    let description: String
    let inputSchema: String
    let uiResourceUri: String?

    var id: String { "\(serverID.uuidString)|\(name)" }

    var toolName: String {
        "mcp__\(serverName.normalizedToolComponent)__\(name.normalizedToolComponent)"
    }

    var promptDescription: String {
        let schema = inputSchema.count > 600 ? String(inputSchema.prefix(600)) + "…" : inputSchema
        return "\(description.isEmpty ? name : description) Arguments: \(schema)"
    }

    static func make(raw: [String: Any], config: MCPServerConfig) -> MCPTool? {
        guard let name = raw["name"] as? String else { return nil }
        let description = raw["description"] as? String ?? ""
        let schemaObject = raw["inputSchema"] as? [String: Any] ?? [:]
        let schemaData = try? JSONSerialization.data(withJSONObject: schemaObject, options: [.sortedKeys])
        let schema = schemaData.flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        let meta = raw["_meta"] as? [String: Any]
        let ui = meta?["ui"] as? [String: Any]
        let uiResource = (ui?["resourceUri"] as? String)
            ?? (meta?["ui/resourceUri"] as? String)
        return MCPTool(
            serverID: config.id,
            serverName: config.name,
            name: name,
            description: description,
            inputSchema: schema,
            uiResourceUri: uiResource
        )
    }
}

/// Names are normalized for the model and may be reused after a reconnect.
/// Bind the call to the exact tool and connection that advertised it.
struct MCPCallTarget: Sendable {
    let tool: MCPTool
    let revision: UUID

    init?(_ name: String, in tools: [MCPTool], revision: UUID) {
        guard name.hasPrefix("mcp__") else { return nil }
        let matches = tools.filter { $0.toolName == name }
        guard matches.count == 1, let tool = matches.first else { return nil }
        self.tool = tool
        self.revision = revision
    }
}

private extension String {
    var normalizedToolComponent: String {
        let allowed = CharacterSet.alphanumerics
        let scalars = lowercased().unicodeScalars.map { scalar -> Character in
            allowed.contains(scalar) ? Character(String(scalar)) : "_"
        }
        return String(scalars)
    }
}

struct MCPResource: Identifiable, Hashable, Sendable {
    let serverID: UUID
    let serverName: String
    let uri: String
    let name: String
    let description: String
    let mimeType: String?

    var id: String { "\(serverID.uuidString)|\(uri)" }

    var isImage: Bool {
        (mimeType ?? "").lowercased().hasPrefix("image/")
    }
}

struct MCPResourceTemplate: Identifiable, Hashable, Sendable {
    let serverID: UUID
    let serverName: String
    let uriTemplate: String
    let name: String
    let description: String
    let mimeType: String?

    var id: String { "\(serverID.uuidString)|\(uriTemplate)" }
}

struct MCPResourceContent: Sendable {
    let uri: String
    let mimeType: String?
    let text: String?
    let blob: Data?

    var isHTML: Bool {
        (mimeType ?? "").lowercased().contains("html")
    }

    var byteCount: Int {
        text.map { $0.utf8.count } ?? blob?.count ?? 0
    }
}

struct MCPUIApp: Identifiable, Sendable {
    let id = UUID()
    let uri: String
    let serverName: String
    let title: String
    let mimeType: String
    let html: String
    var serverID: UUID? = nil
}

enum MCPElicitationKind: Equatable, Sendable {
    case string
    case number
    case integer
    case boolean
    case choice([String])
}

struct MCPElicitationField: Identifiable, Equatable, Sendable {
    let name: String
    let title: String
    let detail: String?
    let kind: MCPElicitationKind
    let required: Bool
    let defaultValue: String?

    var id: String { name }

    var initialValue: String {
        switch kind {
        case .boolean: return defaultValue == "true" ? "true" : "false"
        case .choice(let options):
            if let defaultValue, options.contains(defaultValue) { return defaultValue }
            return options.first ?? ""
        default: return defaultValue ?? ""
        }
    }

    func accepts(_ raw: String) -> Bool {
        if raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return !required }
        switch kind {
        case .number: return Double(raw)?.isFinite == true
        case .integer: return Int(raw) != nil
        case .boolean: return raw == "true" || raw == "false"
        case .choice(let options): return options.contains(raw)
        case .string: return true
        }
    }
}

struct MCPElicitationRequest: Identifiable, Equatable, Sendable {
    let id = UUID()
    let serverName: String
    let message: String
    let fields: [MCPElicitationField]

    static func make(serverName: String, params: [String: Any]) -> MCPElicitationRequest? {
        let message = params["message"] as? String ?? "The MCP server needs more information."
        guard params["mode"] == nil || params["mode"] as? String == "form",
              let schema = params["requestedSchema"] as? [String: Any],
              schema["type"] == nil || schema["type"] as? String == "object",
              let properties = schema["properties"] as? [String: Any],
              let names = (schema["required"] ?? [String]()) as? [String] else { return nil }
        let required = Set(names)
        guard required.isSubset(of: properties.keys) else { return nil }
        let fields = properties.keys.sorted().compactMap { key -> MCPElicitationField? in
            guard let raw = properties[key] as? [String: Any] else { return nil }
            guard let type = raw["type"] as? String else { return nil }
            let kind: MCPElicitationKind
            if let options = raw["enum"] {
                guard type == "string", let choices = options as? [String],
                      !choices.isEmpty, Set(choices).count == choices.count else { return nil }
                kind = .choice(choices)
            } else {
                switch type {
                case "number": kind = .number
                case "integer": kind = .integer
                case "boolean": kind = .boolean
                case "string": kind = .string
                default: return nil
                }
            }
            let defaultText: String?
            if let value = raw["default"] as? String {
                defaultText = value
            } else if kind == .boolean, let value = raw["default"] as? Bool {
                defaultText = String(value)
            } else if let value = raw["default"] as? NSNumber {
                defaultText = value.stringValue
            } else {
                defaultText = nil
            }
            return MCPElicitationField(
                name: key,
                title: raw["title"] as? String ?? key,
                detail: raw["description"] as? String,
                kind: kind,
                required: required.contains(key),
                defaultValue: defaultText
            )
        }
        guard fields.count == properties.count else { return nil }
        return MCPElicitationRequest(serverName: serverName, message: message, fields: fields)
    }
}

enum MCPElicitationAction: String, Sendable {
    case accept
    case decline
    case cancel
}

struct MCPElicitationResponse: Sendable {
    var action: MCPElicitationAction
    var content: [String: String] = [:]

    static let decline = MCPElicitationResponse(action: .decline)
    static let cancel = MCPElicitationResponse(action: .cancel)

    /// Converts the string values collected by the UI into the JSON types the
    /// server's schema declares.
    func jsonContent(fields: [MCPElicitationField]) -> [String: Any] {
        guard action == .accept else { return [:] }
        var result: [String: Any] = [:]
        for field in fields {
            guard let raw = content[field.name] else { continue }
            switch field.kind {
            case .number:
                if let value = Double(raw), value.isFinite { result[field.name] = value }
            case .integer:
                if let value = Int(raw) { result[field.name] = value }
            case .boolean:
                result[field.name] = ["true", "yes", "1"].contains(raw.lowercased())
            case .string, .choice:
                result[field.name] = raw
            }
        }
        return result
    }
}

typealias MCPElicitationHandler = @Sendable (MCPElicitationRequest) async -> MCPElicitationResponse

// MARK: - OAuth

struct MCPOAuthTokens: Codable, Sendable {
    var accessToken: String
    var refreshToken: String?
    var expiresAt: Date?
    var tokenEndpoint: String
    var clientID: String
    var resource: String
}

protocol MCPTokenStore: Sendable {
    func load(key: String) -> MCPOAuthTokens?
    func save(_ tokens: MCPOAuthTokens, for key: String)
    func delete(key: String)
}

struct KeychainMCPTokenStore: MCPTokenStore {
    func load(key: String) -> MCPOAuthTokens? {
        guard let raw = Keychain.read(account: "mcp-oauth-\(key)"),
              let data = raw.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(MCPOAuthTokens.self, from: data)
    }

    func save(_ tokens: MCPOAuthTokens, for key: String) {
        guard let data = try? JSONEncoder().encode(tokens),
              let raw = String(data: data, encoding: .utf8) else { return }
        try? Keychain.save(raw, account: "mcp-oauth-\(key)")
    }

    func delete(key: String) {
        Keychain.delete(account: "mcp-oauth-\(key)")
    }
}

enum PKCE {
    static func verifier() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes).base64URLEncodedString()
    }

    static func challenge(for verifier: String) -> String {
        let digest = SHA256.hash(data: Data(verifier.utf8))
        return Data(digest).base64URLEncodedString()
    }
}

private extension Data {
    func base64URLEncodedString() -> String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// Minimal loopback HTTP listener for the OAuth authorization response.
final class OAuthCallbackServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "app.talos.mcp.oauth.callback")
    private var continuation: CheckedContinuation<URL, Error>?
    private var readyContinuation: CheckedContinuation<Void, Error>?
    private var connection: NWConnection?
    private var callbackResult: Result<URL, Error>?
    private var port: UInt16?

    init() throws {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    var redirectURI: String {
        "http://127.0.0.1:\(port ?? 0)/callback"
    }

    func start() async throws {
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.port = self.listener.port?.rawValue
                self.readyContinuation?.resume()
                self.readyContinuation = nil
            case .failed(let error):
                self.readyContinuation?.resume(throwing: error)
                self.readyContinuation = nil
                self.complete(.failure(error))
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            readyContinuation = continuation
            listener.start(queue: queue)
        }
    }

    func waitForCallback() async throws -> URL {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    if let result = self.callbackResult {
                        continuation.resume(with: result)
                    } else if self.continuation != nil {
                        continuation.resume(throwing: MCPError.message("Already waiting for OAuth."))
                    } else {
                        self.continuation = continuation
                        self.scheduleTimeout()
                    }
                }
            }
        } onCancel: { self.cancel() }
    }

    private func scheduleTimeout() {
        queue.asyncAfter(deadline: .now() + 180) { [weak self] in
            self?.complete(.failure(MCPError.message("OAuth timed out.")))
        }
    }

    private func complete(_ result: Result<URL, Error>) {
        guard callbackResult == nil else { return }
        callbackResult = result
        continuation?.resume(with: result)
        continuation = nil
    }

    func cancel() {
        queue.async {
            self.listener.cancel()
            self.connection?.cancel()
            self.complete(.failure(CancellationError()))
            self.readyContinuation?.resume(throwing: CancellationError())
            self.readyContinuation = nil
        }
    }

    private func accept(_ connection: NWConnection) {
        self.connection = connection
        connection.start(queue: queue)
        receive(connection, buffer: Data())
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, complete, error in
            guard let self, let data, error == nil else { connection.cancel(); return }
            var buffer = buffer
            buffer.append(data)
            guard buffer.count <= 16_384 else { connection.cancel(); return }
            guard let end = buffer.range(of: Data("\r\n".utf8)) else {
                if complete { connection.cancel() }
                else { self.receive(connection, buffer: buffer) }
                return
            }
            let line = String(decoding: buffer[..<end.lowerBound], as: UTF8.self).split(separator: " ")
            guard line.count == 3, line[0] == "GET", line[1].hasPrefix("/callback?"),
                  let url = URL(string: "http://127.0.0.1:" + String(self.port ?? 0) + line[1]) else {
                connection.cancel()
                return
            }
            let body = "Authorization response received. Return to Talos to check the result."
            let response = "HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
            connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
            self.complete(.success(url))
        }
    }
}

actor MCPOAuthClient {
    typealias Browser = @Sendable (URL) async -> URL?

    private struct Metadata: Sendable {
        let authorizationEndpoint: URL
        let tokenEndpoint: URL
        let registrationEndpoint: URL?
    }

    private let serverName: String
    private let store: MCPTokenStore
    private let browser: Browser?
    private let session: URLSession
    private var cache: [String: MCPOAuthTokens] = [:]

    init(
        serverName: String,
        store: MCPTokenStore = KeychainMCPTokenStore(),
        session: URLSession = .shared,
        browser: Browser? = nil
    ) {
        self.serverName = serverName
        self.store = store
        self.browser = browser
        self.session = session
    }

    func cachedToken(for resource: URL) async -> String? {
        let key = resource.absoluteString
        let tokens = cache[key] ?? store.load(key: key)
        guard let tokens else { return nil }
        cache[key] = tokens
        if let expires = tokens.expiresAt, expires.timeIntervalSinceNow < 60 {
            return try? await refresh(tokens, key: key).accessToken
        }
        return tokens.accessToken
    }

    func authorize(resource: URL, challenge: String?) async throws -> String {
        let key = resource.absoluteString
        if let tokens = cache[key] ?? store.load(key: key) {
            // Called after a 401. A rejected access token must not be
            // retried unchanged just because its recorded expiry is later.
            if (try? await refresh(tokens, key: key)) != nil {
                return cache[key]?.accessToken ?? tokens.accessToken
            }
        }

        let metadata = try await discover(resource: resource, challenge: challenge)
        let callback = try OAuthCallbackServer()
        try await callback.start()
        defer { callback.cancel() }

        let redirectURI = callback.redirectURI
        let clientID = try await register(metadata: metadata, redirectURI: redirectURI)
        let verifier = PKCE.verifier()
        let state = PKCE.verifier()

        guard var components = URLComponents(url: metadata.authorizationEndpoint, resolvingAgainstBaseURL: false) else {
            throw MCPError.message("\(serverName) returned an invalid authorization endpoint.")
        }
        var items = components.queryItems ?? []
        items.append(contentsOf: [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "code_challenge", value: PKCE.challenge(for: verifier)),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "resource", value: resource.absoluteString),
        ])
        components.queryItems = items
        guard let authorizationURL = components.url else {
            throw MCPError.message("Could not build the authorization URL.")
        }

        let callbackURL: URL?
        if let browser {
            callbackURL = await browser(authorizationURL)
        } else {
            let opened = await MainActor.run {
                NSWorkspace.shared.open(authorizationURL)
            }
            guard opened else {
                throw MCPError.message("Could not open the authorization URL.")
            }
            callbackURL = try await callback.waitForCallback()
        }
        guard let callbackURL,
              let returned = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false) else {
            throw MCPError.message("OAuth was cancelled.")
        }
        var parameters: [String: String] = [:]
        for item in returned.queryItems ?? [] {
            guard parameters.updateValue(item.value ?? "", forKey: item.name) == nil else {
                throw MCPError.message("OAuth returned a duplicate parameter.")
            }
        }
        if let error = parameters["error"] {
            throw MCPError.message("OAuth failed: \(error).")
        }
        guard parameters["state"] == state else {
            throw MCPError.message("OAuth state did not match.")
        }
        guard let code = parameters["code"], !code.isEmpty else {
            throw MCPError.message("OAuth returned no authorization code.")
        }

        var tokens = try await exchange(
            code: code,
            verifier: verifier,
            redirectURI: redirectURI,
            clientID: clientID,
            tokenEndpoint: metadata.tokenEndpoint,
            resource: resource
        )
        tokens.resource = resource.absoluteString
        cache[key] = tokens
        store.save(tokens, for: key)
        return tokens.accessToken
    }

    private func refresh(_ tokens: MCPOAuthTokens, key: String) async throws -> MCPOAuthTokens {
        guard let refreshToken = tokens.refreshToken,
              let endpoint = URL(string: tokens.tokenEndpoint) else {
            throw MCPError.message("The MCP token expired and cannot be refreshed.")
        }
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = form([
            "grant_type": "refresh_token",
            "refresh_token": refreshToken,
            "client_id": tokens.clientID,
            "resource": tokens.resource,
        ])
        let (data, response) = try await session.data(for: request)
        try validate(response, data: data, label: "token refresh")
        var updated = try parseTokens(data, fallbackClientID: tokens.clientID, endpoint: endpoint.absoluteString)
        updated.resource = tokens.resource
        if updated.refreshToken == nil { updated.refreshToken = tokens.refreshToken }
        cache[key] = updated
        store.save(updated, for: key)
        return updated
    }

    private func discover(resource: URL, challenge: String?) async throws -> Metadata {
        var candidates: [URL] = []
        if let metadataURL = Self.resourceMetadataURL(from: challenge) {
            candidates.append(metadataURL)
        }
        if let scheme = resource.scheme, let host = resource.host {
            let trimmedPath = resource.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let suffix = trimmedPath.isEmpty ? "" : "/" + trimmedPath
            if let standard = URL(string: "\(scheme)://\(host)\(resource.port.map { ":\($0)" } ?? "")/.well-known/oauth-protected-resource\(suffix)") {
                candidates.append(standard)
            }
            if let plain = URL(string: "\(scheme)://\(host)\(resource.port.map { ":\($0)" } ?? "")/.well-known/oauth-protected-resource") {
                candidates.append(plain)
            }
        }

        var authorizationServers: [URL] = []
        for candidate in candidates {
            guard let object = try? await fetchJSON(candidate) else { continue }
            authorizationServers = (object["authorization_servers"] as? [String] ?? [])
                .compactMap(URL.init(string:))
            if !authorizationServers.isEmpty { break }
        }
        if authorizationServers.isEmpty, let scheme = resource.scheme, let host = resource.host {
            var components = URLComponents()
            components.scheme = scheme
            components.host = host
            components.port = resource.port
            if let url = components.url { authorizationServers = [url] }
        }
        guard let issuer = authorizationServers.first else {
            throw MCPError.message("\(serverName) did not publish an OAuth authorization server.")
        }

        guard var base = URLComponents(url: issuer, resolvingAgainstBaseURL: false),
              base.host != nil, base.query == nil, base.fragment == nil else {
            throw MCPError.message("The OAuth issuer URL is invalid.")
        }
        let path = base.percentEncodedPath == "/" ? "" : base.percentEncodedPath
        let candidatesForIssuer = [
            "/.well-known/oauth-authorization-server" + path,
            "/.well-known/openid-configuration" + path,
            path + "/.well-known/openid-configuration",
        ]
        var seen = Set<String>()
        let metadataCandidates = candidatesForIssuer.compactMap { path -> URL? in
            guard seen.insert(path).inserted else { return nil }
            base.percentEncodedPath = path
            return base.url
        }

        for candidate in metadataCandidates {
            guard let object = try? await fetchJSON(candidate),
                  let authorization = object["authorization_endpoint"] as? String,
                  let authorizationURL = URL(string: authorization),
                  let token = object["token_endpoint"] as? String,
                  let tokenURL = URL(string: token) else { continue }
            return Metadata(
                authorizationEndpoint: authorizationURL,
                tokenEndpoint: tokenURL,
                registrationEndpoint: (object["registration_endpoint"] as? String).flatMap(URL.init(string:))
            )
        }
        throw MCPError.message("\(serverName) did not publish usable OAuth metadata.")
    }

    private func register(metadata: Metadata, redirectURI: String) async throws -> String {
        guard let endpoint = metadata.registrationEndpoint else {
            throw MCPError.message("\(serverName) requires OAuth but does not support dynamic client registration.")
        }
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "client_name": "Talos",
            "redirect_uris": [redirectURI],
            "grant_types": ["authorization_code", "refresh_token"],
            "response_types": ["code"],
            "token_endpoint_auth_method": "none",
        ])
        let (data, response) = try await session.data(for: request)
        try validate(response, data: data, label: "client registration")
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let clientID = object["client_id"] as? String,
              !clientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw MCPError.message("\(serverName) returned no OAuth client ID.")
        }
        return clientID
    }

    private func exchange(
        code: String,
        verifier: String,
        redirectURI: String,
        clientID: String,
        tokenEndpoint: URL,
        resource: URL
    ) async throws -> MCPOAuthTokens {
        var request = URLRequest(url: tokenEndpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = form([
            "grant_type": "authorization_code",
            "code": code,
            "redirect_uri": redirectURI,
            "client_id": clientID,
            "code_verifier": verifier,
            "resource": resource.absoluteString,
        ])
        let (data, response) = try await session.data(for: request)
        try validate(response, data: data, label: "token exchange")
        return try parseTokens(data, fallbackClientID: clientID, endpoint: tokenEndpoint.absoluteString)
    }

    private func parseTokens(_ data: Data, fallbackClientID: String, endpoint: String) throws -> MCPOAuthTokens {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let access = object["access_token"] as? String,
              !access.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw MCPError.message("\(serverName) returned no OAuth access token.")
        }
        let expires = (object["expires_in"] as? NSNumber).map {
            Date().addingTimeInterval($0.doubleValue)
        }
        return MCPOAuthTokens(
            accessToken: access,
            refreshToken: object["refresh_token"] as? String,
            expiresAt: expires,
            tokenEndpoint: endpoint,
            clientID: fallbackClientID,
            resource: ""
        )
    }

    private func fetchJSON(_ url: URL) async throws -> [String: Any] {
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        try validate(response, data: data, label: url.path)
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    private func validate(_ response: URLResponse, data: Data, label: String) throws {
        guard let http = response as? HTTPURLResponse else {
            throw MCPError.message("\(serverName) returned no response during \(label).")
        }
        guard (200..<300).contains(http.statusCode) else {
            let body = String(decoding: data, as: UTF8.self)
            let clipped = body.count > 400 ? String(body.prefix(400)) : body
            throw MCPError.message("\(serverName) OAuth \(label) failed with \(http.statusCode). \(clipped)")
        }
    }

    private func form(_ values: [String: String]) -> Data {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        let text = values.map { key, value in
            let encoded = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
            return "\(key)=\(encoded)"
        }.joined(separator: "&")
        return Data(text.utf8)
    }

    private static func resourceMetadataURL(from challenge: String?) -> URL? {
        guard let challenge,
              let range = challenge.range(of: #"(?:^|[,\s])resource_metadata\s*=\s*"[^"]+""#,
                                          options: [.regularExpression, .caseInsensitive]),
              let quote = challenge[range].firstIndex(of: "\"") else { return nil }
        return URL(string: String(challenge[quote..<range.upperBound].dropFirst().dropLast()))
    }
}

struct MCPSamplingImage: Sendable {
    let mediaType: String
    let base64: String
}

struct MCPSamplingMessage: Sendable {
    let role: String
    let text: String
    let images: [MCPSamplingImage]
}

struct MCPSamplingRequest: Identifiable, Sendable {
    let id = UUID()
    let serverName: String
    let messages: [MCPSamplingMessage]
    let systemPrompt: String?
    let maxTokens: Int?
    let temperature: Double?
    let modelHints: String?

    var promptPreview: String {
        messages.map { "\($0.role): \($0.text)" }.joined(separator: "\n\n")
    }

    static func make(serverName: String, params: [String: Any]) -> MCPSamplingRequest? {
        guard let rawMessages = params["messages"] as? [[String: Any]], !rawMessages.isEmpty else {
            return nil
        }
        // Reject invalid budgets before approval. A negative value would bypass
        // the generation limit and could overflow the retry budget calculation.
        let maxTokens = params["maxTokens"] as? Int
        if let raw = params["maxTokens"] {
            guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  let maxTokens, maxTokens > 0 else { return nil }
        }
        let temperature = params["temperature"] as? NSNumber
        if params["temperature"] != nil {
            guard let temperature, CFGetTypeID(temperature) != CFBooleanGetTypeID(),
                  temperature.doubleValue.isFinite else { return nil }
        }
        var messages: [MCPSamplingMessage] = []
        for raw in rawMessages {
            guard let role = raw["role"] as? String, role == "user" || role == "assistant" else { return nil }
            var text = ""
            var images: [MCPSamplingImage] = []
            if let value = raw["content"] as? String {
                text = value
            } else if let block = raw["content"] as? [String: Any] {
                parse(block, text: &text, images: &images)
            } else if let blocks = raw["content"] as? [[String: Any]] {
                for block in blocks {
                    parse(block, text: &text, images: &images)
                }
            }
            guard !text.isEmpty || !images.isEmpty else { return nil }
            messages.append(MCPSamplingMessage(role: role, text: text, images: images))
        }
        let preferences = params["modelPreferences"] as? [String: Any]
        let hints = (preferences?["hints"] as? [[String: Any]] ?? [])
            .compactMap { $0["name"] as? String }
        return MCPSamplingRequest(
            serverName: serverName,
            messages: messages,
            systemPrompt: params["systemPrompt"] as? String,
            maxTokens: maxTokens,
            temperature: temperature?.doubleValue,
            modelHints: hints.isEmpty ? nil : hints.joined(separator: ", ")
        )
    }

    private static func parse(
        _ block: [String: Any],
        text: inout String,
        images: inout [MCPSamplingImage]
    ) {
        switch block["type"] as? String {
        case "text":
            if let value = block["text"] as? String {
                text += text.isEmpty ? value : "\n" + value
            }
        case "image":
            if let data = block["data"] as? String,
               let mediaType = block["mimeType"] as? String {
                images.append(MCPSamplingImage(mediaType: mediaType, base64: data))
            }
        default:
            break
        }
    }
}

enum MCPSamplingApproval: Sendable {
    case once
    case session
    case deny
}

enum MCPSamplingResult: Sendable {
    case accept(text: String, model: String)
    case decline
    case cancel
    case failure(String)
}

typealias MCPSamplingHandler = @Sendable (MCPSamplingRequest) async -> MCPSamplingResult

/// Holds the current sampling handler so live connections always use the
/// newest approval/model bridge.
actor MCPSamplingBroker {
    private var handler: MCPSamplingHandler?

    func set(_ handler: MCPSamplingHandler?) {
        self.handler = handler
    }

    func handle(_ request: MCPSamplingRequest) async -> MCPSamplingResult {
        guard let handler else { return .decline }
        return await handler(request)
    }
}

/// Holds the current elicitation handler so a running connection always sees
/// the newest UI bridge instead of the handler captured at connect time.
actor MCPElicitationBroker {
    private var handler: MCPElicitationHandler?

    func set(_ handler: MCPElicitationHandler?) {
        self.handler = handler
    }

    func handle(_ request: MCPElicitationRequest) async -> MCPElicitationResponse {
        guard let handler else { return .decline }
        return await handler(request)
    }
}

// JSONSerialization bridges true and false to NSNumber, which also casts
// to Int. A Boolean must never complete the pending request for ID 1 or 0.
private enum MCPRequestID {
    static func integer(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number as? Int
    }

    static func accepts(_ value: Any) -> Bool {
        value is String || integer(value) != nil
    }
}

enum MCPError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self {
        case .message(let value): return value
        }
    }
}

/// Keep discovery, result decoding and server callbacks identical on both transports.
protocol MCPTransport: Actor {
    var config: MCPServerConfig { get }
    var elicit: MCPElicitationBroker? { get }
    var sampling: MCPSamplingBroker? { get }
    func request(_ method: String, params: [String: Any]?) async throws -> [String: Any]
    func respond(_ object: [String: Any]) async throws
}

extension MCPTransport {
    private func list(_ method: String, key: String) async throws -> [[String: Any]] {
        var results: [[String: Any]] = []
        var seen = Set<String>()
        var params: [String: Any] = [:]
        for _ in 0..<128 {
            try Task.checkCancellation()
            let response = try await request(method, params: params)
            guard let result = response["result"] as? [String: Any],
                  let page = result[key] as? [[String: Any]] else {
                throw MCPError.message("\(config.name) returned an invalid \(key) list.")
            }
            guard page.count <= 50_000 - results.count else {
                throw MCPError.message("\(config.name) returned too many \(key).")
            }
            results.append(contentsOf: page)
            guard let cursor = result["nextCursor"] as? String, !cursor.isEmpty else { return results }
            guard seen.insert(cursor).inserted else {
                throw MCPError.message("\(config.name) repeated a \(key) cursor.")
            }
            params["cursor"] = cursor
        }
        throw MCPError.message("\(config.name) exceeded the \(key) page limit.")
    }

    func listTools() async throws -> [MCPTool] {
        let rawTools = try await list("tools/list", key: "tools")
        return rawTools.compactMap { MCPTool.make(raw: $0, config: config) }
    }

    func callTool(name: String, arguments: [String: Any]) async throws -> String {
        let response = try await request("tools/call", params: [
            "name": name,
            "arguments": arguments,
        ])
        guard let result = response["result"] as? [String: Any] else {
            throw MCPError.message("No result from \(config.name).")
        }
        let items = result["content"] as? [[String: Any]] ?? []
        var output = items.compactMap { item -> String? in
            if let text = item["text"] as? String { return text }
            if let resource = item["resource"] as? [String: Any] {
                return resource["text"] as? String ?? resource["uri"] as? String
            }
            if item["type"] as? String == "resource_link" { return item["uri"] as? String }
            return nil
        }.joined(separator: "\n")
        if output.isEmpty, let structured = result["structuredContent"] as? [String: Any] {
            output = String(decoding: try JSONSerialization.data(withJSONObject: structured, options: [.sortedKeys]), as: UTF8.self)
        }
        if result["isError"] as? Bool == true {
            throw MCPError.message(output.isEmpty ? "\(config.name) reported a tool error." : output)
        }
        return output.isEmpty ? "No text or structured content." : output
    }

    func listResources() async throws -> [MCPResource] {
        let raw = try await list("resources/list", key: "resources")
        return raw.compactMap { item in
            guard let uri = item["uri"] as? String else { return nil }
            return MCPResource(
                serverID: config.id,
                serverName: config.name,
                uri: uri,
                name: item["name"] as? String ?? uri,
                description: item["description"] as? String ?? "",
                mimeType: item["mimeType"] as? String
            )
        }
    }

    func listResourceTemplates() async throws -> [MCPResourceTemplate] {
        let raw = try await list("resources/templates/list", key: "resourceTemplates")
        return raw.compactMap { item in
            guard let template = item["uriTemplate"] as? String else { return nil }
            return MCPResourceTemplate(
                serverID: config.id,
                serverName: config.name,
                uriTemplate: template,
                name: item["name"] as? String ?? template,
                description: item["description"] as? String ?? "",
                mimeType: item["mimeType"] as? String
            )
        }
    }

    func readResource(uri: String) async throws -> MCPResourceContent {
        let response = try await request("resources/read", params: ["uri": uri])
        guard let result = response["result"] as? [String: Any],
              let contents = result["contents"] as? [[String: Any]],
              let first = contents.first else {
            throw MCPError.message("\(config.name) returned no resource content.")
        }
        var text = first["text"] as? String
        var blobData: Data?
        if let blob = first["blob"] as? String, let data = Data(base64Encoded: blob) {
            blobData = data
            if text == nil {
                text = String(data: data, encoding: .utf8)
            }
        }
        return MCPResourceContent(
            uri: first["uri"] as? String ?? uri,
            mimeType: first["mimeType"] as? String,
            text: text,
            blob: blobData
        )
    }

    func handleServerRequest(id: Any, method: String, params: [String: Any]) async {
        switch method {
        case "elicitation/create":
            let request = MCPElicitationRequest.make(serverName: config.name, params: params)
            let response: MCPElicitationResponse
            if let request, let elicit {
                let answer = await elicit.handle(request)
                let valid = request.fields.allSatisfy { $0.accepts(answer.content[$0.name] ?? "") }
                response = answer.action == .accept && !valid ? .decline : answer
            } else {
                response = .decline
            }
            let content = request.map { response.jsonContent(fields: $0.fields) } ?? [:]
            try? await sendResult(id: id, result: [
                "action": response.action.rawValue,
                "content": content,
            ])
        case "sampling/createMessage":
            guard let sampling else {
                try? await sendResult(id: id, error: [
                    "code": -32601,
                    "message": "Sampling is not available in Talos.",
                ])
                return
            }
            guard let request = MCPSamplingRequest.make(serverName: config.name, params: params) else {
                try? await sendResult(id: id, error: ["code": -32602, "message": "Invalid sampling request."])
                return
            }
            switch await sampling.handle(request) {
            case .accept(let text, let model):
                try? await sendResult(id: id, result: [
                    "role": "assistant",
                    "content": ["type": "text", "text": text],
                    "model": model,
                    "stopReason": "endTurn",
                ])
            case .decline:
                try? await sendResult(id: id, error: [
                    "code": -1,
                    "message": "The user declined the sampling request.",
                ])
            case .cancel:
                try? await sendResult(id: id, error: [
                    "code": -1,
                    "message": "The sampling request was cancelled.",
                ])
            case .failure(let message):
                try? await sendResult(id: id, error: ["code": -1, "message": message])
            }
        case "ping":
            try? await sendResult(id: id, result: [:])
        case "roots/list":
            try? await sendResult(id: id, result: ["roots": []])
        default:
            try? await sendResult(id: id, error: [
                "code": -32601,
                "message": "Talos does not support \(method).",
            ])
        }
    }

    private func sendResult(id: Any, result: [String: Any]) async throws {
        try await respond(["jsonrpc": "2.0", "id": id, "result": result])
    }

    private func sendResult(id: Any, error: [String: Any]) async throws {
        try await respond(["jsonrpc": "2.0", "id": id, "error": error])
    }
}

actor MCPClient: MCPTransport {
    let config: MCPServerConfig
    let elicit: MCPElicitationBroker?
    let sampling: MCPSamplingBroker?
    private var process: Process?
    private var input: FileHandle?
    private var output: FileHandle?
    private var errorOutput: FileHandle?
    private var reader: Task<Void, Never>?
    private var pending: [Int: CheckedContinuation<[String: Any], Error>] = [:]
    private var nextID = 1
    private var timers: [Int: Task<Void, Never>] = [:]
    private var stopped = false

    init(
        config: MCPServerConfig,
        elicit: MCPElicitationBroker? = nil,
        sampling: MCPSamplingBroker? = nil
    ) {
        self.config = config
        self.elicit = elicit
        self.sampling = sampling
    }

    deinit {
        if process?.isRunning == true { process?.terminate() }
    }

    func start() async throws {
        guard process == nil, !stopped else { throw MCPError.message("Create a new MCP client to reconnect.") }
        try Task.checkCancellation()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: config.command)
        process.arguments = config.args
        process.environment = ProcessInfo.processInfo.environment.merging(config.env) { _, new in new }

        let inputPipe = Pipe()
        let outputPipe = Pipe()
        let errorPipe = Pipe()
        _ = fcntl(inputPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        process.standardInput = inputPipe
        process.standardOutput = outputPipe
        process.standardError = errorPipe

        do {
            try process.run()
        } catch {
            throw MCPError.message("Could not start \(config.name): \(error.localizedDescription)")
        }
        self.process = process
        self.input = inputPipe.fileHandleForWriting
        self.output = outputPipe.fileHandleForReading
        self.errorOutput = errorPipe.fileHandleForReading
        errorPipe.fileHandleForReading.readabilityHandler = { handle in
            // A chatty server must not deadlock when its stderr pipe fills.
            if handle.availableData.isEmpty { handle.readabilityHandler = nil }
        }
        reader = Task { [weak self] in
            await self?.readLoop()
        }

        var initialized = false
        defer { if !initialized { stop() } }
        let response = try await request("initialize", params: [
            "protocolVersion": "2025-11-25",
            "capabilities": ["elicitation": [:], "sampling": [:]],
            "clientInfo": ["name": "Talos", "version": "0.6"],
        ])
        guard response["result"] is [String: Any] else {
            throw MCPError.message("\(config.name) rejected the MCP initialize handshake.")
        }
        try sendNotification("notifications/initialized")
        initialized = true
    }

    func stop() {
        stopped = true
        reader?.cancel()
        reader = nil
        if process?.isRunning == true { process?.terminate() }
        process = nil
        input = nil
        output?.readabilityHandler = nil
        output = nil
        errorOutput?.readabilityHandler = nil
        try? errorOutput?.close()
        errorOutput = nil
        failPending(MCPError.message("MCP server \(config.name) stopped."))
    }

    func request(_ method: String, params: [String: Any]? = nil) async throws -> [String: Any] {
        if stopped { throw MCPError.message("MCP server \(config.name) is stopped.") }
        let id = nextID
        nextID += 1
        let message: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "method": method,
            "params": params ?? [:],
        ]
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                pending[id] = continuation
                do {
                    try send(message)
                } catch {
                    pending.removeValue(forKey: id)
                    continuation.resume(throwing: error)
                    return
                }
                timers[id] = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(20)) } catch { return }
                    await self?.timeout(id)
                }
            }
        } onCancel: {
            Task { await self.cancelRequest(id) }
        }
    }

    private func cancelRequest(_ id: Int) {
        timers.removeValue(forKey: id)?.cancel()
        guard let continuation = pending.removeValue(forKey: id) else { return }
        try? send(["jsonrpc": "2.0", "method": "notifications/cancelled",
                   "params": ["requestId": id, "reason": "Cancelled by the user"]])
        continuation.resume(throwing: CancellationError())
    }

    private func timeout(_ id: Int) {
        timers.removeValue(forKey: id)?.cancel()
        guard let continuation = pending.removeValue(forKey: id) else { return }
        continuation.resume(throwing: MCPError.message("\(config.name) did not answer in time."))
    }

    private func sendNotification(_ method: String) throws {
        try send(["jsonrpc": "2.0", "method": method])
    }

    func respond(_ object: [String: Any]) throws {
        try send(object)
    }

    private func send(_ object: [String: Any]) throws {
        guard let input else {
            throw MCPError.message("\(config.name) is not running.")
        }
        var data = try JSONSerialization.data(withJSONObject: object)
        data.append(0x0A)
        try input.write(contentsOf: data)
    }

    private func readLoop() async {
        guard let output else { return }
        // Each handle has its own dispatch source. An idle stdio server
        // must never block another server's handshake on a shared file reader.
        let chunks = AsyncThrowingStream<Data, Error> { continuation in
            output.readabilityHandler = { handle in
                let data = handle.availableData
                if data.isEmpty {
                    handle.readabilityHandler = nil
                    continuation.finish()
                } else {
                    continuation.yield(data)
                }
            }
        }
        var line = Data()
        do {
            for try await chunk in chunks {
                guard !stopped else { return }
                for byte in chunk {
                    if byte != 0x0A {
                        guard line.count < 16 * 1024 * 1024 else {
                            throw MCPError.message("MCP server returned a line larger than 16 MB.")
                        }
                        line.append(byte)
                        continue
                    }
                    receiveLine(line)
                    line.removeAll(keepingCapacity: true)
                }
            }
        } catch {
            failPending(error)
        }
        failPending(MCPError.message("MCP server \(config.name) closed its output."))
        stop()
    }

    private func receiveLine(_ data: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        if let method = object["method"] as? String {
            if let rawID = object["id"], MCPRequestID.accepts(rawID) {
                let params = object["params"] as? [String: Any] ?? [:]
                Task { [weak self] in
                    await self?.handleServerRequest(
                        id: rawID,
                        method: method,
                        params: params
                    )
                }
            }
            return
        }
        if let id = MCPRequestID.integer(object["id"]) {
            timers.removeValue(forKey: id)?.cancel()
            if let continuation = pending.removeValue(forKey: id) {
                if let error = object["error"] as? [String: Any] {
                    let message = error["message"] as? String ?? "MCP error"
                    continuation.resume(throwing: MCPError.message(message))
                } else {
                    continuation.resume(returning: object)
                }
            }
        }
    }

    private func failPending(_ error: Error) {
        for timer in timers.values { timer.cancel() }
        timers.removeAll()
        let continuations = pending.values
        pending.removeAll()
        for continuation in continuations {
            continuation.resume(throwing: error)
        }
    }
}

actor MCPHTTPClient: MCPTransport {
    let config: MCPServerConfig
    private let endpoint: URL
    let elicit: MCPElicitationBroker?
    let sampling: MCPSamplingBroker?
    private let oauth: MCPOAuthClient?
    private static let supportedVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
    private var protocolVersion = MCPHTTPClient.supportedVersions[0]
    private let session: URLSession
    private var stopped = false
    private var sessionID: String?
    private var nextID = 1

    init(
        config: MCPServerConfig,
        endpoint: URL,
        elicit: MCPElicitationBroker? = nil,
        sampling: MCPSamplingBroker? = nil,
        oauth: MCPOAuthClient? = nil,
        session: URLSession = .shared
    ) {
        self.config = config
        self.endpoint = endpoint
        self.elicit = elicit
        self.sampling = sampling
        self.oauth = oauth
        self.session = session
    }

    func start() async throws {
        let response = try await request("initialize", params: [
            "protocolVersion": "2025-11-25",
            "capabilities": ["elicitation": [:], "sampling": [:]],
            "clientInfo": ["name": "Talos", "version": "0.6"],
        ])
        guard let result = response["result"] as? [String: Any] else {
            throw MCPError.message("\(config.name) rejected the MCP initialize handshake.")
        }
        if let version = result["protocolVersion"] as? String,
           Self.supportedVersions.contains(version) { protocolVersion = version }
        try await notify("notifications/initialized")
    }

    func stop() {
        stopped = true
        sessionID = nil
    }

    func respond(_ object: [String: Any]) async throws {
        _ = try await send(object)
    }

    private func notify(_ method: String) async throws {
        _ = try await send(["jsonrpc": "2.0", "method": method])
    }

    func request(_ method: String, params: [String: Any]? = nil) async throws -> [String: Any] {
        let id = nextID
        nextID += 1
        guard let reply = try await send([
            "jsonrpc": "2.0",
            "id": id,
            "method": method,
            "params": params ?? [:],
        ]), MCPRequestID.integer(reply["id"]) == id, reply["method"] == nil else {
            throw MCPError.message("\(config.name) sent no matching JSON-RPC reply.")
        }
        if let error = reply["error"] as? [String: Any] {
            throw MCPError.message(error["message"] as? String ?? "MCP error")
        }
        return reply
    }

    private func perform(
        _ object: [String: Any],
        token: String?
    ) async throws -> (URLSession.AsyncBytes, HTTPURLResponse) {
        try Task.checkCancellation()
        guard !stopped else { throw CancellationError() }
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        if object["method"] as? String != "initialize" {
            request.setValue(protocolVersion, forHTTPHeaderField: "MCP-Protocol-Version")
        }
        if let sessionID {
            request.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id")
        }
        if let token {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: object)
        let (data, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw MCPError.message("\(config.name) returned no response.")
        }
        return (data, http)
    }

    private func send(_ object: [String: Any]) async throws -> [String: Any]? {
        var token = await oauth?.cachedToken(for: endpoint)
        var (bytes, http) = try await perform(object, token: token)
        if http.statusCode == 401, let oauth {
            bytes.task.cancel()
            let challenge = http.value(forHTTPHeaderField: "WWW-Authenticate")
            token = try await oauth.authorize(resource: endpoint, challenge: challenge)
            (bytes, http) = try await perform(object, token: token)
        }
        defer { bytes.task.cancel() }
        guard !stopped else { throw CancellationError() }
        guard (200..<300).contains(http.statusCode) else {
            throw MCPError.message("\(config.name) answered \(http.statusCode).")
        }
        if let id = http.value(forHTTPHeaderField: "Mcp-Session-Id") { sessionID = id }
        guard object["method"] != nil, let requestID = object["id"] as? Int else { return nil }

        // A server can wait for our reply to a ping, elicitation or sampling request
        // before completing the original POST. Consume the stream as events arrive.
        let isStream = http.mimeType?.lowercased() == "text/event-stream"
        var payload = Data()
        let limit = 16 * 1024 * 1024
        for try await line in bytes.lines {
            try Task.checkCancellation()
            guard !stopped else { throw CancellationError() }
            if isStream, !line.hasPrefix("data:") { continue }
            let part = isStream ? line.dropFirst(5) : line[...]
            guard payload.count + part.utf8.count < limit else {
                throw MCPError.message("\(config.name) returned a response larger than 16 MB.")
            }
            payload.append(contentsOf: part.utf8)
            payload.append(0x0A)
            if isStream, let event = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] {
                payload.removeAll(keepingCapacity: true)
                if let method = event["method"] as? String {
                    if let id = event["id"], MCPRequestID.accepts(id) {
                        await handleServerRequest(id: id, method: method, params: event["params"] as? [String: Any] ?? [:])
                    }
                } else if MCPRequestID.integer(event["id"]) == requestID {
                    return event
                }
            }
        }
        guard !isStream, !payload.isEmpty else { return nil }
        return try JSONSerialization.jsonObject(with: payload) as? [String: Any]
    }
}

actor MCPManager {
    private enum Connection: Sendable {
        case stdio(MCPClient)
        case http(MCPHTTPClient)

        func stop() async {
            switch self {
            case .stdio(let client): await client.stop()
            case .http(let client): await client.stop()
            }
        }

        func listTools() async throws -> [MCPTool] {
            switch self {
            case .stdio(let client): return try await client.listTools()
            case .http(let client): return try await client.listTools()
            }
        }

        func callTool(name: String, arguments: [String: Any]) async throws -> String {
            switch self {
            case .stdio(let client): return try await client.callTool(name: name, arguments: arguments)
            case .http(let client): return try await client.callTool(name: name, arguments: arguments)
            }
        }

        func readResource(uri: String) async throws -> MCPResourceContent {
            switch self {
            case .stdio(let client): return try await client.readResource(uri: uri)
            case .http(let client): return try await client.readResource(uri: uri)
            }
        }

        func listResources() async throws -> [MCPResource] {
            switch self {
            case .stdio(let client): return try await client.listResources()
            case .http(let client): return try await client.listResources()
            }
        }

        func listResourceTemplates() async throws -> [MCPResourceTemplate] {
            switch self {
            case .stdio(let client): return try await client.listResourceTemplates()
            case .http(let client): return try await client.listResourceTemplates()
            }
        }
    }

    private var generation = UUID()
    private var clients: [UUID: Connection] = [:]
    private(set) var tools: [MCPTool] = []
    private(set) var resources: [MCPResource] = []
    private(set) var resourceTemplates: [MCPResourceTemplate] = []
    private let elicit = MCPElicitationBroker()
    private let sampling = MCPSamplingBroker()

    func setElicitationHandler(_ handler: MCPElicitationHandler?) async {
        await elicit.set(handler)
    }

    func setSamplingHandler(_ handler: MCPSamplingHandler?) async {
        await sampling.set(handler)
    }

    func connect(_ configs: [MCPServerConfig], revision request: UUID = UUID()) async -> (
        tools: [MCPTool],
        resources: [MCPResource],
        templates: [MCPResourceTemplate],
        errors: [String]
    ) {
        await reset(to: request)
        guard generation == request else { return (tools, resources, resourceTemplates, []) }
        var discovered: [MCPTool] = []
        var discoveredResources: [MCPResource] = []
        var discoveredTemplates: [MCPResourceTemplate] = []
        var errors: [String] = []
        for config in configs where config.enabled {
            guard generation == request, !Task.isCancelled else { break }
            guard clients[config.id] == nil else {
                errors.append("\(config.name): Duplicate MCP server identifier.")
                continue
            }
            let hasURL = config.url?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            guard hasURL || !config.command.isEmpty else { continue }
            do {
                let connection: Connection
                if hasURL {
                    guard let rawURL = config.url?.trimmingCharacters(in: .whitespacesAndNewlines),
                          let url = URL(string: rawURL), let host = url.host, !host.isEmpty,
                          ["https", "http"].contains(url.scheme?.lowercased() ?? "") else {
                        throw MCPError.message("The MCP server URL is invalid.")
                    }
                    let client = MCPHTTPClient(
                        config: config,
                        endpoint: url,
                        elicit: elicit,
                        sampling: sampling,
                        oauth: MCPOAuthClient(serverName: config.name)
                    )
                    try await client.start()
                    connection = .http(client)
                } else {
                    let client = MCPClient(config: config, elicit: elicit, sampling: sampling)
                    try await client.start()
                    connection = .stdio(client)
                }
                guard request == generation, !Task.isCancelled else {
                    await connection.stop()
                    break
                }
                clients[config.id] = connection
                discovered.append(contentsOf: (try? await connection.listTools()) ?? [])
                discoveredResources.append(contentsOf: (try? await connection.listResources()) ?? [])
                discoveredTemplates.append(contentsOf: (try? await connection.listResourceTemplates()) ?? [])
            } catch {
                errors.append("\(config.name): \(error.localizedDescription)")
            }
        }
        guard generation == request else { return (tools, resources, resourceTemplates, []) }
        if Task.isCancelled {
            await stopAll()
            return (tools, resources, resourceTemplates, [])
        }
        tools = discovered
        resources = discoveredResources
        resourceTemplates = discoveredTemplates
        return (discovered, discoveredResources, discoveredTemplates, errors)
    }

    func refreshResources() async -> ([MCPResource], [MCPResourceTemplate]) {
        let request = generation
        var discovered: [MCPResource] = []
        var templates: [MCPResourceTemplate] = []
        for client in clients.values {
            discovered.append(contentsOf: (try? await client.listResources()) ?? [])
            templates.append(contentsOf: (try? await client.listResourceTemplates()) ?? [])
        }
        guard generation == request, !Task.isCancelled else { return (resources, resourceTemplates) }
        resources = discovered
        resourceTemplates = templates
        return (discovered, templates)
    }

    func readResource(uri: String, serverID: UUID? = nil) async -> Result<MCPResourceContent, Error> {
        var owners = Set(tools.lazy.filter { $0.uiResourceUri == uri }.map(\.serverID))
        owners.formUnion(resources.lazy.filter { $0.uri == uri }.map(\.serverID))
        if let serverID { owners.formIntersection([serverID]) }
        guard owners.count <= 1 else {
            return .failure(MCPError.message("Multiple servers advertise \(uri). Select a server first."))
        }
        guard let owner = owners.first, let client = clients[owner] else {
            return .failure(MCPError.message("No connected server advertises \(uri)."))
        }
        do {
            return .success(try await client.readResource(uri: uri))
        } catch {
            return .failure(error)
        }
    }

    func call(_ target: MCPCallTarget, arguments: [String: Any]) async -> Result<String, Error> {
        let tool = target.tool
        guard !Task.isCancelled else { return .failure(CancellationError()) }
        guard target.revision == generation, tools.contains(tool), let client = clients[tool.serverID] else {
            return .failure(MCPError.message("The MCP connection changed. Request this tool again."))
        }
        do {
            return .success(try await client.callTool(name: tool.name, arguments: arguments))
        } catch {
            return .failure(error)
        }
    }

    func stopAll() async {
        await reset(to: UUID())
    }

    private func reset(to id: UUID) async {
        // Detach the old connections before the first suspension. A concurrent
        // reload owns any clients it installs while these are shutting down.
        generation = id
        let previous = clients.values
        clients.removeAll()
        tools = []
        resources = []
        resourceTemplates = []
        for client in previous { await client.stop() }
    }
}
